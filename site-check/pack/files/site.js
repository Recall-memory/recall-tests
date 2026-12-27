const $ = (s, root = document) => root.querySelector(s);
const $$ = (s, root = document) => [...root.querySelectorAll(s)];
const calm = matchMedia("(prefers-reduced-motion: reduce)");
const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v));
const ease = (x) => (x < 0.5 ? 4 * x ** 3 : 1 - (-2 * x + 2) ** 3 / 2);
const mmss = (s) => `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, "0")}`;
const visit = { log: () => {} };

(() => {
  if (!document.documentElement.classList.contains("handheld")) return;
  const agent = navigator.userAgent;
  const small = Math.min(screen.width, screen.height) < 600;
  const device = /iPad/.test(agent) ? "iPad"
    : /iPhone|iPod|Android.*Mobile/.test(agent) || small ? "phone"
    : /Mac/.test(navigator.platform) ? "iPad" : "tablet";
  for (const e of $$(".device")) e.textContent = device;
  const button = $(".copylink");
  const status = $(".copied");
  let timer;
  button.addEventListener("click", async () => {
    clearTimeout(timer);
    status.textContent = "";
    try {
      await navigator.clipboard.writeText("https://recall-memory.com");
      button.textContent = status.textContent = "Link copied";
      timer = setTimeout(() => (button.textContent = "Copy link"), 4000);
    } catch {
      button.textContent = status.textContent = "Press and hold the address to copy it";
    }
  });
})();

const fit = (canvas) => {
  const ratio = Math.min(2, devicePixelRatio || 1);
  const w = Math.round(canvas.clientWidth * ratio);
  const h = Math.round(canvas.clientHeight * ratio);
  if (canvas.width !== w || canvas.height !== h) Object.assign(canvas, { width: w, height: h });
};
const makeLoom = (canvas) => {
  try {
    return Sky.loom(canvas);
  } catch {
    return null;
  }
};

(() => {
  const now = new Date();
  const day = Sky.dayOf(now);
  const hour = now.getHours() + now.getMinutes() / 60;
  $(".today").style.background = `linear-gradient(90deg, transparent ${(hour / 24) * 100}%, #d7e0ee 0), ${Sky.gradient(day, 0, 24)}`;
  $(".now .sky").style.background = Sky.gradient(day, 0, 24, "90deg", 60);
  $(".now .left").style.left = `${(hour / 24) * 100}%`;
  $(".now p").textContent = `${now.toLocaleDateString("en-US", { weekday: "long", month: "long", day: "numeric" })}, so far.`;
  for (const e of $$("[data-hour]")) {
    const [d, h] = e.dataset.hour.split(",").map(Number);
    e.style.background = Sky.gradient(d, h - 1.6, h + 1.6);
  }
  for (const e of $$("[data-days]")) {
    const [d, n] = e.dataset.days.split(",").map(Number);
    const list = Array.from({ length: n }, (_, i) => Sky.gradient(d + i, 0, 24, "90deg", 16));
    e.style.background = list.map((g, i) => `${g} ${(i / (n - 1)) * 100}% 0 / ${100 / n}% 100% no-repeat`).join(",");
  }
  for (const e of $$("[data-span]")) {
    const [d] = e.dataset.span.split(",").map(Number);
    e.style.background = Array.from({ length: 3 }, (_, i) => `${Sky.gradient(d + i, 0, 24, "90deg", 16)} ${i * 50}% 0 / 33.4% 100% no-repeat`).join(",");
  }
  document.documentElement.style.setProperty("--m1", Sky.color(64, 11.6));
})();

(() => {
  if (document.documentElement.classList.contains("handheld") || !/Mac/.test(navigator.platform)) return;
  const file = $("#install a.btn.sun");
  for (const button of $$("[data-dmg]")) button.addEventListener("click", (event) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    if (location.hash !== "#install") history.pushState(null, "", "#install");
    $("#install").scrollIntoView();
    file.click();
  });
})();

(() => {
  const top = $(".top");
  const hero = $(".hero");
  const dive = $(".dive");
  const night = [hero, $(".cinema"), $(".get-it"), $(".end")];
  const covers = (e) => {
    const b = e.getBoundingClientRect();
    return b.top <= 40 && b.bottom > 40;
  };
  const paint = () => {
    const b = dive.getBoundingClientRect();
    const inDive = covers(dive);
    const clear = scrollY < 24 || (inDive && dive.classList.contains("live") && -b.top / (b.height - innerHeight) < 1);
    const dark = night.some(covers) || (inDive && !dive.classList.contains("live"));
    top.classList.toggle("night", !clear && dark);
    top.classList.toggle("solid", !clear && !dark);
  };
  addEventListener("scroll", paint, { passive: true });
  addEventListener("resize", paint);
  paint();
})();

