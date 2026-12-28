import Foundation

/// Deterministic VAD chunking policy aligned with backend minimum billable transcription duration (10s)
/// to avoid billing amplification on short utterances while enabling automatic progressive commit on long speech.
public struct DictationChunkPolicy: Equatable {
    public let sampleRate: Int
    public let minFinalDurationSec: Double
    public let minAutoSplitDurationSec: Double
    public let maxChunkDurationSec: Double
    public let silenceHoldSec: Double
    public let silenceRmsThreshold: Float
    public let overlapDurationSec: Double

    public static let `default` = DictationChunkPolicy(
        sampleRate: 16000,
        minFinalDurationSec: 0.35,
        minAutoSplitDurationSec: 9.0,
        maxChunkDurationSec: 25.0,
        silenceHoldSec: 0.75,
        silenceRmsThreshold: 0.018,
        overlapDurationSec: 0.15
    )

    public init(
        sampleRate: Int,
        minFinalDurationSec: Double,
        minAutoSplitDurationSec: Double,
        maxChunkDurationSec: Double,
        silenceHoldSec: Double,
        silenceRmsThreshold: Float,
        overlapDurationSec: Double
    ) {
        self.sampleRate = sampleRate
        self.minFinalDurationSec = minFinalDurationSec
        self.minAutoSplitDurationSec = minAutoSplitDurationSec
        self.maxChunkDurationSec = maxChunkDurationSec
        self.silenceHoldSec = silenceHoldSec
        self.silenceRmsThreshold = silenceRmsThreshold
        self.overlapDurationSec = overlapDurationSec
    }

    public var overlapSamples: Int {
        max(0, Int(Double(sampleRate) * overlapDurationSec))
    }

    /// Returns `true` when buffered audio should be split into a progressive chunk mid-recording.
    public func shouldAutoSplit(bufferedSamples: Int, silentDurationSec: Double) -> Bool {
        let dur = Double(bufferedSamples) / Double(max(1, sampleRate))
        if dur >= maxChunkDurationSec {
            return true
        }
        return dur >= minAutoSplitDurationSec && silentDurationSec >= silenceHoldSec
    }
}

/// Ensures transcribed chunks are committed strictly in capture order (`0, 1, 2...`),
/// discards stale responses from cancelled/previous sessions, skips failed chunks without deadlocking,
/// and maintains a rolling context prompt for consistent punctuation & terminology.
public final class OrderedTranscriptCommitter {
    public private(set) var sessionGeneration: UInt64 = 0
    private var nextAllocSeq: Int = 0
    private var nextCommitSeq: Int = 0
    private var pendingResults: [Int: String?] = [:]
    private var fullTranscript: String = ""

    public init() {}

    @discardableResult
    public func beginNewSession() -> UInt64 {
        sessionGeneration &+= 1
        nextAllocSeq = 0
        nextCommitSeq = 0
        pendingResults.removeAll()
        fullTranscript = ""
        return sessionGeneration
    }

    public func allocateSeq(for generation: UInt64) -> Int? {
        guard generation == sessionGeneration else { return nil }
        let seq = nextAllocSeq
        nextAllocSeq += 1
        return seq
    }

    /// Returns up to the last `maxChars` of committed transcript to seed the next transcription `prompt`.
    public func recentContextPrompt(maxChars: Int = 80) -> String {
        guard !fullTranscript.isEmpty else { return "" }
        if fullTranscript.count <= maxChars {
            return fullTranscript
        }
        return String(fullTranscript.suffix(maxChars))
    }

    public var accumulatedText: String {
        fullTranscript
    }

    /// Records a chunk completion (`text == nil` means chunk failed or was empty) and drains all
    /// contiguous ready chunks starting at `nextCommitSeq` in strict ascending order.
    public func receive(generation: UInt64, seq: Int, text: String?) -> [String] {
        guard generation == sessionGeneration else { return [] }
        guard seq >= nextCommitSeq else { return [] }
        let normalized: String? = text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        pendingResults[seq] = normalized

        var readyToCommit: [String] = []
        while let entry = pendingResults.removeValue(forKey: nextCommitSeq) {
            nextCommitSeq += 1
            if let valid = entry {
                readyToCommit.append(valid)
                if fullTranscript.isEmpty {
                    fullTranscript = valid
                } else {
                    fullTranscript += valid
                }
            }
        }
        return readyToCommit
    }

    public var hasInFlightChunks: Bool {
        nextCommitSeq < nextAllocSeq
    }
}

/// Prevents accidental synthetic `⌘V` paste into the wrong application if the user switched focus
/// while transcription was in flight.
public enum FrontmostAppGuard {
    public enum CommitDecision: Equatable {
        case pasteDirectly
        case copyOnlyWindowChanged
        case copyOnlyNoAccessibility
    }

    public static func evaluate(
        originBundleId: String?,
        currentBundleId: String?,
        hasAccessibility: Bool
    ) -> CommitDecision {
        guard hasAccessibility else {
            return .copyOnlyNoAccessibility
        }
        if let origin = originBundleId, !origin.isEmpty,
           let current = currentBundleId, !current.isEmpty,
           origin != current {
            return .copyOnlyWindowChanged
        }
        return .pasteDirectly
    }
}
