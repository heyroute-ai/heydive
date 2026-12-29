//! Runs desktop command batches strictly one after another, in arrival order, on one worker
//! thread. Anything queued or running can be cancelled at once from any thread.
//! Mirrors `CommandSequencer.swift`.

use serde_json::Value;
use std::collections::HashMap;
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Lets a running command be stopped from another thread, including while it waits.
#[derive(Clone, Default)]
pub struct CancelToken(Arc<(Mutex<bool>, Condvar)>);

impl CancelToken {
    pub fn is_cancelled(&self) -> bool {
        *lock(&self.0 .0)
    }

    pub fn cancel(&self) {
        *lock(&self.0 .0) = true;
        self.0 .1.notify_all();
    }

    /// Waits up to `d`. Returns `false` as soon as the token is cancelled.
    pub fn sleep(&self, d: Duration) -> bool {
        let guard = lock(&self.0 .0);
        let (guard, _) = self
            .0
             .1
            .wait_timeout_while(guard, d, |cancelled| !*cancelled)
            .unwrap_or_else(|e| e.into_inner());
        !*guard
    }
}

pub struct Command {
    pub id: String,
    pub kind: String,
    pub payload: Value,
    pub token: CancelToken,
}

impl Command {
    /// Reads one `computer.commands` update; `None` when it carries no command.
    pub fn from_update(update: &Value) -> Option<Self> {
        let payload = update.get("command")?;
        Some(Self {
            id: update.get("command_id")?.as_str()?.to_string(),
            kind: payload.get("type").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            payload: payload.clone(),
            token: CancelToken::default(),
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Succeeded,
    Failed,
    Cancelled,
}

pub struct CommandResult {
    pub id: String,
    pub kind: String,
    pub outcome: Outcome,
}

struct Entry {
    kind: String,
    token: CancelToken,
    started: bool,
}

#[derive(Default)]
struct Shared {
    entries: HashMap<String, Entry>,
    generation: u64,
}

type Job = Box<dyn FnOnce() + Send>;

pub struct CommandSequencer {
    jobs: mpsc::Sender<Job>,
    shared: Arc<Mutex<Shared>>,
}

impl Default for CommandSequencer {
    fn default() -> Self {
        Self::new()
    }
}

impl CommandSequencer {
    pub fn new() -> Self {
        let (jobs, rx) = mpsc::channel::<Job>();
        let _ = std::thread::Builder::new()
            .name("heydive-commands".to_string())
            .spawn(move || rx.into_iter().for_each(|job| job()));
        Self {
            jobs,
            shared: Arc::default(),
        }
    }

    /// Queues one batch. `complete` gets the results and the time the batch waited in the queue. It
    /// never runs after `cancel_all`: the session those results belong to is gone by then.
    pub fn submit(
        &self,
        batch: Vec<Command>,
        execute: impl Fn(&Command) -> bool + Send + 'static,
        complete: impl FnOnce(Vec<CommandResult>, Duration) + Send + 'static,
    ) {
        let arrived = Instant::now();
        let shared = Arc::clone(&self.shared);
        let generation = {
            let mut s = lock(&shared);
            for c in &batch {
                let entry = Entry {
                    kind: c.kind.clone(),
                    token: c.token.clone(),
                    started: false,
                };
                s.entries.insert(c.id.clone(), entry);
            }
            s.generation
        };
        let _ = self.jobs.send(Box::new(move || {
            let queued = arrived.elapsed();
            let mut results = Vec::with_capacity(batch.len());
            for command in batch {
                let runnable = {
                    let mut s = lock(&shared);
                    let ok = !command.token.is_cancelled();
                    if let Some(e) = s.entries.get_mut(&command.id) {
                        e.started = ok;
                    }
                    ok
                };
                let ok = runnable && execute(&command);
                lock(&shared).entries.remove(&command.id);
                let outcome = if command.token.is_cancelled() {
                    Outcome::Cancelled
                } else if ok {
                    Outcome::Succeeded
                } else {
                    Outcome::Failed
                };
                results.push(CommandResult {
                    id: command.id,
                    kind: command.kind,
                    outcome,
                });
            }
            if lock(&shared).generation == generation {
                complete(results, queued);
            }
        }));
    }

    /// Cancels the commands `matching(id, kind, started)` selects.
    pub fn cancel_where(&self, matching: impl Fn(&str, &str, bool) -> bool) {
        for (id, e) in &lock(&self.shared).entries {
            if matching(id, &e.kind, e.started) {
                e.token.cancel();
            }
        }
    }

    /// Emergency stop: interrupts the running command, drops everything queued, then runs `cleanup`
    /// (releasing held keys and buttons) once nothing can press them again. The returned channel
    /// closes when the cleanup is done.
    pub fn cancel_all(&self, cleanup: impl FnOnce() + Send + 'static) -> mpsc::Receiver<()> {
        {
            let mut s = lock(&self.shared);
            s.generation += 1;
            for e in s.entries.values() {
                e.token.cancel();
            }
        }
        let (done, wait) = mpsc::channel();
        let _ = self.jobs.send(Box::new(move || {
            cleanup();
            drop(done);
        }));
        wait
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn command(id: &str, kind: &str) -> Command {
        Command::from_update(&json!({ "command_id": id, "command": { "type": kind } })).unwrap()
    }

    type Journal = Arc<Mutex<Vec<String>>>;

    #[test]
    fn test_batches_run_in_arrival_order() {
        let seq = CommandSequencer::new();
        let log: Journal = Arc::default();
        for b in 0..20 {
            let log = Arc::clone(&log);
            seq.submit(
                vec![command(&format!("{b}.0"), "x"), command(&format!("{b}.1"), "x")],
                move |c| {
                    if b % 5 == 0 {
                        c.token.sleep(Duration::from_millis(10));
                    }
                    lock(&log).push(c.id.clone());
                    true
                },
                |_, _| {},
            );
        }
        let (tx, rx) = mpsc::channel();
        seq.submit(vec![], |_| true, move |_, _| tx.send(()).unwrap());
        rx.recv_timeout(Duration::from_secs(5)).unwrap();
        let expected: Vec<String> = (0..20).flat_map(|b| [format!("{b}.0"), format!("{b}.1")]).collect();
        assert_eq!(*lock(&log), expected);
    }

    #[test]
    fn test_emergency_stop_interrupts_a_wait_and_drops_the_rest() {
        let seq = CommandSequencer::new();
        let log: Journal = Arc::default();
        let (started, running) = mpsc::channel();
        let (exec, ack, last) = (Arc::clone(&log), Arc::clone(&log), Arc::clone(&log));
        seq.submit(
            vec![command("sleep", "computer.sleep"), command("click", "computer.click")],
            move |c| {
                lock(&exec).push(c.id.clone());
                let _ = started.send(());
                c.token.sleep(Duration::from_secs(3))
            },
            move |_, _| lock(&ack).push("ack".into()),
        );
        running.recv_timeout(Duration::from_secs(1)).unwrap();
        let t0 = Instant::now();
        let done = seq.cancel_all(move || lock(&last).push("released".into()));
        assert_eq!(
            done.recv_timeout(Duration::from_secs(1)),
            Err(mpsc::RecvTimeoutError::Disconnected)
        );
        assert!(t0.elapsed() < Duration::from_millis(100));
        assert_eq!(*lock(&log), ["sleep", "released"]);

        let (tx, rx) = mpsc::channel();
        seq.submit(vec![command("next", "x")], |_| true, move |r, _| tx.send(r[0].outcome).unwrap());
        assert_eq!(rx.recv_timeout(Duration::from_secs(1)), Ok(Outcome::Succeeded));
    }

    #[test]
    fn test_selective_cancel_reports_each_outcome() {
        let seq = CommandSequencer::new();
        let (started, running) = mpsc::channel();
        let (release, hold) = mpsc::channel::<()>();
        let (tx, rx) = mpsc::channel();
        seq.submit(
            vec![command("a", "box"), command("b", "box"), command("c", "click")],
            move |c| {
                if c.id == "a" {
                    let _ = started.send(());
                    let _ = hold.recv();
                }
                c.id != "c"
            },
            move |r, _| tx.send(r.iter().map(|x| x.outcome).collect::<Vec<_>>()).unwrap(),
        );
        running.recv_timeout(Duration::from_secs(1)).unwrap();
        seq.cancel_where(|_, kind, started| !started && kind == "box");
        release.send(()).unwrap();
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            [Outcome::Succeeded, Outcome::Cancelled, Outcome::Failed]
        );
    }
}