(() => {
  const hero = $(".hero");
  const canvas = $("canvas", hero);
  const loom = makeLoom(canvas);
  if (!loom) return canvas.remove();
  const needle = $(".needle", hero);
  const spot = $(".spot", hero);
  const note = $(".spot-note", hero);
  const rest = [spot.textContent, note.textContent];
  const reach = () => (innerWidth < 700 ? 210 : innerWidth < 1100 ? 300 : 365);
  const seen = ["Notes", "Mail", "A call", "Slides", "A pull request", "Three browser tabs", "Calendar", "A chat"];
  let grow = calm.matches ? 1 : 0;
  const draw = () => {
    fit(canvas);
    loom.draw({ day: 182.5, span: reach(), gap: devicePixelRatio > 1 ? 1 : 0.6, center: 182, kept: grow >= 1 ? 1.1 : 0, radius: grow >= 1 ? -1 : 4 + grow * 190 });
  };
  draw();
  if (grow < 1) {
    const from = performance.now();
    const step = (t) => {
      grow = clamp((t - from) / 1500);
      const e = ease(0.28 + grow * 0.72);
      const hold = grow;
      grow = e;
      draw();
      grow = hold;
      if (hold < 1) requestAnimationFrame(step);
      else draw();
    };
    requestAnimationFrame(step);
  }
  addEventListener("resize", draw);
  hero.addEventListener("pointermove", (e) => {
    if (e.pointerType !== "mouse") return;
    const b = hero.getBoundingClientRect();
    const x = (e.clientX - b.left) / b.width;
    const y = clamp((e.clientY - b.top) / b.height, 0, 0.999);
    const day = Math.floor(182.5 + (x - 0.5) * reach());
    hero.dataset.live = "";
    needle.style.left = `${((day + 0.5 - 182.5) / reach() + 0.5) * 100}%`;
    needle.style.setProperty("--y", `${y * 100}%`);
    const date = new Date(2026, 0, 1 + day);
    const minutes = Math.floor((y * 24 * 60) / 5) * 5;
    const hh = Math.floor(minutes / 60);
    spot.textContent = `${date.toLocaleDateString("en-US", { weekday: "long", month: "long", day: "numeric" })}, ${((hh + 11) % 12) + 1}:${String(minutes % 60).padStart(2, "0")} ${hh < 12 ? "AM" : "PM"}.`;
    note.textContent = hh < 7 ? "Asleep. Nothing saved." : seen[Math.floor(Sky.hash(day * 3.1 + Math.floor(minutes / 45)) * seen.length)];
  });
  hero.addEventListener("pointerleave", () => {
    delete hero.dataset.live;
    [spot.textContent, note.textContent] = rest;
  });
})();

