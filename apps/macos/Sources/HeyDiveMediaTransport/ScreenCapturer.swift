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
    public private(set) var captureWidth: Int = 1440
    public private(set) var captureHeight: Int = 900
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

    public func startCapture(maxLongEdge: Double = 1440.0, fps: Int32 = 12) async throws {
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
        cfg.queueDepth = 3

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
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.74]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }

        lock.lock()
        latestJPEG = data as Data
        lock.unlock()
    }
}
