import CryptoKit
import Foundation
import Security

/// Where updates come from and which key must have signed them.
public struct UpdateSource {
    public var publicKey: String
    /// Bases that serve `latest.json` and `v<version>/<package>`.
    public var mirrors: [String]
    public var github: String?

    public init(publicKey: String, mirrors: [String], github: String?) {
        self.publicKey = publicKey
        self.mirrors = mirrors
        self.github = github
    }

    public static let production = UpdateSource(
        publicKey: HeyDiveConfigStore.updatePublicKey,
        mirrors: ["work", "shop", "icu", "fun"].map { "https://dl.heydive.\($0)/releases" },
        github: "https://github.com/heyroute-ai/heydive/releases"
    )

    var manifestURLs: [URL] {
        (mirrors.map { "\($0)/latest.json" } + [github.map { "\($0)/latest/download/latest.json" }].compactMap { $0 })
            .compactMap(URL.init(string:))
    }

    func packageURLs(_ release: UpdateRelease) -> [URL] {
        (mirrors.map { "\($0)/v\(release.version)/\(release.name)" }
            + [github.map { "\($0)/download/v\(release.version)/\(release.name)" }].compactMap { $0 })
            .compactMap(URL.init(string:))
    }

    /// For people whose copy cannot replace itself.
    public func manualDownloadURL(_ release: UpdateRelease) -> URL? { packageURLs(release).first }
}

public struct UpdateRelease: Equatable {
    public let version: String
    public let name: String
    public let sha256: String
    public let size: Int
}

public struct UpdateError: LocalizedError {
    public let code: String
    public init(_ code: String) { self.code = code }
    public var errorDescription: String? { code }
}

public enum AppUpdater {
    #if arch(arm64)
    static let platform = "macos-arm64"
    #else
    static let platform = "macos-x86_64"
    #endif

    /// `nil` unless the text is exactly three dot-separated numbers.
    public static func parseVersion(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { $0.allSatisfy(\.isNumber) ? Int($0) : nil }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }

    public static func isNewer(_ a: String, than b: String) -> Bool {
        guard let a = parseVersion(a), let b = parseVersion(b) else { return false }
        return b.lexicographicallyPrecedes(a)
    }

    /// Reads `latest.json`. Nothing in it is looked at before the signature has been checked.
    public static func verifyManifest(_ data: Data, publicKey: String) -> UpdateRelease? {
        struct Envelope: Decodable { let payload: Data; let signature: Data }
        struct File: Decodable { let name: String; let sha256: String; let size: Int }
        struct Payload: Decodable { let version: String; let files: [String: File] }
        guard let rawKey = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              key.isValidSignature(envelope.signature, for: envelope.payload),
              let payload = try? JSONDecoder().decode(Payload.self, from: envelope.payload),
              parseVersion(payload.version) != nil,
              let file = payload.files[platform], !file.name.contains("/")
        else { return nil }
        return UpdateRelease(version: payload.version, name: file.name, sha256: file.sha256, size: file.size)
    }

    /// Asks every source at once and takes the highest version, so one stale mirror cannot hide a release.
    /// Throws only when no source gave a valid answer. Returns `nil` when this copy is up to date.
    public static func check(source: UpdateSource = .production, current: String) async throws -> UpdateRelease? {
        let found = await withTaskGroup(of: UpdateRelease?.self) { group in
            for url in source.manifestURLs {
                group.addTask {
                    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
                    return verifyManifest(data, publicKey: source.publicKey)
                }
            }
            return await group.reduce(into: [UpdateRelease]()) { if let r = $1 { $0.append(r) } }
        }
        guard let best = found.max(by: { isNewer($1.version, than: $0.version) }) else {
            throw UpdateError("no_valid_manifest")
        }
        return isNewer(best.version, than: current) ? best : nil
    }