(() => {
  const movie = $("#film");
  const start = $(".start");
  const error = $(".filmfail");
  const label = $(".play-label");
  const note = $(".play-note");
  const runtime = note.textContent;
  const chapters = $$("[data-chapter]");
  const starts = chapters.map((c) => Number(c.dataset.chapter));
  if (!movie.canPlayType("video/mp4")) return;
  $(".chapters").hidden = false;
  const skies = [Sky.gradient(158, 8, 11), Sky.gradient(158, 11, 22.5), Sky.gradient(158, 2.5, 9), Sky.gradient(158, 9, 12), Sky.gradient(162, 9, 18), Sky.gradient(162, 17, 21.5), Sky.gradient(162, 0, 24)];
  chapters.forEach((c, i) => {
    c.style.setProperty("--sky", skies[i]);
    c.style.setProperty("--sky2", skies[i].replace("90deg", "180deg"));
  });
  const source = new URL("media/recall-film.mp4", document.baseURI);
  const streams = navigator.maxTouchPoints > 1 && typeof movie.webkitSetPresentationMode === "function" && movie.canPlayType("application/vnd.apple.mpegurl") !== "";
  if (movie.paused && movie.currentTime === 0) movie.src = streams ? "media/film/film.m3u8" : source.href;
  if (streams) {
    const direct = $("a", error);
    direct.href = "media/film/film.m3u8";
    direct.textContent = "Open the film";
    const captions = () => (movie.textTracks[0].mode = "showing");
    if (movie.readyState) captions();
    else movie.addEventListener("loadedmetadata", captions, { once: true });
  }
  let loading;
  let ready = streams;
  let intent = 0;
  let over = false;
  let held = false;

  const cover = () => {
    movie.controls = false;
    start.hidden = false;
    start.disabled = false;
    label.textContent = held ? "Ready. Play the film" : over ? "Watch again" : "Watch the film";
    note.textContent = runtime;
    start.setAttribute("aria-label", over ? "Play the Recall film again" : "Play the Recall film");
    if (document.activeElement === movie) start.focus({ preventScroll: true });
  };
  const uncover = () => {
    start.hidden = true;
    movie.controls = true;
  };
  const failed = () => {
    uncover();
    error.hidden = false;
  };
  const prepare = async () => {
    source.searchParams.set("playback", "full");
    const response = await fetch(source);
    if (!response.ok) throw new Error("Unavailable");
    const size = Number(response.headers.get("content-length"));
    const parts = [];
    let got = 0;
    for (const reader = response.body.getReader(); ; ) {
      const { done, value } = await reader.read();
      if (done) break;
      parts.push(value);
      got += value.length;
      if (size && start.disabled) note.textContent = `${Math.min(99, Math.round((got / size) * 100))}%`;
    }
    if (!got) throw new Error("Empty film");
    movie.src = URL.createObjectURL(new Blob(parts, { type: "video/mp4" }));
    ready = true;
  };
  const play = async (from) => {
    const id = ++intent;
    error.hidden = true;
    if (!ready) {
      if (!start.hidden) {
        start.disabled = true;
        label.textContent = "Loading";
        start.setAttribute("aria-label", "Loading the Recall film");
      }
      loading ??= prepare().catch(() => { loading = null; });
      await loading;
    }
    if (intent !== id) return;
    if (streams && movie.error) movie.load();
    uncover();
    movie.focus({ preventScroll: true });
    if (from !== undefined) movie.currentTime = from;
    else if (movie.ended) movie.currentTime = 0;
    movie.play().then(() => (held = over = false)).catch((reason) => {
      if (reason.name === "AbortError") return;
      if (reason.name === "NotAllowedError") {
        held = true;
        return cover();
      }
      failed();
    });
  };
  const leave = () => {
    ++intent;
    movie.pause();
    if (!start.hidden) cover();
  };
  const show = () => {
    const b = movie.getBoundingClientRect();
    if (b.top < 60 || b.bottom > innerHeight) movie.scrollIntoView({ block: "center" });
  };

  movie.addEventListener("error", failed);
  movie.addEventListener("play", () => {
    uncover();
    visit.log("Watched the film", `from ${mmss(movie.currentTime)}`, $("#film-section"));
  });
  movie.addEventListener("ended", () => {
    over = true;
    const rewind = () => {
      movie.load();
      cover();
    };
    if (movie.webkitDisplayingFullscreen && !document.fullscreenElement) {
      movie.addEventListener("webkitendfullscreen", rewind, { once: true });
      return movie.webkitExitFullscreen();
    }
    if (document.fullscreenElement === movie) document.exitFullscreen();
    rewind();
  });
  movie.addEventListener("timeupdate", () => {
    const i = starts.findLastIndex((s) => movie.currentTime >= s - 0.05);
    chapters.forEach((c, k) => c.setAttribute("aria-current", String(k === i && movie.currentTime > 0)));
  });
  start.addEventListener("click", () => {
    show();
    play();
  });
  for (const link of $$("[data-watch]"))
    link.addEventListener("click", (e) => {
      if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      e.preventDefault();
      movie.scrollIntoView({ block: "center" });
      play();
    });
  chapters.forEach((c, i) =>
    c.addEventListener("click", () => {
      show();
      play(starts[i]);
    })
  );
  new IntersectionObserver(([entry]) => {
    if (!entry.isIntersecting && !movie.webkitDisplayingFullscreen && document.fullscreenElement !== movie && document.pictureInPictureElement !== movie) leave();
  }).observe(movie);
  if (movie.error) failed();
  else if (movie.paused && movie.currentTime === 0) cover();
})();

const [optionKey, letterKey] = $$(".optf .keycap");
const tap = (then) => {
  setTimeout(() => optionKey.classList.add("down"), 60);
  setTimeout(() => letterKey.classList.add("down"), 240);
  setTimeout(() => {
    optionKey.classList.remove("down");
    letterKey.classList.remove("down");
    then?.();
  }, 430);
};
const quickSearch = () => {
  const goal = $("#demo");
  goal.scrollIntoView({ behavior: calm.matches ? "auto" : "smooth" });
  const box = $("recall-demo").shadowRoot?.querySelector(".q");
  box?.focus({ preventScroll: true });
  box?.select();
  visit.log("Pressed Option F", "", goal);
};
$(".optf").addEventListener("click", () => tap(quickSearch));
addEventListener("keydown", (e) => {
  if (e.metaKey || e.ctrlKey || e.composedPath()[0].matches?.("input, textarea, [contenteditable]")) return;
  if (e.key === "Alt") optionKey.classList.add("down");
  if (e.altKey && e.code === "KeyF" && !e.repeat) {
    e.preventDefault();
    letterKey.classList.add("down");
    setTimeout(quickSearch, 170);
  }
});
addEventListener("keyup", (e) => {
  if (e.key === "Alt") optionKey.classList.remove("down");
  if (e.code === "KeyF") letterKey.classList.remove("down");
});
addEventListener("blur", () => [optionKey, letterKey].forEach((k) => k.classList.remove("down")));

