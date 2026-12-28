window.pauseLook = {
  words: {
    step: "Pause it from the menu bar before anything sensitive, such as your bank.",
    question: "Before anything sensitive, such as your bank. Recall tries to leave out private browser windows and the sites on its list, but it can miss one. It masks some sensitive text, but it can’t hide secrets in video.",
  },
  part(name) {
    return name === "step"
      ? [...document.querySelectorAll("ol.steps li")].find((e) => e.querySelector("h3").textContent.trim() === "Press start")
      : [...document.querySelectorAll("details")].find((e) => e.querySelector("summary").textContent.trim() === "When should I pause it?");
  },
  show(name) {
    const e = this.part(name);
    if (!e) return "not found";
    for (let up = e.parentElement; up; up = up.parentElement) if (up.matches("details")) up.open = true;
    const b = e.getBoundingClientRect();
    scrollTo({ top: scrollY + b.top - Math.max(90, (innerHeight - b.height) / 2), behavior: "instant" });
    return "ok";
  },
  press() { const e = this.part("question"); if (!e.open) e.querySelector("summary").click(); return e.open ? "open" : "closed"; },
  look(name) {
    const e = this.part(name), found = [];
    if (!e) return JSON.stringify({ faults: ["not found"] });
    const p = e.querySelector("p"), next = e.nextElementSibling, box = e.getBoundingClientRect(), r = document.createRange();
    r.selectNodeContents(p);
    const rows = [...r.getClientRects()].filter((b) => b.width > 1), text = p.textContent.trim();
    if (!text.endsWith(this.words[name])) found.push("other words");
    if (name === "question" && (!e.open || text !== this.words[name])) found.push("not open or other words");
    if (!rows.length || !p.checkVisibility()) found.push("not visible");
    if (rows.some((b) => b.left < -0.5 || b.right > innerWidth + 0.5)) found.push("text outside the screen");
    for (let up = p; up && up !== document.documentElement; up = up.parentElement) {
      const s = getComputedStyle(up), u = up.getBoundingClientRect();
      if (/hidden|clip/.test(s.overflowY + s.overflowX) && rows.some((b) => b.bottom > u.bottom + 1 || b.top < u.top - 1 || b.right > u.right + 1 || b.left < u.left - 1)) found.push("text cut off");
    }
    if (rows.some((b) => b.bottom > box.bottom + 1)) found.push("text runs out of its part");
    if (!next) found.push("nothing comes after it");
    const n = next?.getBoundingClientRect();
    if (n && rows.some((b) => b.left < n.right && b.right > n.left && b.top < n.bottom && b.bottom > n.top)) found.push("text lies over the next part");
    if (document.documentElement.scrollWidth > innerWidth) found.push("the page scrolls sideways");
    let seen = 1;
    for (let up = p; up; up = up.parentElement) seen *= +getComputedStyle(up).opacity;
    if (seen < 0.95) found.push("not fully visible");
    let covered = 0;
    for (const b of rows) {
      if (b.top < 0 || b.bottom > innerHeight) { found.push("not all of it on the screen at once"); break; }
      const top = document.elementFromPoint(b.left + b.width / 2, b.top + b.height / 2);
      if (!top || !(p.contains(top) || top.contains(p))) covered += 1;
    }
    if (covered) found.push(covered + " lines covered");
    return JSON.stringify({ screen: [innerWidth, innerHeight], page: document.documentElement.scrollWidth, height: Math.round(box.height), gap: n ? Math.round(n.top - Math.max(...rows.map((b) => b.bottom))) : null, letters: text.length, end: text.slice(-40), faults: [...new Set(found)] });
  },
};
