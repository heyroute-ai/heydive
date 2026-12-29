import Foundation
import HeyDiveMediaTransport
import JavaScriptCore

/// Runs the shipped playout and caption code against a virtual clock with simulated networks.
/// Prints one line per network so a change to the algorithm shows its effect directly.
func runVoiceTimelineTests(_ expect: (Bool, String) -> Void) {
    let js = JSContext()!
    var failure = ""
    js.exceptionHandler = { _, e in failure = e?.toString() ?? "unknown" }
    js.evaluateScript(VoiceTimelineCore.playoutJS + VoiceTimelineCore.captionJS + harnessJS)

    let networks: [(name: String, delayP95: Double)] = [
        ("clean", 90), ("jitter", 220), ("stall300", 330), ("stall700", 600), ("faster3x", .infinity)
    ]
    for net in networks {
        guard let r = js.evaluateScript("simulate('\(net.name)')")?.toDictionary() as? [String: Double] else {
            expect(false, "simulation \(net.name) failed: \(failure)")
            continue
        }
        print(String(
            format: "voice.%@ caption_offset_p95=%.0fms speech_delay_p50=%.0fms p95=%.0fms dropped=%.0fms n=%.0f",
            net.name.padding(toLength: 9, withPad: " ", startingAt: 0),
            r["offsetP95"]!, r["delayP50"]!, r["delayP95"]!, r["dropped"]!, r["n"]!
        ))
        expect(r["n"]! > 150, "\(net.name): captions must all be shown")
        expect(r["dropped"]! == 0, "\(net.name): speech must never be dropped")
        expect(r["offsetP95"]! <= 150, "\(net.name): captions must stay within 150 ms of the speech")
        expect(r["delayP95"]! <= net.delayP95, "\(net.name): speech delay P95 must stay under \(net.delayP95) ms")
    }

    let checks = js.evaluateScript("interruptChecks()")?.toDictionary() as? [String: Bool] ?? [:]
    expect(checks.count == 5, "interrupt checks must run: \(failure)")
    for (name, ok) in checks { expect(ok, "interrupt: \(name)") }
}

private let harnessJS = #"""
function simulate(name) {
  let seed = 7;
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  const net = {
    clean: { jitter: () => rnd() * 4 },
    jitter: { jitter: () => -Math.log(1 - rnd()) * 18 },
    stall300: { jitter: () => rnd() * 8, stall: 300, every: 4000 },
    stall700: { jitter: () => rnd() * 8, stall: 700, every: 6000 },
    faster3x: { jitter: () => rnd() * 4, speed: 3 }
  }[name];
  const speech = (n, off) => {
    const o = new Float32Array(n);
    for (let i = 0; i < n; i++) {
      const t = (off + i) / 24000, syl = Math.sin(6.2832 * 3.1 * t), env = syl > -0.55 ? 0.25 * (syl + 0.55) : 0;
      o[i] = env * (Math.sin(6.2832 * 140 * t) + 0.5 * Math.sin(12.566 * 140 * t));
    }
    return o;
  };
  const p = new HeyDivePlayout(24000), out = new Float32Array(512);
  const offsets = [], delays = [];
  let now = 0;
  for (let turn = 0; turn < 6; turn++) {
    const marks = [], shown = [];
    const captions = new HeyDiveCaptionTimeline((text) => { while (shown.length < text.length) shown.push(now); }, () => {});
    const events = [], base = p.pushed;
    let last = now, block = 0, nextStall = net.stall ? now + net.every * (0.5 + rnd()) : Infinity;
    for (let k = 0; k < 500; k++) {
      const at = now + k * 20 / (net.speed || 1);
      if (at > nextStall) { block = nextStall + net.stall; nextStall += net.every * (0.7 + 0.6 * rnd()); }
      last = Math.max(at + net.jitter(), block, last);
      events.push({ at: last, k });
    }
    let i = 0;
    while (i < events.length || p.count > 0 || captions.pending.length) {
      for (; i < events.length && events[i].at <= now; i++) {
        const k = events[i].k;
        p.push(speech(480, k * 480));
        captions.noteAudio();
        if (k % 15 === 0) {
          marks.push({ anchor: base + k * 480 + 1, at: now, heard: 0 });
          captions.delta("x", "r" + turn, { pushed: p.pushed, played: p.played, delayMs: p.count / 24 }, now);
        }
        if (k === 499) p.flush();
      }
      p.pull(out, 48000);
      now += 512 / 48;
      captions.poll(p.played, now);
      for (const m of marks) if (!m.heard && p.played >= m.anchor) m.heard = now;
    }
    marks.forEach((m, j) => { offsets.push(Math.abs(m.heard - shown[j])); delays.push(m.heard - m.at); });
    now += 700;
  }
  const pct = (v, q) => v.sort((a, b) => a - b)[Math.round((v.length - 1) * q)];
  return { offsetP95: pct(offsets, 0.95), delayP50: pct(delays, 0.5), delayP95: pct(delays, 0.95), dropped: p.stats.droppedMs, n: offsets.length };
}

function interruptChecks() {
  const p = new HeyDivePlayout(24000), out = new Float32Array(480);
  p.push(new Float32Array(24000).fill(0.2));
  for (let i = 0; i < 20; i++) p.pull(out, 48000);
  p.clear();
  p.pull(out, 48000);
  const quiet = out.slice(100).every(v => v === 0);

  const log = [];
  const c = new HeyDiveCaptionTimeline((t, f) => log.push(t + (f ? "." : "")), () => log.push("clear"));
  const clock = { pushed: 1000, played: 0, delayMs: 200 };
  c.noteAudio();
  c.delta("old", "r1", clock, 0);
  c.interrupt();
  c.poll(1e9, 5000);
  const pendingGone = log.join() === "clear";
  c.done("old text", "r1", clock, 10); c.delta("late", "r1", clock, 11);
  c.poll(1e9, 9000);
  const staleIgnored = log.join() === "clear";
  c.turnStarted(); c.noteAudio();
  c.delta("new", "r2", { pushed: 2000, played: 1000, delayMs: 40 }, 9100);
  const waits = log.join() === "clear";
  c.poll(2000, 9140);
  return { quiet, pendingGone, staleIgnored, waits, nextTurnShown: log.join() === "clear,new" };
}
"""#
