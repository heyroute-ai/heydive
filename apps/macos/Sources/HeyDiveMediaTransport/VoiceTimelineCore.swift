/// Platform-neutral JavaScript shared by the audio worklet, the page and the tests: the voice
/// playout buffer and the caption timeline that follows it. No DOM or Web Audio in here, so the
/// self test can run it in JavaScriptCore against a virtual clock.
/// `apps/windows/src/playout.rs` implements the same playout rules.
public enum VoiceTimelineCore {
    public static let playoutJS = #"""
    // Speech is never thrown away. When a network stall leaves a backlog, the buffer catches up by
    // skipping silence and by splicing out single pitch periods (the tempo rises by at most ~25%,
    // the pitch stays). A sender that is simply faster than real time is left alone: its backlog is
    // early speech, not delay.
    class HeyDivePlayout {
      constructor(rate = 24000) {
        this.rate = rate;
        this.ring = new Float32Array(rate * 8);
        this.maxSamples = rate * 120;
        this.head = 0; this.count = 0;
        this.pushed = 0;            // samples received since the start; caption anchors use this axis
        this.minTarget = Math.round(rate * 0.06);
        this.maxTarget = Math.round(rate * 0.24);
        this.target = Math.round(rate * 0.08);
        this.fadeLen = 64;
        this.lagMin = Math.round(rate * 0.0025); this.lagMax = Math.round(rate * 0.015);
        this.match = Math.round(rate * 0.010); this.overlap = Math.round(rate * 0.005);
        this.clock = 0;             // seconds of output produced
        this.stats = { underruns: 0, droppedMs: 0, compressedMs: 0, silenceSkippedMs: 0, gapMs: 0 };
        this.reset();
      }
      reset() {
        this.head = 0; this.count = 0; this.frac = 0;
        this.buffering = true; this.flushed = false;
        this.fadeIn = 0; this.fadeOut = 0; this.last = 0;
        this.waitedSince = -1; this.starvedAt = -1; this.cleanSince = this.clock;
        this.sinceSplice = 0;
        this.winStart = this.clock; this.winMin = Infinity; this.winIn = 0;
        this.excess = 0;
      }
      get played() { return this.pushed - this.count; }
      get speaking() { return !this.buffering; }
      at(i) { return this.ring[(this.head + i) % this.ring.length]; }

      push(samples) {
        const n = samples.length;
        if (!n) return;
        if (this.count + n > this.ring.length) this.grow(this.count + n);
        let w = (this.head + this.count) % this.ring.length;
        for (let i = 0; i < n; i++) { this.ring[w] = samples[i]; if (++w === this.ring.length) w = 0; }
        if (this.count === 0 || this.waitedSince < 0) this.waitedSince = this.clock;
        this.count += n; this.pushed += n; this.winIn += n;
        this.flushed = false;
        if (this.starvedAt >= 0) {
          // Speech resumed after running dry: remember how much cushion this network needs.
          const gap = this.clock - this.starvedAt;
          if (gap < 1.5) {
            this.stats.underruns++; this.stats.gapMs += gap * 1000;
            // A cushion only helps against short gaps; it cannot bridge a long stall.
            if (gap < 0.25) this.target = Math.min(this.maxTarget, this.target + Math.round(this.rate * 0.03));
            this.cleanSince = this.clock;
          }
          this.starvedAt = -1;
        }
        if (this.count > this.maxSamples) {
          const drop = this.count - this.maxSamples;
          this.skip(drop); this.stats.droppedMs += drop * 1000 / this.rate;
        }
      }
      grow(need) {
        const next = new Float32Array(Math.min(this.maxSamples + this.rate * 4, Math.max(need, this.ring.length * 2)));
        for (let i = 0; i < this.count; i++) next[i] = this.at(i);
        this.ring = next; this.head = 0;
      }
      skip(n) { this.head = (this.head + n) % this.ring.length; this.count -= n; }
      flush() { this.flushed = true; }
      clear() {
        const audible = !this.buffering && Math.abs(this.last) > 1e-5, last = this.last;
        this.reset();
        if (audible) { this.last = last; this.fadeOut = this.fadeLen; }
      }

      pull(out, outRate) {
        const step = this.rate / outRate;
        this.clock += out.length / outRate;
        this.maintain(out.length * step);
        for (let i = 0; i < out.length; i++) {
          if (this.fadeOut > 0) { out[i] = this.last * (this.fadeOut-- / this.fadeLen); continue; }
          if (this.buffering) {
            if (!this.readyToPlay()) { out[i] = 0; continue; }
            this.buffering = false; this.fadeIn = 0; this.waitedSince = -1;
          }
          if (this.count <= 0) {
            if (!this.flushed && Math.abs(this.last) > 0.004) this.starvedAt = this.clock;
            if (Math.abs(this.last) > 1e-5) this.fadeOut = this.fadeLen;
            this.buffering = true; this.flushed = false; this.frac = 0; this.waitedSince = -1;
            out[i] = 0;
            continue;
          }
          const s0 = this.ring[this.head], s1 = this.count > 1 ? this.at(1) : s0;
          let v = s0 + (s1 - s0) * this.frac;
          if (this.fadeIn < this.fadeLen) v *= this.fadeIn++ / this.fadeLen;
          this.last = v; out[i] = v;
          this.frac += step;
          const adv = Math.min(Math.floor(this.frac), this.count);
          if (adv > 0) { this.frac -= Math.floor(this.frac); this.skip(adv); }
        }
      }
      readyToPlay() {
        if (this.count <= 0) return false;
        if (this.flushed || this.count >= this.target) return true;
        // A short reply without an end marker must not wait forever.
        return this.waitedSince >= 0 && this.clock - this.waitedSince > this.target / this.rate + 0.04;
      }