    /// Whether this copy can be replaced in place. macOS runs freshly downloaded apps from a read-only
    /// "translocated" path; those have to be moved to Applications by hand first.
    public static func canReplace(_ app: URL) -> Bool {
        let fm = FileManager.default
        return app.pathExtension == "app"
            && !app.path.contains("/AppTranslocation/")
            && fm.isWritableFile(atPath: app.path)
            && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// Downloads, checks and unpacks the release next to the installed app, and test-runs it.
    public static func prepare(_ release: UpdateRelease, source: UpdateSource = .production, replacing app: URL) async throws -> PreparedUpdate {
        let archive = try await download(release, source: source)
        let fm = FileManager.default
        // Same volume as the app, so the swap is a rename and cannot stop halfway.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        do {
            let zip = work.appendingPathComponent(release.name)
            try archive.write(to: zip)
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
            let staged = work.appendingPathComponent("HeyDive.app")
            try validate(staged, version: release.version)
            return PreparedUpdate(release: release, app: app, work: work, staged: staged)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    private static func download(_ release: UpdateRelease, source: UpdateSource) async throws -> Data {
        for url in source.packageURLs(release) {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, data.count == release.size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha256
            else { continue }
            return data
        }
        throw UpdateError("download_failed")
    }

    private static func validate(_ app: URL, version: String) throws {
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == HeyDiveConfigStore.bundleIdentifier,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              let executable = bundle.executableURL
        else { throw UpdateError("unexpected_bundle") }
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code = code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        else { throw UpdateError("bad_code_signature") }
        try run(executable.path, ["--doctor"])
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError("\((tool as NSString).lastPathComponent)_exit_\(process.terminationStatus)")
        }
        return process.terminationStatus
    }

    // MARK: - Swap

    static var markerURL: URL { HeyDiveConfigStore.primaryConfigDir.appendingPathComponent(".update-ok") }

    /// Tells the helper that the new version runs. Without it the helper puts the old version back.
    public static func confirmHealthy() {
        try? FileManager.default.createDirectory(at: HeyDiveConfigStore.primaryConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(HeyDiveConfigStore.version.utf8).write(to: markerURL, options: .atomic)
    }

    /// Runs after this process has quit. Every failure path ends with a working app at `$app`.
    static let helperScript = #"""
    pid=$1 app=$2 staged=$3 work=$4 marker=$5 record=$6 sha=$7; shift 7
    n=0; while kill -0 "$pid" 2>/dev/null; do n=$((n+1)); [ $n -gt 150 ] && { rm -rf "$work"; exit 1; }; sleep 0.1; done
    rm -f "$marker"
    if ! mv "$app" "$work/old.app"; then open "$@" "$app" --args --update-failed; exit 1; fi
    if mv "$staged" "$app"; then
      open "$@" "$app" --args --updated
      n=0; while [ $n -lt 100 ]; do
        if [ -f "$marker" ]; then rm -f "$marker"; echo "$sha" > "$record"; chmod 600 "$record"; rm -rf "$work"; exit 0; fi
        n=$((n+1)); sleep 0.2
      done
      # pkill takes a pattern: the path may hold characters like the brackets in "HeyDive (1).app".
      pkill -9 -f "^$(printf %s "$app" | sed 's/[][\.*^$()+?{}|]/\\&/g')/Contents/MacOS/HeyDive"; sleep 0.3
      mv "$app" "$work/failed.app"
    fi
    mv "$work/old.app" "$app"
    open "$@" "$app" --args --update-failed
    rm -rf "$work"
    """#
}

public struct PreparedUpdate {
    public let release: UpdateRelease
    let app: URL
    let work: URL
    let staged: URL

    /// Starts the helper that swaps the app once this process is gone. Quit right after calling it.
    public func installAfterQuit(openArguments: [String] = []) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The install guide compares this record to decide whether it has to reinstall.
        let record = HeyDiveConfigStore.primaryConfigDir.appendingPathComponent("installed-macos.sha256")
        helper.arguments = ["-c", AppUpdater.helperScript, "heydive-update",
                            String(ProcessInfo.processInfo.processIdentifier), app.path, staged.path, work.path,
                            AppUpdater.markerURL.path, record.path, release.sha256] + openArguments
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
    }
}