(() => {
  const dive = $(".dive");
  const canvas = $("canvas", dive);
  const loom = makeLoom(canvas);
  const marks = $(".marks", dive);
  const keys = $(".optf", dive);
  const stops = Object.fromEntries($$(".stop", dive).map((s) => [s.dataset.stop, s]));
  if (!loom || calm.matches) {
    dive.classList.remove("live");
    addEventListener("DOMContentLoaded", () => {
      const row = document.createElement("div");
      row.className = "dayrow";
      row.append(...Days.week.map((d) => {
        const b = document.createElement("button");
        b.type = "button";
        b.textContent = d.short;
        b.setAttribute("aria-label", `Open ${d.name}`);
        b.addEventListener("click", () => Days.open(d.day, null, b));
        return b;
      }));
      stops.week.append(row);
    });
    return;
  }
  const add = (cls, html, data, kind = "button") => {
    const e = document.createElement(kind);
    if (kind === "button") e.type = "button";
    e.className = cls;
    e.innerHTML = html;
    marks.append(e);
    return { e, ...data };
  };
  const days = [];
  const items = [];
  const chevron = '<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M3.6 2 6.8 5 3.6 8"/></svg>';
  const fill = () => {
    for (const d of Days.week) {
      const name = `${d.short} ${d.day - 58}`;
      const col = add("col", "<span></span>" + chevron, { day: d.day + 0.5, name, short: name.split(" ").pop() });
      col.e.setAttribute("aria-label", `Open ${d.name}`);
      col.e.addEventListener("click", () => Days.open(d.day, null, col.e));
      col.label = $("span", col.e);
      days.push(col);
      for (const m of d.moments.filter((x) => x.pin)) {
        const item = add(`hit${m.aim ? " aim" : ""}`, `<i style="background:${m.tint}"></i>${m.pin}${chevron}`, { day: d.day + 0.5, hour: m.at, aim: m.aim, friday: d.day === 64, turn: d.moments.indexOf(m) });
        item.e.addEventListener("click", () => Days.open(d.day, m.at, item.e));
        items.push(item);
      }
    }
    draw();
  };
  const hours = Array.from({ length: 12 }, (_, i) => i * 2).map((h) => add("hour", `${((h + 11) % 12) + 1} ${h < 12 ? "AM" : "PM"}`, { hour: h }, "div"));
  const path = [
    [0.05, { day: 182.5, span: 365, hour: 13.5, hours: 27 }],
    [0.3, { day: 62.5, span: 7.5, hour: 14.2, hours: 24 }],
    [0.43, null],
    [0.62, { day: 64.5, span: 0.94, hour: 14.3, hours: 18.4 }],
    [0.74, null],
    [0.93, { day: 64.5, span: 0.94, hour: 7.2, hours: 8.8 }],
  ];
  const viewAt = (p) => {
    let from = path[0][1];
    for (let i = 1; i < path.length; i++) {
      const [end, to] = path[i];
      const begin = path[i - 1][0];
      if (p <= end || i === path.length - 1) {
        if (!to) return from;
        const k = ease(clamp((p - begin) / (end - begin)));
        const blend = (key, center) => {
          const size = Math.exp(Math.log(from[key]) * (1 - k) + Math.log(to[key]) * k);
          const share = from[key] === to[key] ? 1 - k : (size - to[key]) / (from[key] - to[key]);
          return [to[center] + (from[center] - to[center]) * share, size];
        };
        const [day, span] = blend("span", "day");
        const [hour, hoursIn] = blend("hours", "hour");
        return { day, span, hour, hours: hoursIn };
      }
      if (to) from = to;
    }
    return from;
  };
  const fade = (p, a, b, c, d) => clamp((p - a) / (b - a)) * (1 - clamp((p - c) / (d - c)));
  let queued = false;
  let tapped = false;
  let sight = null;
  const glow = $(".glow", dive);
  const hold = $(".hold", dive);
  const under = (e) => {
    if (!sight || e.target.closest("button")) return null;
    const b = hold.getBoundingClientRect();
    const { v, w, h, week, single } = sight;
    const day = Math.floor(v.day + ((e.clientX - b.left) / w - 0.5) * v.span);
    if (week > 0.5 && day >= 59 && day <= 65) return { day };
    if (single > 0.5) return { day: 64, at: v.hour + ((e.clientY - b.top) / h - 0.5) * v.hours };
    return null;
  };
  hold.addEventListener("click", (e) => {
    const spot = under(e);
    if (spot) Days.open(spot.day, spot.at);
  });
  hold.addEventListener("pointermove", (e) => {
    if (e.pointerType !== "mouse") return;
    const spot = under(e);
    hold.style.cursor = spot ? "pointer" : "";
    const lit = spot && spot.at === undefined;
    glow.style.opacity = lit ? 1 : 0;
    if (!lit) return;
    glow.style.left = `${((spot.day - sight.v.day) / sight.v.span + 0.5) * sight.w}px`;
    glow.style.width = `${sight.w / sight.v.span}px`;
  });
  hold.addEventListener("pointerleave", () => (glow.style.opacity = 0));
  const draw = () => {
    queued = false;
    const box = dive.getBoundingClientRect();
    if (box.bottom < -50 || box.top > innerHeight + 50) return;
    const p = clamp(-box.top / (box.height - innerHeight));
    const v = viewAt(p);
    const w = canvas.clientWidth;
    const h = canvas.clientHeight;
    fit(canvas);
    const flat = clamp((7 - v.span) / 5);
    const near = clamp((11 - v.hours) / 6);
    loom.draw({ ...v, gap: v.span > 40 ? (devicePixelRatio > 1 ? 1 : 0.6) : 2 * (1 - flat), weave: 1 - flat * 0.75 - near * 0.25, glow: 1 - flat * 0.35 - near * 0.65 });
    const X = (d) => ((d - v.day) / v.span + 0.5) * w;
    const Y = (t) => ((t - v.hour) / v.hours + 0.5) * h;
    const week = fade(p, 0.25, 0.31, 0.47, 0.55);
    const single = fade(p, 0.51, 0.59, 0.78, 0.83);
    sight = { v, w, h, week, single };
    if (week < 0.5) glow.style.opacity = 0;
    for (const { e, day, name, short, label } of days) {
      e.style.opacity = week;
      e.style.visibility = week < 0.01 ? "hidden" : "visible";
      e.style.left = `${X(day)}px`;
      label.textContent = w < 700 ? short : name;
    }
    items.forEach(({ e, day, hour, aim, friday, turn }) => {
      const small = w < 1180;
      const o = friday ? Math.max(week * (small && !aim ? 0 : 1), aim ? fade(p, 0.5, 0.54, 0.79, 0.84) : single) : week * (small ? 0 : 1);
      e.style.opacity = o;
      e.style.visibility = o < 0.01 ? "hidden" : "visible";
      const lone = clamp((p - 0.45) / 0.15);
      const spread = friday ? [0, 0, 0.17, -0.12, 0.14, -0.05][turn] * w * lone : 0;
      e.style.left = `${clamp(X(day) + spread, 92, w - 92)}px`;
      e.style.top = `${Y(hour)}px`;
    });
    for (const { e, hour } of hours) {
      e.style.opacity = Y(hour) < 100 || Y(hour) > h * 0.97 ? 0 : single;
      e.style.top = `${Y(hour)}px`;
      e.style.color = Sky.elevation(64, hour) > -2 ? "#0e1c3f" : "#fff";
    }
    stops.year.style.opacity = fade(p, -1, -0.5, 0.1, 0.17);
    stops.week.style.opacity = fade(p, 0.26, 0.31, 0.45, 0.5);
    stops.day.style.opacity = fade(p, 0.53, 0.59, 0.75, 0.8);
    stops.keys.style.opacity = fade(p, 0.86, 0.92, 2, 3);
    const rise = clamp((p - 0.8) / 0.12);
    const land = 1 - (1 - rise) ** 3;
    keys.style.opacity = clamp(rise * 3);
    keys.style.visibility = rise ? "visible" : "hidden";
    keys.style.transform = `translate(-50%, -50%) translateY(${(1 - land) * 46}vh) rotate(${-6 - (1 - land) * 16}deg) scale(${0.7 + land * 0.3})`;
    if (p > 0.92 && !tapped) {
      tapped = true;
      tap();
    } else if (p < 0.85) tapped = false;
  };
  const ask = () => {
    if (!queued) {
      queued = true;
      requestAnimationFrame(draw);
    }
  };
  addEventListener("scroll", ask, { passive: true });
  addEventListener("resize", ask);
  addEventListener("DOMContentLoaded", fill);
})();

