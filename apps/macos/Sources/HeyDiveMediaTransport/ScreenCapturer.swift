import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public final class NativeScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private var latestJPEG: Data = Data()
    private var latestSeq: UInt64 = 0
    private var isEncodingFrame = false
    public private(set) var captureWidth: Int = 1280
    public private(set) var captureHeight: Int = 800
    public var onStreamStopped: ((Error) -> Void)?
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.scstream", qos: .userInteractive)

    public override init() {
        super.init()
    }

    public func currentFrameJPEG() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return latestJPEG
    }

    /// Returns `(jpegData, seq)` if a newer frame exists than `sinceSeq`; otherwise `(nil, currentSeq)`.
    public func latestFrameIfNewer(than sinceSeq: UInt64) -> (Data?, UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if latestSeq == 0 || latestSeq == sinceSeq || latestJPEG.isEmpty {
            return (nil, latestSeq)
        }
        return (latestJPEG, latestSeq)
    }

    public func startCapture(maxLongEdge: Double = 1280.0, fps: Int32 = 15) async throws {
        await stopCapture()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "HeyDive", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active display found"])
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == myPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let rawW = Double(display.width)
        let rawH = Double(display.height)
        let scale = min(1.0, maxLongEdge / max(1.0, rawW))
        let targetW = max(640, Int((rawW * scale).rounded()) & ~1)
        let targetH = max(360, Int((rawH * scale).rounded()) & ~1)
        captureWidth = targetW
        captureHeight = targetH

        let cfg = SCStreamConfiguration()
        cfg.width = targetW
        cfg.height = targetH
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: max(1, fps))
        cfg.showsCursor = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        // Keep queueDepth minimal so ScreenCaptureKit never builds up stale frame backlog.
        cfg.queueDepth = 2

        lock.withLock {
            latestJPEG = Data()
            latestSeq = 0
            isEncodingFrame = false
        }

        let sc = SCStream(filter: filter, configuration: cfg, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await sc.startCapture()
        self.stream = sc
    }

    public func stopCapture() async {
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        if self.stream === stream {
            self.stream = nil
        }
        onStreamStopped?(error)
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Drop intermediate frames if a previous encode is still in flight so we always encode the freshest frame.
        lock.lock()
        if isEncodingFrame {
            lock.unlock()
            return
        }
        isEncodingFrame = true
        lock.unlock()

        defer {
            lock.lock()
            isEncodingFrame = false
            lock.unlock()
        }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.62]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }

        lock.lock()
        latestJPEG = data as Data
        latestSeq &+= 1
        lock.unlock()
    }
}
