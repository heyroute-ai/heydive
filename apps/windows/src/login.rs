//! Sign-in through the user's browser (RFC 8252: loopback redirect with PKCE). Mirrors `BrowserLogin.swift`.
//!
//! The site sends a one-time code to a port on this computer. Only the holder of `verifier`, which never
//! leaves this process until the exchange, can turn that code into an API key.

use crate::config;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ring::rand::{SecureRandom, SystemRandom};
use sha2::{Digest, Sha256};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinSet;

const PAGE: &str = "/console/connect/heydive";
/// Long enough to register an account on the way.
const TIMEOUT: Duration = Duration::from_secs(600);

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Success(String),
    Cancelled,
    /// Text for the user.
    Failed(String),
}

/// The capsule has room for a few words only; the full text goes to the log.
pub fn short_reason(message: &str) -> &'static str {
    if message.contains("上限") {
        "Key 数量已满，请先删除旧的"
    } else if message.contains("分组") {
        "账户暂不可用，请联系客服"
    } else if message.contains("过期") {
        "登录已过期，请重试"
    } else if message.contains("网络") {
        "网络连接失败，请重试"
    } else {
        "登录失败，请重试"
    }
}

pub struct BrowserLogin {
    /// The page to open.
    pub url: String,
    site: String,
    state: String,
    verifier: String,
    listener: TcpListener,
}

impl BrowserLogin {
    pub async fn new(site: &str, device: &str) -> Result<Self, String> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let (state, verifier) = (random_value()?, random_value()?);
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        let device: String = device.chars().take(40).collect();
        // After the "#", so none of it reaches server logs.
        let url = format!(
            "{site}{PAGE}#port={port}&state={state}&challenge={challenge}&device={}",
            percent_encode(&device)
        );
        Ok(Self { url, site: site.to_string(), state, verifier, listener })
    }

    /// Waits for the browser. Dropping the future closes the port.
    pub async fn wait(self) -> Outcome {
        let deadline = tokio::time::sleep(TIMEOUT);
        tokio::pin!(deadline);
        // Browsers open spare connections that stay silent, so one must not hold up the next.
        let mut connections = JoinSet::new();
        loop {
            tokio::select! {
                _ = &mut deadline => return Outcome::Failed("登录等待超时，请重新登录。".into()),
                accepted = self.listener.accept() => {
                    if let Ok((stream, _)) = accepted {
                        connections.spawn(read_callback(stream, self.state.clone()));
                    }
                }
                Some(answer) = connections.join_next() => {
                    let Ok(Some((mut stream, code))) = answer else { continue };
                    let outcome = match code {
                        Some(code) => self.exchange(&code).await,
                        None => Outcome::Cancelled,
                    };
                    let result = match outcome {
                        Outcome::Success(_) => "done",
                        Outcome::Cancelled => "cancelled",
                        Outcome::Failed(_) => "failed",
                    };
                    // Back to the site, which also takes the code out of the address bar.
                    let location = format!("Location: {}{PAGE}#{result}\r\n", self.site);
                    reply(&mut stream, "302 Found", &location).await;
                    return outcome;
                }
            }
        }
    }

    async fn exchange(&self, code: &str) -> Outcome {
        let retry = || Outcome::Failed("登录没有完成，请重试。".into());
        let Ok(client) = reqwest::Client::builder().timeout(Duration::from_secs(10)).build() else {
            return retry();
        };
        // The code works once, so a second try only helps when the first never got through.
        for _ in 0..2 {
            let sent = client
                .post(format!("{}/api/heydive/connect/exchange", self.site))
                .header("User-Agent", format!("HeyDive/{}", config::VERSION))
                .header("Accept-Language", "zh-CN")
                .json(&serde_json::json!({ "code": code, "verifier": self.verifier }))
                .send()
                .await;
            let Ok(response) = sent else { continue };
            let Ok(answer) = response.json::<serde_json::Value>().await else { return retry() };
            if answer["success"] == true {
                if let Some(key) = answer["data"]["key"].as_str().filter(|key| key.starts_with("sk-")) {
                    return Outcome::Success(key.to_string());
                }
            }
            return match answer["message"].as_str() {
                Some(message) if !message.is_empty() => Outcome::Failed(message.to_string()),
                _ => retry(),
            };
        }
        Outcome::Failed("网络连接失败，请检查网络后重试。".into())
    }
}

/// Returns the connection and the code (None: refused) for a request that carries the right state.
/// Answers every other request itself.
async fn read_callback(mut stream: TcpStream, state: String) -> Option<(TcpStream, Option<String>)> {
    let mut request = Vec::new();
    let mut chunk = [0u8; 4096];
    while !request.windows(4).any(|w| w == b"\r\n\r\n") {
        let read = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut chunk)).await;
        match read {
            Ok(Ok(n)) if n > 0 && request.len() < 16384 => request.extend_from_slice(&chunk[..n]),
            _ => return None,
        }
    }
    let text = String::from_utf8_lossy(&request);
    let mut line = text.lines().next().unwrap_or_default().split(' ');
    let (method, target) = (line.next().unwrap_or_default(), line.next().unwrap_or_default());
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    if method != "GET" || path != "/callback" {
        reply(&mut stream, "404 Not Found", "").await;
        return None;
    }
    // State and code are base64url, so nothing needs decoding.
    let value = |name: &str| {
        query
            .split('&')
            .filter_map(|pair| pair.split_once('='))
            .find(|(key, _)| *key == name)
            .map(|(_, value)| value.to_string())
    };
    if value("state").as_deref() != Some(state.as_str()) {
        reply(&mut stream, "400 Bad Request", "").await;
        return None;
    }
    let code = value("code").filter(|code| !code.is_empty());
    Some((stream, code))
}