      // Decides how much of the backlog is real delay, then removes a little of it.
      maintain(samples) {
        this.sinceSplice += samples;
        if (this.buffering) { this.winStart = this.clock; this.winMin = Infinity; this.winIn = 0; this.excess = 0; return; }
        this.winMin = Math.min(this.winMin, this.count);
        const span = this.clock - this.winStart;
        if (span >= 0.5) {
          const realtime = this.winIn <= span * this.rate * 1.25;
          this.excess = realtime ? Math.max(0, this.winMin - this.target - this.rate * 0.02) : 0;
          this.winStart = this.clock; this.winMin = this.count; this.winIn = 0;
        }
        if (this.clock - this.cleanSince > 5 && this.target > this.minTarget) {
          this.target = Math.max(this.minTarget, this.target - Math.round(this.rate * 0.01));
          this.cleanSince = this.clock;
        }
        if (this.excess <= 0 || this.flushed || this.count < this.target + this.lagMax + this.match) return;
        const quiet = this.quietRun();
        if (quiet > 0) { this.splice(quiet, "silenceSkippedMs"); return; }
        if (this.sinceSplice < this.lagMax * 1.5) return;
        const lag = this.pitchLag();
        if (lag > 0 && this.sinceSplice >= lag * 4) this.splice(lag, "compressedMs");
      }
      quietRun() {
        const n = this.lagMax + this.overlap;
        for (let i = 0; i < n; i += 2) if (Math.abs(this.at(i)) > 0.004) return 0;
        return this.lagMax;
      }
      pitchLag() {
        let best = 0, bestScore = 0.6, e0 = 1e-9;
        for (let i = 0; i < this.match; i += 2) { const a = this.at(i); e0 += a * a; }
        for (let lag = this.lagMin; lag <= this.lagMax; lag += 2) {
          let dot = 0, e1 = 1e-9;
          for (let i = 0; i < this.match; i += 2) { const a = this.at(i), b = this.at(i + lag); dot += a * b; e1 += b * b; }
          const score = dot / Math.sqrt(e0 * e1);
          if (score > bestScore) { bestScore = score; best = lag; }
        }
        return best;
      }
      // Cross-fades the audio at the head into the audio one `lag` later, then moves the head there.
      splice(lag, stat) {
        const len = this.ring.length;
        for (let i = 0; i < this.overlap; i++) {
          const g = (i + 1) / (this.overlap + 1), dst = (this.head + lag + i) % len;
          this.ring[dst] = this.at(i) * (1 - g) + this.ring[dst] * g;
        }
        this.skip(lag);
        this.excess = Math.max(0, this.excess - lag);
        this.sinceSplice = 0;
        this.stats[stat] += lag * 1000 / this.rate;
      }
    }
    """#

    public static let captionJS = #"""
    // Shows assistant captions when the matching speech is heard, not when the text arrives.
    // Text and audio share one ordered stream, so "all audio received before this text" is the
    // position the text belongs to. The provider sends no finer timing.
    class HeyDiveCaptionTimeline {
      constructor(show, clear) {
        this.show = show; this.clear = clear;
        this.pending = []; this.holds = [];
        this.resetTurn();
      }
      resetTurn() {
        this.pending.length = 0; this.text = ""; this.responseId = ""; this.deadId = "";
        this.interrupted = false; this.turnAudio = false; this.visible = false;
      }
      reset() { this.resetTurn(); this.clear(); }
      noteAudio() { this.turnAudio = true; }
      turnStarted() { this.interrupted = false; this.text = ""; this.turnAudio = false; }

      // `clock` describes the speaker: { pushed, played, delayMs } with delayMs = time until a
      // sample that arrives now would be heard.
      delta(text, id, clock, now) {
        if (!text || (id && id === this.deadId)) return;
        if (id && this.responseId && id !== this.responseId) { this.text = ""; this.turnAudio = false; }
        this.interrupted = false;
        if (id) this.responseId = id;
        this.text += text;
        this.hold(this.text, false, clock, now);
      }
      done(full, id, clock, now) {
        if (this.interrupted || (id && id === this.deadId)) { this.text = ""; return; }
        const text = full || this.text;
        this.text = "";
        if (text) this.hold(text, true, clock, now);
        this.turnAudio = false;
      }
      hold(text, isFinal, clock, now) {
        // Text can run ahead of the first sound of a turn; give that sound a moment to arrive.
        const early = !this.turnAudio && !this.visible;
        this.pending.push({
          text, isFinal, at: now, anchor: clock.pushed + (early ? 1 : 0),
          due: now + (clock.wait || 0),
          giveUp: now + clock.delayMs + (early ? 600 : 400)
        });
        this.poll(clock.played, now);
      }
      poll(played, now) {
        let hit = null;
        while (this.pending.length) {
          const p = this.pending[0];
          if (!((played >= p.anchor && now >= p.due) || now >= p.giveUp)) break;
          hit = this.pending.shift();
          if (this.holds.length < 512) this.holds.push(now - hit.at);
        }
        if (hit) { this.visible = true; this.show(hit.text, hit.isFinal); }
      }
      // The user spoke over the assistant: whatever was not heard yet must not be shown either.
      interrupt() {
        this.pending.length = 0; this.text = ""; this.deadId = this.responseId; this.responseId = "";
        this.interrupted = true; this.turnAudio = false; this.visible = false;
        this.clear();
      }
    }
    """#
}
