window.film = {
  get m() { return document.querySelector("#film"); },
  get start() { return document.querySelector(".start"); },
  see() { this.m.scrollIntoView({ block: "center", behavior: "instant" }); return "ok"; },
  sound() {
    const m = this.m;
    return { muted: m.muted, volume: m.volume, bytes: m.webkitAudioDecodedByteCount ?? null, tracks: m.audioTracks ? m.audioTracks.length : null };
  },
  state() {
    const m = this.m;
    return JSON.stringify({ at: Math.round(m.currentTime * 100) / 100, long: Math.round(m.duration * 100) / 100, paused: m.paused, ready: m.readyState, wide: m.videoWidth, error: m.error ? m.error.code : 0, sound: this.sound(), cover: !this.start.hidden, label: document.querySelector(".play-label").innerText.trim(), failed: !document.querySelector(".filmfail").hidden, src: m.currentSrc.split("/").pop().split("?")[0] });
  },
  cover() {
    const box = (e) => { const b = e.getBoundingClientRect(); return [b.left, b.top, b.right, b.bottom].map(Math.round); };
    const line = this.start.querySelector(".line"), button = this.start.querySelector(".btn"), r = document.createRange(); r.selectNodeContents(line);
    const rows = [...r.getClientRects()].filter((b) => b.width > 2), right = Math.max(...rows.map((b) => b.right)), low = Math.max(...rows.map((b) => b.bottom)), m = this.m.getBoundingClientRect(), b = button.getBoundingClientRect();
    return JSON.stringify({ window: [innerWidth, innerHeight], film: box(this.m), button: box(button), rows: new Set(rows.map((b) => Math.round(b.top))).size, linesEndAt: Math.round(((right - m.left) / m.width) * 100) + "% of the width", clearOfButton: low <= b.top + 1 || right <= b.left, inside: right <= m.right && b.bottom <= m.bottom && rows[0].top >= m.top, words: line.innerText.replace(/\s+/g, " ") });
  },
  chapter(name) { const c = [...document.querySelectorAll("[data-chapter]")].find((e) => e.querySelector("b").innerText.trim() === name); return c; },
  captions(on) { this.m.textTracks[0].mode = on ? "showing" : "hidden"; return "ok"; },
  cue() { return JSON.stringify([...(this.m.textTracks[0].activeCues || [])].map((c) => ({ text: c.text, line: c.line, position: c.position, align: c.align }))); },
  to(s) { this.m.currentTime = s; return "ok"; },
};
