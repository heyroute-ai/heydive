import AVFoundation
import Foundation
import HeyDiveCore

/// Native macOS microphone recorder for ultra-fast push-to-talk / toggle voice dictation
/// with VAD-gated progressive auto-chunking (`>=9s` + `0.75s` silence) and `150ms` tail overlap.
public final class VoiceDictationRecorder {
    public var onAudioLevel: ((Float) -> Void)?
    public var onProgressiveChunkReady: ((Data, Double) -> Void)?

    private let policy: DictationChunkPolicy
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var pcmSamples: [Int16] = []
    private var isRecording = false
    private var startedAt: TimeInterval = 0
    private var silentDurationSec: Double = 0

    public init(policy: DictationChunkPolicy = .default) {
        self.policy = policy
    }

    public func startRecording() throws {
        stopEngineOnly()
        lock.withLock {
            pcmSamples.removeAll(keepingCapacity: true)
            isRecording = true
            startedAt = ProcessInfo.processInfo.systemUptime
            silentDurationSec = 0
        }

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "HeyDiveDictation", code: 1, userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风"])
        }

        let targetRate = Double(policy.sampleRate)
        let inRate = hwFormat.sampleRate
        let ratio = inRate / targetRate
        let pol = policy

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self = self,
                  let chData = buffer.floatChannelData?[0] else { return }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return }

            var sumSq: Float = 0
            for i in 0..<frameCount {
                let s = chData[i]
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(frameCount))
            let level = min(1.0, rms * 5.5)
            DispatchQueue.main.async {
                self.onAudioLevel?(level)
            }

            let bufferDurationSec = Double(frameCount) / inRate
            let outLen = max(1, Int(Double(frameCount) / ratio))
            var chunk = [Int16]()
            chunk.reserveCapacity(outLen)
            for i in 0..<outLen {
                let start = Int(Double(i) * ratio)
                let end = min(frameCount, max(start + 1, Int(Double(i + 1) * ratio)))
                var acc: Float = 0
                for j in start..<end {
                    acc += chData[j]
                }
                let avg = acc / Float(max(1, end - start))
                let clamped = max(-1.0, min(1.0, avg))
                chunk.append(Int16(clamped * 32767.0))
            }

            var splitPayload: (Data, Double)? = nil
            self.lock.withLock {
                guard self.isRecording else { return }
                self.pcmSamples.append(contentsOf: chunk)
                if rms < pol.silenceRmsThreshold {
                    self.silentDurationSec += bufferDurationSec
                } else {
                    self.silentDurationSec = 0
                }
                if pol.shouldAutoSplit(bufferedSamples: self.pcmSamples.count, silentDurationSec: self.silentDurationSec) {
                    let snapshot = self.pcmSamples
                    let keepTail = min(pol.overlapSamples, snapshot.count)
                    if keepTail > 0 {
                        self.pcmSamples = Array(snapshot.suffix(keepTail))
                    } else {
                        self.pcmSamples.removeAll(keepingCapacity: true)
                    }
                    self.silentDurationSec = 0
                    let wav = Self.encodeWAV(samples: snapshot, sampleRate: UInt32(pol.sampleRate))
                    splitPayload = (wav, Double(snapshot.count) / Double(pol.sampleRate))
                }
            }

            if let (wav, dur) = splitPayload {
                DispatchQueue.main.async {
                    self.onProgressiveChunkReady?(wav, dur)
                }
            }
        }

        engine.prepare()
        try engine.start()
    }

    public func cancelRecording() {
        stopEngineOnly()
        lock.withLock {
            isRecording = false
            pcmSamples.removeAll()
            silentDurationSec = 0
        }
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevel?(0)
        }
    }

    /// Stops recording and returns remaining WAV bytes + duration. Returns `nil` if remaining audio is too short.
    public func finishRecordingWAV(hadProgressiveChunks: Bool = false) -> (wavData: Data, durationSec: Double)? {
        stopEngineOnly()
        let (samples, elapsed): ([Int16], Double) = lock.withLock {
            isRecording = false
            let s = pcmSamples
            pcmSamples.removeAll()
            silentDurationSec = 0
            return (s, ProcessInfo.processInfo.systemUptime - startedAt)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevel?(0)
        }
        let minSamples = hadProgressiveChunks
            ? Int(Double(policy.sampleRate) * 0.40)
            : Int(Double(policy.sampleRate) * policy.minFinalDurationSec)
        if !hadProgressiveChunks && elapsed < policy.minFinalDurationSec {
            return nil
        }
        guard samples.count >= minSamples else {
            return nil
        }
        let wav = Self.encodeWAV(samples: samples, sampleRate: UInt32(policy.sampleRate))
        return (wav, Double(samples.count) / Double(policy.sampleRate))
    }

    private func stopEngineOnly() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
    }

    /// Opens the HTTPS connection while the user is still talking, so the upload does not have to
    /// wait for the TCP and TLS handshakes. Carries no credentials.
    public static func warmUpConnection(endpoint: String?) {
        guard let endpoint = endpoint, let url = URL(string: endpoint) else { return }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: req).resume()
    }

    public static func transcribe(
        wavData: Data,
        endpoints: [String],
        apiKey: String,
        language: String = "zh",
        prompt: String = ""
    ) async -> Result<String, Error> {
        let models = ["gpt-4o-mini-transcribe", "whisper-1"]
        var lastError: Error = NSError(domain: "HeyDiveDictation", code: 2, userInfo: [NSLocalizedDescriptionKey: "语音识别服务不可达"])

        for ep in endpoints {
            let base = ep.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "\(base)/v1/audio/transcriptions") else { continue }
            for modelName in models {
                let boundary = "----HeyDiveDictate\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                var body = Data()
                func appendField(_ name: String, _ value: String) {
                    body.append("--\(boundary)\r\n".data(using: .utf8)!)
                    body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                    body.append("\(value)\r\n".data(using: .utf8)!)
                }
                appendField("model", modelName)
                if !language.isEmpty {
                    appendField("language", language)
                }
                if !prompt.isEmpty {
                    appendField("prompt", prompt)
                }
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\n".data(using: .utf8)!)
                body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
                body.append(wavData)
                body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

                var req = URLRequest(url: url, timeoutInterval: 20)
                req.httpMethod = "POST"
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                req.setValue("1", forHTTPHeaderField: "X-HeyDive-Dictation")
                req.setValue("HeyDive/\(HeyDiveConfigStore.version) (macOS)", forHTTPHeaderField: "User-Agent")
                req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                req.httpBody = body

                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200..<300).contains(code) {
                        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let txt = obj["text"] as? String {
                            return .success(txt.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        if let raw = String(data: data, encoding: .utf8) {
                            return .success(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    } else if code == 401 || code == 402 || code == 403 {
                        return .failure(NSError(domain: "HeyDiveDictation", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"]))
                    } else if code == 404 {
                        lastError = NSError(domain: "HeyDiveDictation", code: 404, userInfo: [NSLocalizedDescriptionKey: "当前线路暂不支持语音输入 (404)"])
                        continue
                    } else {
                        lastError = NSError(domain: "HeyDiveDictation", code: code, userInfo: [NSLocalizedDescriptionKey: "识别失败 (HTTP \(code))"])
                    }
                } catch {
                    lastError = error
                }
            }
        }
        return .failure(lastError)
    }

    private static func encodeWAV(samples: [Int16], sampleRate: UInt32) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize
        var out = Data(capacity: Int(44 + dataSize))
        out.append("RIFF".data(using: .ascii)!)
        var cs = chunkSize.littleEndian
        out.append(Data(bytes: &cs, count: 4))
        out.append("WAVEfmt ".data(using: .ascii)!)
        var sub1 = UInt32(16).littleEndian
        var audioFmt = UInt16(1).littleEndian
        var channels = UInt16(1).littleEndian
        var sr = sampleRate.littleEndian
        var byteRate = (sampleRate * 2).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bitsPerSample = UInt16(16).littleEndian
        out.append(Data(bytes: &sub1, count: 4))
        out.append(Data(bytes: &audioFmt, count: 2))
        out.append(Data(bytes: &channels, count: 2))
        out.append(Data(bytes: &sr, count: 4))
        out.append(Data(bytes: &byteRate, count: 4))
        out.append(Data(bytes: &blockAlign, count: 2))
        out.append(Data(bytes: &bitsPerSample, count: 2))
        out.append("data".data(using: .ascii)!)
        var ds = dataSize.littleEndian
        out.append(Data(bytes: &ds, count: 4))
        samples.withUnsafeBytes { raw in
            out.append(contentsOf: raw)
        }
        return out
    }
}
