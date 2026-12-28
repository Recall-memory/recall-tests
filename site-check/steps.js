window.stepLook = {
  names: ["year", "week", "day", "keys"],
  want: { year: "Picture a year.", week: "Then a week.", day: "Then one day.", keys: "Recall skips the scrolling." },
  old: ["Start with a year.", "Open a week.", "Pick a day.", "Or skip the scrolling."],
  at: { year: 0.04, week: 0.38, day: 0.67, keys: 0.97 },
  stop(name) { return document.querySelector(`.dive [data-stop="${name}"]`); },
  go(name) {
    document.activeElement?.blur();
    const d = document.querySelector(".dive"), b = d.getBoundingClientRect();
    if (d.classList.contains("live")) scrollTo({ top: scrollY + b.top + (b.height - innerHeight) * this.at[name], behavior: "instant" });
    else this.stop(name).scrollIntoView({ block: "center", behavior: "instant" });
    return "ok";
  },
  seen(e) {
    let o = getComputedStyle(e).visibility === "hidden" ? 0 : 1;
    for (; e; e = e.parentElement) o *= +getComputedStyle(e).opacity;
    return o;
  },
  boxes(e) { const r = document.createRange(); r.selectNodeContents(e); return [...r.getClientRects()].filter((b) => b.width > 1 && b.height > 1); },
  look(name) {
    const s = this.stop(name), h = s.querySelector("h2"), p = s.querySelector("p"), faults = [];
    if (h.innerText.trim() !== this.want[name]) faults.push(`the heading is ${h.innerText.trim()}`);
    if (this.seen(h) < 0.95 || this.seen(p) < 0.95) faults.push("not fully faded in");
    const text = [...this.boxes(h), ...this.boxes(p)];
    if (!text.length) faults.push("no text on the screen");
    const top = Math.min(...text.map((b) => b.top)), bottom = Math.max(...text.map((b) => b.bottom));
    if (text.some((b) => b.left < 0 || b.right > innerWidth + 0.5) || top < 0 || bottom > innerHeight + 0.5) faults.push("not inside the screen");
    const over = [...document.querySelectorAll(".optf .keycap, .marks *, .top")].filter((e) => {
      if (e.matches(".top") && !["fixed", "sticky"].includes(getComputedStyle(e).position)) return false;
      if (this.seen(e) < 0.15) return false;
      const b = e.getBoundingClientRect();
      return b.width > 1 && text.some((t) => b.left < t.right - 1 && b.right > t.left + 1 && b.top < t.bottom - 1 && b.bottom > t.top + 1);
    }).map((e) => `${e.className || e.tagName} ${e.textContent.trim().slice(0, 24)}`);
    if (over.length) faults.push(`touched by ${[...new Set(over)].slice(0, 6).join(", ")}`);
    const key = [...document.querySelectorAll(".optf .keycap")].filter((e) => this.seen(e) > 0.15).map((e) => e.getBoundingClientRect().bottom);
    return JSON.stringify({ name, faults, lines: new Set(this.boxes(h).map((b) => Math.round(b.top))).size, top: Math.round(top), bottom: Math.round(bottom), screen: [innerWidth, innerHeight], underKeys: key.length ? Math.round(top - Math.max(...key)) : null });
  },
  words() {
    const all = document.documentElement.textContent, heads = [...document.querySelectorAll("h2")].map((h) => h.textContent.trim());
    return JSON.stringify({ missing: Object.values(this.want).filter((w) => heads.filter((h) => h === w).length !== 1), left: this.old.filter((w) => all.includes(w)) });
  },
};
