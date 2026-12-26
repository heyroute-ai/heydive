import Foundation

public enum HeyDiveLogger {
    private static let queue = DispatchQueue(label: "ai.heyroute.heydive.logger", qos: .utility)
    private static let maxLogBytes: UInt64 = 5 * 1024 * 1024

    public static var logsDirURL: URL {
        HeyDiveConfigStore.primaryConfigDir.appendingPathComponent("logs", isDirectory: true)
    }

    public static var logFileURL: URL {
        logsDirURL.appendingPathComponent("heydive.log", isDirectory: false)
    }

    private static var rotatedLogFileURL: URL {
        logsDirURL.appendingPathComponent("heydive.log.1", isDirectory: false)
    }

    public static func info(_ event: String, fields: [String: CustomStringConvertible] = [:]) {
        write(level: "INFO", event: event, fields: fields)
    }

    public static func warn(_ event: String, fields: [String: CustomStringConvertible] = [:]) {
        write(level: "WARN", event: event, fields: fields)
    }

    public static func error(_ event: String, fields: [String: CustomStringConvertible] = [:]) {
        write(level: "ERROR", event: event, fields: fields)
    }

    public static func redact(_ raw: String) -> String {
        var out = raw
        let patterns = [
            "sk-[A-Za-z0-9_-]{8,}",
            "(?i)bearer\\s+[A-Za-z0-9._-]{8,}"
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED]")
            }
        }
        return out
    }

    private static func write(level: String, event: String, fields: [String: CustomStringConvertible]) {
        let ts = ISO8601DateFormatter.string(
            from: Date(),
            timeZone: .current,
            formatOptions: [.withInternetDateTime, .withFractionalSeconds]
        )
        let kv = fields.keys.sorted().map { key in
            let safeVal = redact(fields[key]?.description ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            return "\(key)=\(safeVal)"
        }.joined(separator: " ")

        let line = kv.isEmpty
            ? "\(ts) [\(level)] [\(event)]\n"
            : "\(ts) [\(level)] [\(event)] \(kv)\n"

        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: logsDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = logFileURL.path

            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = attrs[.size] as? UInt64,
               size >= maxLogBytes {
                try? fm.removeItem(at: rotatedLogFileURL)
                try? fm.moveItem(at: logFileURL, to: rotatedLogFileURL)
            }

            if !fm.fileExists(atPath: path) {
                fm.createFile(atPath: path, contents: Data(line.utf8), attributes: [.posixPermissions: 0o600])
                return
            }

            if let fh = try? FileHandle(forWritingTo: logFileURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: Data(line.utf8))
            }
        }
    }

    public static func printRecentLogsAndExit(maxLines: Int = 80) -> Never {
        let path = logFileURL.path
        guard let data = try? Data(contentsOf: logFileURL),
              let content = String(data: data, encoding: .utf8) else {
            print("[HeyDive] No local logs yet at \(path)")
            exit(0)
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(maxLines).joined(separator: "\n")
        print(tail)
        exit(0)
    }
}