(() => {
  const example = $("recall-demo");
  customElements.whenDefined("recall-demo").then(() => {
    let wait;
    example.shadowRoot?.addEventListener("input", (e) => {
      if (!e.target.matches(".q")) return;
      clearTimeout(wait);
      const input = e.target;
      wait = setTimeout(() => {
        const value = input.value.trim();
        if (value) visit.log(`Searched the demo for “${value.slice(0, 40)}”`, "", $("#demo"));
      }, 900);
    });
  });
})();

(() => {
  const ears = $$("[data-ear]");
  const panel = $(".bugs");
  const probe = $(".probe", panel);
  const clock = $("output", probe);
  const row = Object.fromEntries($$("[data-needs]", panel).map((li) => [li.dataset.needs, li]));
  const why = Object.fromEntries(Object.entries(row).map(([k, li]) => [k, $(".why", li).textContent]));
  for (const ear of ears)
    ear.addEventListener("click", () => {
      const on = ear.getAttribute("aria-pressed") !== "true";
      ear.setAttribute("aria-pressed", String(on));
      const li = row[ear.dataset.ear];
      li.toggleAttribute("data-missed", !on);
      $(".why", li).textContent = on ? why[ear.dataset.ear] : "Missed";
      if (ear.dataset.ear === "shown") probe.toggleAttribute("data-muted", !on);
      visit.log(`Turned ${on ? "on" : "off"} “${ear.textContent}”`, "", $("#asks"));
    });
  if (calm.matches) return;
  let raf;
  const tick = (t) => {
    const v = 2.51 + ((t / 1000) % 2.17);
    const whole = Math.floor(v);
    clock.innerHTML = `0:0${whole}<small>.${String(Math.floor((v - whole) * 100)).padStart(2, "0")}</small>`;
    raf = requestAnimationFrame(tick);
  };
  new IntersectionObserver(([entry]) => {
    cancelAnimationFrame(raf);
    if (entry.isIntersecting) raf = requestAnimationFrame(tick);
  }).observe(probe);
})();

