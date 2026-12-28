window.openRow = {
  get row() { return document.querySelector('details.skillfile[data-name="recall-ticket"]'); },
  show() {
    for (let e = this.row.parentElement; e; e = e.parentElement) if (e.matches("details")) e.open = true;
    this.row.scrollIntoView({ block: "center", behavior: "instant" });
    return "ok";
  },
  press() { this.row.querySelector("summary").click(); return this.row.open ? "open" : "closed"; },
  facts() {
    const one = (e) => {
      const b = e.getBoundingClientRect(), s = getComputedStyle(e);
      return { name: e.className || e.tagName, left: Math.round(b.left), right: Math.round(b.right), height: Math.round(b.height), content: [e.scrollWidth, e.scrollHeight], room: [e.clientWidth, e.clientHeight], overflow: s.overflow, color: s.color, back: s.backgroundColor, opacity: s.opacity, visibility: s.visibility };
    };
    const file = this.row.querySelector(".file");
    return JSON.stringify({ screen: [innerWidth, innerHeight], page: document.documentElement.scrollWidth, parts: [this.row, file, ...file.children].map(one), letters: file.innerText.trim().length });
  },
  go(n) {
    const top = scrollY + this.row.getBoundingClientRect().top - 100, step = innerHeight - 220;
    scrollTo({ top: top + n * step, behavior: "instant" });
    const b = this.row.getBoundingClientRect(), inner = [...this.row.querySelectorAll(".file, .file *")].filter((e) => e.scrollHeight > e.clientHeight + 4 && /auto|scroll/.test(getComputedStyle(e).overflowY));
    return JSON.stringify({ top: Math.round(b.top), bottom: Math.round(b.bottom), scrollsInside: inner.map((e) => e.className || e.tagName), last: b.bottom <= innerHeight - 20 });
  },
  end() {
    scrollTo({ top: scrollY + this.row.getBoundingClientRect().bottom - innerHeight + 90, behavior: "instant" });
    const b = this.row.getBoundingClientRect(), all = [...this.row.querySelectorAll(".read *")].filter((e) => e.checkVisibility() && !e.children.length && e.textContent.trim());
    const last = all.at(-1)?.getBoundingClientRect(), next = this.row.nextElementSibling?.getBoundingClientRect();
    return JSON.stringify({ height: Math.round(b.height), bottom: Math.round(b.bottom), screen: innerHeight, lastWords: all.at(-1)?.textContent.trim().slice(-60), lastInside: !!last && last.bottom <= b.bottom + 1 && last.bottom <= innerHeight, nextBelow: !next || next.top >= b.bottom - 1 });
  },
  fold(n) {
    const f = [...document.querySelectorAll("details")].find((e) => e.querySelector("summary").textContent.trim() === "How do I mark one test?");
    if (!f) return "none";
    for (let e = f.parentElement; e; e = e.parentElement) if (e.matches("details")) e.open = true;
    if (!f.open) f.querySelector("summary").click();
    scrollTo({ top: scrollY + f.getBoundingClientRect().top - 100 + n * (innerHeight - 220), behavior: "instant" });
    const b = f.getBoundingClientRect(), r = document.createRange(); r.selectNodeContents(f);
    const out = [...r.getClientRects()].some((b) => b.width > 1 && (b.left < -0.5 || b.right > innerWidth + 0.5));
    return JSON.stringify({ open: f.open, letters: f.innerText.length, ticket: f.innerText.includes("/recall-ticket last 10 minutes"), outside: out, last: b.bottom <= innerHeight - 20 });
  },
  inside(share) {
    const e = [...this.row.querySelectorAll(".file, .file *")].find((e) => e.scrollHeight > e.clientHeight + 4 && /auto|scroll/.test(getComputedStyle(e).overflowY));
    if (e) e.scrollTop = e.scrollHeight * share;
    return e ? "moved" : "nothing scrolls inside";
  },
  faults() {
    const file = this.row.querySelector(".file"), found = [];
    if (file.innerText.trim().length < 200) found.push("hardly any text");
    if (document.documentElement.scrollWidth > innerWidth) found.push("the page scrolls sideways");
    const r = document.createRange(); r.selectNodeContents(file);
    if ([...r.getClientRects()].some((b) => b.width > 1 && (b.left < -0.5 || b.right > innerWidth + 0.5))) found.push("text outside the screen");
    let o = 1;
    for (let e = file; e; e = e.parentElement) o *= +getComputedStyle(e).opacity;
    if (o < 0.95) found.push("not fully visible");
    return JSON.stringify(found);
  },
};
