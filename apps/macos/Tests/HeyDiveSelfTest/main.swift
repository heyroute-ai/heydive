import Foundation
import HeyDiveCore

private var passed = 0
private var failed = 0

private func expect(_ cond: Bool, _ msg: String) {
    if cond {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL \(msg)\n", stderr)
    }
}

private func runAllTests() {
    // 1. Chunk policy protects short utterances (<9s) from 10s minimum billing amplification
    let policy = DictationChunkPolicy.default
    expect(!policy.shouldAutoSplit(bufferedSamples: 16000 * 5, silentDurationSec: 2.0), "5s audio with 2s silence must NOT split")
    expect(!policy.shouldAutoSplit(bufferedSamples: 16000 * 9 + 3200, silentDurationSec: 0.4), "9.2s audio with 0.4s silence must NOT split")
    expect(policy.shouldAutoSplit(bufferedSamples: 16000 * 9 + 3200, silentDurationSec: 0.8), "9.2s audio with 0.8s silence MUST split")
    expect(policy.shouldAutoSplit(bufferedSamples: 16000 * 25, silentDurationSec: 0.0), "25s continuous audio MUST force split")
    expect(policy.overlapSamples == 2400, "150ms overlap at 16kHz must be 2400 samples")

    // 2. OrderedTranscriptCommitter strictly reorders out-of-order responses (2 -> 1 -> 0 => 0,1,2)
    let committer = OrderedTranscriptCommitter()
    let gen = committer.beginNewSession()
    let s0 = committer.allocateSeq(for: gen)
    let s1 = committer.allocateSeq(for: gen)
    let s2 = committer.allocateSeq(for: gen)
    expect(s0 == 0 && s1 == 1 && s2 == 2, "allocated seqs must be 0,1,2")
    expect(committer.receive(generation: gen, seq: 2, text: "第三句。").isEmpty, "chunk 2 must wait for 0 & 1")
    expect(committer.receive(generation: gen, seq: 1, text: "第二句，").isEmpty, "chunk 1 must wait for 0")
    let drained = committer.receive(generation: gen, seq: 0, text: "第一句，")
    expect(drained == ["第一句，", "第二句，", "第三句。"], "all 3 chunks must drain in strict order")
    expect(committer.accumulatedText == "第一句，第二句，第三句。", "accumulated transcript must match")
    expect(!committer.hasInFlightChunks, "no in-flight chunks should remain")

    // 3. Failed chunk skips cleanly without deadlocking subsequent chunks
    let g2 = committer.beginNewSession()
    _ = committer.allocateSeq(for: g2)
    _ = committer.allocateSeq(for: g2)
    _ = committer.allocateSeq(for: g2)
    expect(committer.receive(generation: g2, seq: 0, text: "开头，") == ["开头，"], "chunk 0 commits immediately")
    expect(committer.receive(generation: g2, seq: 2, text: "结尾。").isEmpty, "chunk 2 buffers behind missing chunk 1")
    expect(committer.receive(generation: g2, seq: 1, text: nil) == ["结尾。"], "failed chunk 1 unblocks chunk 2")
    expect(committer.accumulatedText == "开头，结尾。", "accumulated text skips failed chunk")

    // 4. Stale generation responses are discarded + rolling context window caps at 80 chars
    let oldGen = committer.beginNewSession()
    let oldSeq = committer.allocateSeq(for: oldGen)!
    let newGen = committer.beginNewSession()
    expect(committer.receive(generation: oldGen, seq: oldSeq, text: "旧会话残留").isEmpty, "stale generation must be dropped")
    let ns0 = committer.allocateSeq(for: newGen)!
    let longStr = String(repeating: "测", count: 100)
    expect(committer.receive(generation: newGen, seq: ns0, text: longStr) == [longStr], "new generation commits")
    expect(committer.recentContextPrompt(maxChars: 80).count == 80, "prompt window must cap at 80 chars")

    // 5. FrontmostAppGuard prevents cross-window paste accidents
    expect(
        FrontmostAppGuard.evaluate(originBundleId: "com.tencent.xinWeChat", currentBundleId: "com.tencent.xinWeChat", hasAccessibility: true) == .pasteDirectly,
        "same foreground app with AX allows direct paste"
    )
    expect(
        FrontmostAppGuard.evaluate(originBundleId: "com.tencent.xinWeChat", currentBundleId: "com.apple.Terminal", hasAccessibility: true) == .copyOnlyWindowChanged,
        "switched foreground app must downgrade to copy-only"
    )
    expect(
        FrontmostAppGuard.evaluate(originBundleId: "com.tencent.xinWeChat", currentBundleId: "com.tencent.xinWeChat", hasAccessibility: false) == .copyOnlyNoAccessibility,
        "missing AX must downgrade to copy-only"
    )
}

runAllTests()
runSequencerTests(expect)
runUpdaterTests(expect)
runVoiceTimelineTests(expect)
runPathSelectorTests(expect)
runStunTests(expect)
runBrowserLoginTests(expect)
if failed > 0 {
    fputs("HeyDiveSelfTest FAILED: \(failed) failed, \(passed) passed\n", stderr)
    exit(1)
}
print("HeyDiveSelfTest PASS: \(passed)/\(passed) assertions succeeded")