(() => {
  const days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  const kinds = [["Building", "#2a63c4"], ["AI chats", "#f4694f"], ["Meetings", "#8b5a9e"], ["Messages", "#e39a2d"], ["Other", "#3f97cf"]];
  const data = [[40, 205, 245, 294, 190, 195, 94], [14, 42, 55, 67, 46, 73, 18], [0, 30, 48, 70, 28, 42, 0], [7, 37, 43, 56, 29, 42, 15], [31, 28, 26, 19, 24, 32, 35]];
  const totals = days.map((_, d) => data.reduce((s, k) => s + k[d], 0));
  const most = Math.max(...totals);
  const span = (m) => (m >= 60 ? `${Math.floor(m / 60)} h ${m % 60} min` : `${m} min`);
  const readout = $("#week-readout");
  const tell = (d) => {
    readout.textContent = `${days[d]}, ${span(totals[d])}. ${kinds.map(([k], i) => (data[i][d] ? `${k} ${span(data[i][d])}` : "")).filter(Boolean).join(", ")}.`;
  };
  const bars = $("#week-bars");
  days.forEach((name, d) => {
    const b = document.createElement("button");
    b.type = "button";
    b.setAttribute("aria-label", `${name}, ${span(totals[d])}`);
    b.innerHTML = `<b>${(totals[d] / 60).toFixed(1)}h</b>${[4, 3, 2, 1, 0].filter((k) => data[k][d]).map((k) => `<u style="height:${(data[k][d] / most) * 76}%;background:${kinds[k][1]}"></u>`).join("")}<span>${name.slice(0, 3)}</span>`;
    for (const type of ["pointerenter", "focus", "click"]) b.addEventListener(type, () => tell(d));
    bars.append(b);
  });
  tell(3);
  $("#week-keys").innerHTML = kinds.map(([k, c]) => `<span><i style="background:${c}"></i>${k}</span>`).join("");
})();

