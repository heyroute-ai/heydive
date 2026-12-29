import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

public final class NativeScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var seq: UInt32 = 0
    let frames = FrameChannel()
    public private(set) var captureWidth: Int = 1280
    public private(set) var captureHeight: Int = 800
    public var onStreamStopped: ((Error) -> Void)?
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.scstream", qos: .userInteractive)

    public override init() {
        super.init()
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
        // NV12 is what the video encoder consumes, so no colour conversion happens on our side.
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // Keep queueDepth minimal so ScreenCaptureKit never builds up stale frame backlog.
        cfg.queueDepth = 2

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
        frames.reset()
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
        ingest(pixelBuffer)
    }

    /// Packs one NV12 screen image and hands it to the media engine. The buffer is copied right away
    /// so ScreenCaptureKit gets it back and never stalls on our side.
    public func ingest(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer) & ~1
        let height = CVPixelBufferGetHeight(pixelBuffer) & ~1
        guard width > 0, height > 0,
              let luma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return }

        seq &+= 1
        if seq == 0 { seq = 1 }
        let header = PackedFrame.headerBytes
        var bytes = Data(count: header + width * height * 3 / 2)
        bytes.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(width).littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt32(height).littleEndian, toByteOffset: 4, as: UInt32.self)
            raw.storeBytes(of: (Date().timeIntervalSince1970 * 1000).bitPattern.littleEndian, toByteOffset: 8, as: UInt64.self)
            raw.storeBytes(of: seq.littleEndian, toByteOffset: 16, as: UInt32.self)
            let out = raw.baseAddress! + header
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            for y in 0..<height {
                memcpy(out + y * width, luma + y * lumaStride, width)
            }
            let chromaOut = out + width * height
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            for y in 0..<(height / 2) {
                memcpy(chromaOut + y * width, chroma + y * chromaStride, width)
            }
        }
        frames.publish(PackedFrame(seq: seq, bytes: bytes))
    }

    /// Fixes the advertised frame size when frames are fed through `ingest` instead of a live display.
    public func configureSyntheticSource(width: Int, height: Int) {
        captureWidth = width
        captureHeight = height
    }
}
