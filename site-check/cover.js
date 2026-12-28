window.cover = {
  rows(e) {
    const r = document.createRange(); r.selectNodeContents(e);
    return [...r.getClientRects()].filter((b) => b.width > 2);
  },
  light(rows, film) {
    if (!cover.sky) return null;
    const m = film.getBoundingClientRect(), one = (v) => (v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
    const bright = (c) => 0.2126 * one(c[0]) + 0.7152 * one(c[1]) + 0.0722 * one(c[2]);
    const ink = bright(getComputedStyle(document.querySelector(".start .line")).color.match(/\d+/g).map(Number));
    const all = rows.map((b) => {
      const x = Math.max(0, Math.min(191, Math.round(((b.left - m.left + 4) / m.width) * 192))), y = Math.max(0, Math.min(107, Math.round(((b.top + b.height * 0.22 - m.top) / m.height) * 108)));
      const back = bright(cover.sky.slice((y * 192 + x) * 4, (y * 192 + x) * 4 + 3));
      return (Math.max(back, ink) + 0.05) / (Math.min(back, ink) + 0.05);
    });
    return Math.round(Math.min(...all) * 10) / 10;
  },
  load() {
    const picture = new Image(); picture.src = document.querySelector("#film").poster;
    picture.onload = () => { const c = document.createElement("canvas"); c.width = 192; c.height = 108; const d = c.getContext("2d", { willReadFrequently: true }); d.drawImage(picture, 0, 0, 192, 108); try { this.sky = [...d.getImageData(0, 0, 192, 108).data]; } catch (e) { this.why = String(e); } };
    return "ok";
  },
  look() {
    const film = document.querySelector("#film"), start = document.querySelector(".start"), m = film.getBoundingClientRect(), b = start.querySelector(".btn").getBoundingClientRect(), found = [], card = m.left + m.width * 0.567;
    const rows = this.rows(start.querySelector(".line")), light = rows.length ? this.light(rows, film) : null;
    if (start.hidden) found.push("no cover");
    if (rows.length) {
      const right = Math.max(...rows.map((r) => r.right)), low = Math.max(...rows.map((r) => r.bottom)), top = Math.min(...rows.map((r) => r.top));
      if (right > card - 4) found.push("the line touches the card");
      if (low > b.top + 1) found.push("the line touches the button");
      if (top < m.top || rows.some((r) => r.left < m.left)) found.push("the line leaves the film");
      if (light !== null && light < 3) found.push("the line is on dark sky");
    }
    if (b.left < m.left || b.right > m.right || b.bottom > m.bottom || b.top < m.top) found.push("the button leaves the film");
    if (b.right > card && b.top < m.top + m.height * 0.8) found.push("the button touches the card");
    if (document.documentElement.scrollWidth > innerWidth) found.push("the page scrolls sideways");
    return JSON.stringify({ faults: found, window: [innerWidth, innerHeight], film: [m.width, m.height].map(Math.round), lines: new Set(rows.map((r) => Math.round(r.top))).size, letters: getComputedStyle(start.querySelector(".line")).fontSize, roomToCard: rows.length ? Math.round(card - Math.max(...rows.map((r) => r.right))) : null, contrast: light ?? "not measured " + (this.why ?? ""), label: start.innerText.replace(/\s+/g, " ").trim() });
  },
  names() {
    const all = [...document.querySelectorAll("[data-chapter]")].map((e) => { const r = this.rows(e.querySelector("b")); return { name: e.querySelector("b").textContent, lines: new Set(r.map((b) => Math.round(b.top))).size, left: Math.min(...r.map((b) => b.left)), right: Math.max(...r.map((b) => b.right)), top: Math.round(e.getBoundingClientRect().top) }; });
    const found = all.filter((a) => a.lines !== 1).map((a) => a.name + " wraps");
    all.forEach((a, i) => { const n = all[i + 1]; if (n && n.top === a.top && a.right > n.left - 4) found.push(a.name + " touches " + n.name); });
    return JSON.stringify({ faults: found, names: all.map((a) => a.name) });
  },
};
cover.load();