(() => {
  const examples = {
    "recall-context": ["since 12:17 PM", ["test"], "Your last test", "You were testing the demo player. The video kept playing after you switched to Skills."],
    "recall-ideas": ["about playback", ["idea"], "An idea to explore", "Show a preview as you scrub through the video. “Maybe” marks this as a suggestion to explore."],
    "recall-decisions": ["about leaving the demo", ["decision"], "The decision and why", "Pause the video when someone leaves the demo so the audio stops in the background."],
    "recall-followups": ["from this session", ["promise"], "One open promise", "The tester promised to retest on a phone. The transcript gives no deadline or result."],
    "recall-handoff": ["for the next engineer", ["test", "decision", "promise"], "Where to resume", "Check the fix on a phone. Play the demo, open Skills, then return to the video. The audio should stop and the timer should stay put."],
    "recall-daily": ["today", ["test", "decision", "promise", "idea"], "Today’s recap", "12:17 PM, video player. The team chose to pause playback on exit and planned a phone test. A scrub preview is still an idea. This recap covers one conversation."],
  };
  const buttons = $$(".pickers button");
  const show = (name) => {
    const [args, parts, title, answer] = examples[name];
    for (const b of buttons) b.setAttribute("aria-pressed", String(b.dataset.skill === name));
    for (const p of $$(".quote [data-part]")) p.classList.toggle("lit", parts.includes(p.dataset.part));
    $("#skill-id").textContent = `/${name}`;
    $("#skill-args").textContent = args;
    $("#skill-title").textContent = title;
    $("#skill-answer").textContent = answer;
  };
  for (const b of buttons)
    b.addEventListener("click", () => {
      show(b.dataset.skill);
      visit.log(`Asked “${b.textContent}”`, "", $("#skills"));
    });
  show("recall-context");

  for (const skill of $$(".skillfile")) {
    const button = $(".file button", skill);
    const status = $('[role="status"]', skill);
    const code = $("pre code", skill);
    let reset;
    const select = () => {
      code.parentElement.hidden = false;
      const selection = getSelection();
      if (selection) {
        selection.selectAllChildren(code);
        if (!selection.isCollapsed) {
          status.textContent = "Text selected. Press Command-C to copy.";
          return;
        }
      }
      status.textContent = "Select the text below and copy it manually.";
    };
    button.hidden = false;
    button.addEventListener("click", async (event) => {
      if (!event.isTrusted) return;
      clearTimeout(reset);
      status.textContent = "";
      if (!isSecureContext || !navigator.clipboard?.writeText) return select();
      try {
        await navigator.clipboard.writeText(code.textContent);
      } catch {
        return select();
      }
      status.textContent = "Copied";
      visit.log(`Copied the ${skill.dataset.name} skill`, "", $("#skills"));
      reset = setTimeout(() => (status.textContent = ""), 3500);
    });
  }
})();

(() => {
  $(".saved .shot svg").outerHTML = recallStill();
  const picture = $(".saved .shot svg");
  for (const sw of $$(".sw"))
    sw.addEventListener("click", () => {
      const on = sw.getAttribute("aria-checked") !== "true";
      sw.setAttribute("aria-checked", String(on));
      const key = sw.dataset.sw;
      if (key === "video") picture.style.opacity = on ? 1 : 0;
      const li = $(`[data-row="${key}"]`);
      if (li) {
        li.toggleAttribute("data-off", !on);
        const b = $("b", li);
        b.textContent = on ? b.dataset.on : "Nothing saved";
      }
      visit.log(`Turned ${on ? "on" : "off"} ${$("b", sw).textContent.toLowerCase()}`, "", $("#privacy"));
    });
})();