async fn reply(stream: &mut TcpStream, status: &str, header: &str) {
    let text = format!(
        "HTTP/1.1 {status}\r\n{header}Content-Length: 0\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
    );
    let _ = stream.write_all(text.as_bytes()).await;
    let _ = stream.shutdown().await;
}

fn random_value() -> Result<String, String> {
    let mut bytes = [0u8; 32];
    SystemRandom::new().fill(&mut bytes).map_err(|_| "no random source".to_string())?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}

fn percent_encode(text: &str) -> String {
    text.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_failure_says_what_to_do() {
        assert_eq!(
            short_reason("API Key 数量已达上限（100 个），请先删除不再使用的 Key。"),
            "Key 数量已满，请先删除旧的"
        );
        assert_eq!(
            short_reason("你的账户暂时没有可用于 HeyDive 的分组，请联系客服。"),
            "账户暂不可用，请联系客服"
        );
        assert_eq!(short_reason("本次登录已过期或已使用，请回到 HeyDive 重新点击登录。"), "登录已过期，请重试");
        assert_eq!(short_reason("网络连接失败，请检查网络后重试。"), "网络连接失败，请重试");
        assert_eq!(short_reason(""), "登录失败，请重试");
    }

    /// Stands in for the site: answers one exchange and returns the body it received.
    async fn fake_site(answer: &'static str) -> (String, tokio::task::JoinHandle<serde_json::Value>) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut data = Vec::new();
            let mut chunk = [0u8; 4096];
            loop {
                let n = stream.read(&mut chunk).await.unwrap();
                data.extend_from_slice(&chunk[..n]);
                let text = String::from_utf8_lossy(&data).to_string();
                let body = text.split_once("\r\n\r\n").and_then(|(_, b)| serde_json::from_str(b).ok());
                if let Some(body) = body {
                    let reply = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}", answer.len());
                    stream.write_all(reply.as_bytes()).await.unwrap();
                    return body;
                }
                assert!(n > 0, "the request ended early");
            }
        });
        (base, task)
    }

    async fn visit(port: &str, target: &str) -> String {
        let Ok(mut stream) = TcpStream::connect(format!("127.0.0.1:{port}")).await else { return String::new() };
        let request = format!("GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut answer = String::new();
        let _ = stream.read_to_string(&mut answer).await;
        answer
    }

    fn part(url: &str, name: &str) -> String {
        let fragment = url.split_once('#').unwrap().1;
        fragment.split('&').find_map(|p| p.strip_prefix(&format!("{name}="))).unwrap().to_string()
    }

    #[tokio::test]
    async fn signs_in_once_with_the_right_state() {
        let (site, exchanged) = fake_site(r#"{"success":true,"data":{"key":"sk-test"}}"#).await;
        let login = BrowserLogin::new(&site, "书房+ PC&x=1").await.unwrap();
        let (url, verifier) = (login.url.clone(), login.verifier.clone());
        assert!(url.starts_with(&format!("{site}{PAGE}#")) && !url.contains(&verifier));
        assert_eq!(part(&url, "device"), "%E4%B9%A6%E6%88%BF%2B%20PC%26x%3D1");
        assert_eq!(part(&url, "challenge"), URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes())));
        let (port, state) = (part(&url, "port"), part(&url, "state"));
        let waiting = tokio::spawn(login.wait());
        // A silent spare connection must not hold up the real one.
        let _spare = TcpStream::connect(format!("127.0.0.1:{port}")).await.unwrap();
        assert!(visit(&port, "/favicon.ico").await.starts_with("HTTP/1.1 404"));
        assert!(visit(&port, "/callback?code=evil&state=wrong").await.starts_with("HTTP/1.1 400"));
        assert!(!waiting.is_finished());
        let end = visit(&port, &format!("/callback?code=abc&state={state}")).await;
        assert!(end.starts_with("HTTP/1.1 302") && end.contains(&format!("Location: {site}{PAGE}#done\r\n")), "{end}");
        assert_eq!(waiting.await.unwrap(), Outcome::Success("sk-test".into()));
        assert_eq!(exchanged.await.unwrap(), serde_json::json!({ "code": "abc", "verifier": verifier }));
        assert_eq!(visit(&port, "/callback").await, "", "the port must close afterwards");
    }

    #[tokio::test]
    async fn refusing_cancels_and_the_sites_reason_is_passed_on() {
        let login = BrowserLogin::new("http://127.0.0.1:9", "PC").await.unwrap();
        let (port, state) = (part(&login.url, "port"), part(&login.url, "state"));
        let waiting = tokio::spawn(login.wait());
        assert!(visit(&port, &format!("/callback?error=cancelled&state={state}")).await.contains("#cancelled"));
        assert_eq!(waiting.await.unwrap(), Outcome::Cancelled);

        let (site, _exchanged) = fake_site(r#"{"success":false,"message":"expired"}"#).await;
        let login = BrowserLogin::new(&site, "PC").await.unwrap();
        let (port, state) = (part(&login.url, "port"), part(&login.url, "state"));
        let waiting = tokio::spawn(login.wait());
        assert!(visit(&port, &format!("/callback?code=abc&state={state}")).await.contains("#failed"));
        assert_eq!(waiting.await.unwrap(), Outcome::Failed("expired".into()));
    }

    #[tokio::test]
    async fn dropping_the_wait_closes_the_port() {
        let login = BrowserLogin::new("http://127.0.0.1:9", "PC").await.unwrap();
        let port = part(&login.url, "port");
        let waiting = tokio::spawn(login.wait());
        waiting.abort();
        let _ = waiting.await;
        assert_eq!(visit(&port, "/callback").await, "");
    }
}