(() => {
  const places = [
    [".hero", "Opened the page", "Went back to the top"],
    ["#film-section", "Reached the film", "Went back to the film"],
    ["#zoom", "Zoomed through a year", "Zoomed through the year again"],
    ["#demo", "Reached search", "Went back to search"],
    ["#asks", "Read the three questions", "Went back to the three questions"],
    ["#skills", "Read about skills", "Went back to skills"],
    ["#privacy", "Read about privacy", "Went back to privacy"],
    ["#install", "Looked at the download", "Went back to the download"],
  ].map(([s, name, again]) => ({ e: $(s), name, again })).filter(({ e }) => e && !e.hidden);
  const began = Date.now();
  const list = $("#visit-list");
  const track = $("#visit-track");
  const search = $("#visit-search");
  const pill = $(".pill");
  const hush = $(".hush");
  const stay = $(".stay");
  let paused = false;
  let entries = [];
  let current = null;
  $("#visit").hidden = false;
  pill.hidden = false;
  const time = (ms) => new Date(ms).toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" });
  $(".track-ends .from").textContent = time(began);
  const words = (s) => {
    if (s < 50) return `${Math.max(5, Math.round(s / 5) * 5)} seconds`;
    const m = Math.round(s / 60);
    return m <= 1 ? "a minute" : m < 60 ? `${m} minutes` : "over an hour";
  };
  const hue = (i) => Sky.color(172, 5 + ((i * 1.7) % 16));
  const back = (x) => {
    const goal = x.e && $("h1, h2", x.e);
    if (goal) {
      goal.tabIndex = -1;
      goal.style.outline = "none";
      goal.focus({ preventScroll: true });
    }
    scrollTo({ top: Math.max(0, x.y()), behavior: calm.matches ? "auto" : "smooth" });
  };
  const render = () => {
    const q = search.value.trim().toLowerCase().split(/\s+/).filter(Boolean);
    const found = entries.filter((x) => q.every((w) => `${x.name} ${x.note}`.toLowerCase().includes(w))).reverse();
    list.replaceChildren(
      ...(found.length
        ? found.map((x) => {
            const li = document.createElement("li");
            const b = document.createElement("button");
            b.type = "button";
            const when = document.createElement("span");
            when.textContent = `${mmss((x.at - began) / 1000)} in`;
            const what = document.createElement("b");
            what.textContent = x.note ? `${x.name}, ${x.note}` : x.name;
            const go = document.createElement("em");
            go.textContent = "Go back";
            b.append(when, what, go);
            b.addEventListener("click", () => back(x));
            li.append(b);
            return li;
          })
        : [Object.assign(document.createElement("li"), { className: "none", textContent: entries.length ? "No matches in this visit." : paused ? "Nothing kept. Choose Resume to start again." : "Nothing kept. Scroll around and come back." })])
    );
    paint();
  };
  const paint = () => {
    const now = Date.now();
    const total = Math.max(1, now - began);
    const spans = entries.filter((x) => x.place);
    track.replaceChildren(
      ...spans.map((x, i) => {
        const s = document.createElement("i");
        const end = x.until ?? spans[i + 1]?.at ?? now;
        s.style.left = `${((x.at - began) / total) * 100}%`;
        s.style.width = `${(Math.max(0, end - x.at) / total) * 100}%`;
        s.style.background = `linear-gradient(90deg, ${hue(x.order)}, ${hue(x.order + 1)})`;
        return s;
      })
    );
    stay.textContent = words(total / 1000);
  };
  visit.log = (name, note = "", e = null, place = false) => {
    if (paused) return;
    const last = entries.at(-1);
    if (!place && last && last.name === name && Date.now() - last.at < 4000) return;
    const y = scrollY;
    const top = e ? e.getBoundingClientRect().top + y : y;
    const within = y - top;
    entries.push({ at: Date.now(), name, note, place, e, order: place ? places.findIndex((p) => p.e === e) * 1.15 : 0, y: () => (e ? e.getBoundingClientRect().top + scrollY + clamp(within, 0, e.offsetHeight) : y) });
    if (entries.length > 300) entries.shift();
    render();
  };
  const where = () => {
    if (paused || document.hidden) return;
    const mid = innerHeight * 0.5;
    const here = places.find(({ e }) => {
      const b = e.getBoundingClientRect();
      return b.top <= mid && b.bottom > mid;
    });
    if (!here || here === current) return;
    current = here;
    const before = entries.filter((x) => x.place).at(-1);
    if (before && Date.now() - before.at < 1200 && before.name !== places[0].name) entries.splice(entries.indexOf(before), 1);
    const same = entries.filter((x) => x.place).at(-1);
    if (same && same.e === here.e && !same.until) return render();
    visit.log(entries.some((x) => x.name === here.name) ? here.again : here.name, "", here.e, true);
  };
  let settle;
  addEventListener("scroll", () => {
    clearTimeout(settle);
    settle = setTimeout(where, 350);
  }, { passive: true });
  where();
  search.addEventListener("input", render);
  hush.addEventListener("click", () => {
    paused = !paused;
    if (paused) {
      const last = entries.filter((x) => x.place).at(-1);
      if (last) last.until = Date.now();
    }
    hush.textContent = paused ? "Resume" : "Pause";
    pill.toggleAttribute("data-off", paused);
    current = null;
    if (!paused) where();
    render();
  });
  $(".wipe").addEventListener("click", () => {
    entries = [];
    current = null;
    search.value = "";
    render();
  });
  track.addEventListener("click", (e) => {
    const b = track.getBoundingClientRect();
    const at = began + ((e.clientX - b.left) / b.width) * (Date.now() - began);
    const x = entries.filter((k) => k.at <= at).at(-1);
    if (x) back(x);
  });
  setInterval(() => {
    if (!paused) $(".for", pill).textContent = mmss((Date.now() - began) / 1000);
    const b = track.getBoundingClientRect();
    if (b.top < innerHeight && b.bottom > 0) paint();
  }, 1000);
})();

(() => {
  const open = () => {
    const target = location.hash.length > 1 && document.getElementById(location.hash.slice(1));
    if (!target) return;
    const box = target.id === "try" ? $("details", target) : target.closest("details");
    if (box && !box.open) {
      box.open = true;
      target.scrollIntoView();
    }
  };
  addEventListener("hashchange", open);
  open();
})();
