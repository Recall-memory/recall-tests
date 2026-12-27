import assert from "node:assert/strict";
import test from "node:test";

class Element {
  children = [];
  listeners = {};
  value = "";
  textContent = "";
  focus() {}
  querySelectorAll() { return []; }
  addEventListener(name, handler) { this.listeners[name] = handler; }
  setAttribute(name, value) { this[name] = value; }
  append(child) { this.children.push(child); }
  replaceChildren(...children) { this.children = children; }
  get text() {
    return this.textContent + this.children.map(child => child.text ?? child).join("");
  }
}

const ids = new Map();
function byId(id) {
  if (!ids.has(id)) ids.set(id, new Element());
  return ids.get(id);
}

const buttons = [];
globalThis.document = Object.assign(new Element(), {
  getElementById: byId,
  createElement(tag) {
    const node = new Element();
    if (tag === "button") buttons.push(node);
    return node;
  },
});
globalThis.window = new Element();
globalThis.location = { hash: "" };
globalThis.sessionStorage = { getItem: () => "test" };
byId("search-form").elements = {
  q: { value: "open" }, mode: { options: [], value: "keyword" }, kind: { value: "audio" },
  app: new Element(), speaker: new Element(), when: new Element(), from: new Element(), to: new Element(),
};

const windows = ["First", "Second"].map((app, i) => ({
  app, firstSeen: 100000 * (i + 1), lastSeen: 100000 * (i + 1),
}));
const pending = new Map();
let imageResponse;
let laterSpeech = () => Response.json({}, { status: 500 });
globalThis.fetch = (address) => {
  const path = address.split("?")[0];
  if (path === "/v1/frame") return imageResponse ?? new Response("image");
  if (address.endsWith("span=1")) return Response.json({ moment: null });
  if (path === "/v1/transcript") {
    return laterSpeech(Object.fromEntries(new URL(address, "http://127.0.0.1").searchParams));
  }
  if (path === "/v1/search" || path === "/v1/frames" || path === "/v1/context") {
    const request = Promise.withResolvers();
    pending.set(path, request);
    return request.promise;
  }
  return Response.json({ names: [], windows, searches: [] });
};

await import("../Sources/RecallServer/SearchPage/app.js");
await new Promise(resolve => setImmediate(resolve));
const [first, second] = buttons.filter(button => button.class === "result");

function select(button) {
  const done = button.listeners.click();
  const frames = pending.get("/v1/frames");
  const transcript = pending.get("/v1/context");
  pending.clear();
  const startedAt = windows[button === first ? 0 : 1].firstSeen;
  return (text, status = 200) => {
    const list = button === first ? [{ id: 1, capturedAt: startedAt }] : [];
    frames.resolve(Response.json({ frames: list, error: { message: text } }, { status }));
    const entries = [{ startedAt, text }];
    transcript.resolve(Response.json({ transcript: { entries }, error: { message: text } }, { status }));
    return done;
  };
}

for (const status of [200, 500]) {
  test(`a late ${status} response leaves the newer selection intact`, async () => {
    const finishFirst = select(first);
    await select(second)("second transcript", 200);
    await finishFirst("first response", status);
    assert.match(byId("detail-heading").text, /Second/);
    assert.match(byId("transcript-area").text, /second transcript/);
    assert.match(byId("frame-area").text, /No picture/);
  });
}

test("closing detail discards a pending response", async () => {
  const finish = select(first);
  byId("detail-close").listeners.click();
  await finish("closed response", 500);
  assert.equal(byId("detail").hidden, true);
  assert.doesNotMatch(byId("frame-area").text, /closed response/);
  assert.doesNotMatch(byId("transcript-area").text, /closed response/);
});

test("current errors remain visible", async () => {
  await select(second)("current error", 500);
  assert.match(byId("frame-area").text, /current error/);
  assert.match(byId("transcript-area").text, /current error/);
});

test("closing the scrubber discards a pending image", async () => {
  const image = Promise.withResolvers();
  imageResponse = image.promise;
  await select(first)("current transcript");
  assert.match(byId("frame-area").text, /frame 1 of 1/);
  byId("detail-close").listeners.click();
  image.resolve(new Response("image"));
  await new Promise(resolve => setImmediate(resolve));
  assert.doesNotMatch(byId("frame-area").text, /No screen text/);
});

const { rememberAmbiguousResults, showTranscript } = await import("../Sources/RecallServer/SearchPage/transcript.js");
const mic = {
  kind: "audio", stream: "mic", startedAt: "2026-01-01T00:00:00Z",
  endedAt: "2026-01-01T00:00:01Z", text: "please open the map now",
};
const audio = {
  kind: "audio", stream: "mic", startedAt: mic.startedAt, endedAt: mic.endedAt,
  snippet: "please **open** the map now",
};

async function highlighted(entries, result = audio, page = {}) {
  const area = new Element();
  const done = showTranscript(area, result, () => true);
  pending.get("/v1/context").resolve(Response.json({ transcript: { entries, hasMore: false, ...page } }));
  pending.clear();
  await done;
  const rows = area.children[0].children;
  assert.equal(rows.length, entries.length);
  const hits = rows.filter(row => row.class === "hit");
  assert.deepEqual(rows.filter(row => row["aria-current"] === "true"), hits);
  return hits.map(row => rows.indexOf(row));
}

test("only the matching stream, speaker and end time are current", async () => {
  const system = { ...mic, stream: "system" };
  const other = { ...mic, speaker: "Other" };
  const longer = { ...mic, endedAt: "2026-01-01T00:00:03Z" };
  assert.deepEqual(await highlighted([system, mic, other, longer]), [1]);
  assert.deepEqual(await highlighted([system, other, longer]), []);
});

test("ambiguous and changed speech have no current row", async () => {
  assert.deepEqual(await highlighted([mic, mic], { ...audio }), []);
  assert.deepEqual(await highlighted([{ ...mic, text: "close the map" }]), []);
  assert.deepEqual(await highlighted([mic], { ...audio, stream: undefined }), []);
  assert.deepEqual(await highlighted([mic], { ...audio, kind: "screen" }), []);
});

test("identical search results stay unmarked if one disappears before first open", async () => {
  async function search(results) {
    const start = buttons.length;
    byId("search-form").listeners.submit({ preventDefault() {} });
    pending.get("/v1/search").resolve(Response.json({ results }));
    pending.clear();
    await new Promise(resolve => setImmediate(resolve));
    const found = buttons.slice(start).filter(button => button.class === "result");
    assert.equal(found.length, results.length);
    return found;
  }
  async function open(button, entry) {
    const done = button.listeners.click();
    pending.get("/v1/frames").resolve(Response.json({ frames: [] }));
    pending.get("/v1/context").resolve(Response.json({ transcript: { entries: [entry] } }));
    pending.clear();
    await done;
    const rows = byId("transcript-area").children[0].children;
    assert.equal(rows.length, 1);
    assert.equal(rows[0].class === "hit", rows[0]["aria-current"] === "true");
    byId("detail-close").listeners.click();
    return rows[0].class === "hit";
  }
  const [one, two, system] = await search([audio, { ...audio }, { ...audio, stream: "system" }]);
  assert.equal(await open(one, mic), false);
  assert.equal(await open(two, mic), false);
  assert.equal(await open(system, { ...mic, stream: "system" }), true);
  const [fresh] = await search([audio]);
  assert.equal(await open(fresh, mic), true);
});

test("a literal ellipsis cannot claim a different result before first open", async () => {
  const partial = { ...audio, snippet: "please **open** the map…" };
  const full = { ...audio };
  rememberAmbiguousResults([partial, full]);
  assert.deepEqual(await highlighted([mic], partial), []);
  assert.deepEqual(await highlighted([mic], full), [0]);
  assert.deepEqual(await highlighted([{ ...mic, text: "please open the map…" }], partial), [0]);

  const fresh = { ...partial };
  rememberAmbiguousResults([fresh]);
  assert.deepEqual(await highlighted([mic], fresh), [0]);
  assert.deepEqual(await highlighted([mic], partial), []);
});

test("clipped hits respect normalized speech and stay specific to the result group", async () => {
  const partial = { ...audio, snippet: "…**café**" };
  const full = { ...audio, snippet: "open the **café**".normalize("NFD") };
  const entry = { ...mic, text: "open the café" };
  rememberAmbiguousResults([full, partial]);
  assert.deepEqual(await highlighted([entry], partial), []);
  assert.deepEqual(await highlighted([entry], full), [0]);

  const clipped = { ...partial };
  rememberAmbiguousResults([clipped, { ...full, stream: "system" }, { ...audio }]);
  assert.deepEqual(await highlighted([entry], clipped), [0]);
});

test("a twelve-token FTS excerpt still marks its longer speech", async () => {
  const clipped = { ...audio, snippet: "please **open** the map and follow the blue line to the next…" };
  const entry = { ...mic, text: "please open the map and follow the blue line to the next station" };
  rememberAmbiguousResults([clipped, { ...audio }]);
  assert.deepEqual(await highlighted([entry], clipped), [0]);
});

test("two overlapping clipped excerpts cannot claim the same surviving speech", async () => {
  const short = { ...audio, snippet: "please **open** the map…" };
  const long = { ...audio, snippet: "please **open** the map and follow the blue line to the next…" };
  const entry = { ...mic, text: "please open the map and follow the blue line to the next station" };
  rememberAmbiguousResults([short, long]);
  assert.deepEqual(await highlighted([entry], short), []);
  assert.deepEqual(await highlighted([entry], long), []);

  const exact = { ...audio, snippet: "please **open** the map and follow the blue line to the next station" };
  rememberAmbiguousResults([{ ...short }, { ...long }, exact]);
  assert.deepEqual(await highlighted([entry], exact), [0]);
});

test("reopening a clipped result after speaker corrections cannot switch passages", async () => {
  const snippet = "please **open** the map and follow the blue line to the next…";
  const result = { ...audio, speaker: "Rowan", snippet };
  const other = { ...result, speaker: "Iris" };
  rememberAmbiguousResults([result, other]);
  const prefix = "please open the map and follow the blue line to the next ";
  const station = { ...mic, speaker: "Rowan", text: prefix + "café" };
  const hospital = { ...mic, speaker: "Iris", text: prefix + "hospital" };
  const corrected = [{ ...station, speaker: "Iris" }, { ...hospital, speaker: "Rowan" }];
  assert.deepEqual(await highlighted([station, hospital], result), [0]);
  assert.deepEqual(await highlighted(corrected, other), []);
  assert.deepEqual(await highlighted(corrected, result), []);
  assert.deepEqual(await highlighted(corrected, result), []);
  assert.deepEqual(await highlighted([hospital, station], other), [0]);
  assert.deepEqual(await highlighted([hospital, { ...station, text: station.text.normalize("NFD") }], result), [1]);

  const fresh = { ...result };
  rememberAmbiguousResults([fresh, { ...other }]);
  assert.deepEqual(await highlighted(corrected, fresh), [1]);
  assert.deepEqual(await highlighted(corrected, result), []);
});

test("unrelated same-speaker speech cannot redirect a clipped peer after corrections", async () => {
  const snippet = "please **open** the map and follow the blue line to the next…";
  const result = { ...audio, speaker: "Rowan", snippet };
  const peer = { ...result, speaker: "Iris" };
  rememberAmbiguousResults([result, peer]);
  const prefix = "please open the map and follow the blue line to the next ";
  const cafe = { ...mic, speaker: "Rowan", text: prefix + "café" };
  const hospital = { ...mic, speaker: "Iris", text: prefix + "hospital" };
  const unrelated = { ...mic, speaker: "Iris", text: "the train is due at noon" };
  const corrected = [
    { ...cafe, speaker: "Iris" },
    { ...hospital, speaker: "Rowan" },
    { ...unrelated, speaker: "Rowan" },
  ];
  const original = [cafe, hospital, unrelated];
  assert.deepEqual(await highlighted(original, result), [0]);
  assert.deepEqual(await highlighted(corrected, peer), []);
  assert.deepEqual(await highlighted([cafe, hospital], peer), [1]);

  const fresh = { ...peer };
  rememberAmbiguousResults([{ ...result }, fresh]);
  assert.deepEqual(await highlighted(original, fresh), []);
  assert.deepEqual(await highlighted(corrected, fresh), []);
  assert.deepEqual(await highlighted([cafe, hospital], fresh), [1]);

  const alone = { ...peer };
  rememberAmbiguousResults([{ ...result }, alone]);
  assert.deepEqual(await highlighted([hospital, unrelated], alone), []);
  assert.deepEqual(await highlighted(corrected, alone), [0]);
});

test("closed and incomplete contexts cannot establish another speaker’s match", async () => {
  const result = { ...audio, speaker: "Rowan", snippet: "please **open** the map…" };
  const other = { ...result, speaker: "Iris" };
  rememberAmbiguousResults([result, other]);
  const entries = [result, other].map(({ speaker }) => ({ ...mic, speaker }));
  let current = true;
  const done = showTranscript(new Element(), result, () => current);
  current = false;
  pending.get("/v1/context").resolve(Response.json({ transcript: { entries } }));
  pending.clear();
  await done;
  assert.deepEqual(await highlighted(entries, result, { hasMore: true, nextSince: mic.startedAt }), []);
  const changed = { ...entries[1], text: "please open the map later" };
  assert.deepEqual(await highlighted([changed, entries[0]], other), [0]);
});

test("a stale or inconclusive response cannot establish a clipped match", async () => {
  const result = { ...audio, snippet: "please **open** the map…" };
  const done = showTranscript(new Element(), result, () => false);
  pending.get("/v1/context").resolve(Response.json({ transcript: { entries: [mic] } }));
  pending.clear();
  await done;
  assert.deepEqual(await highlighted([mic], result, { hasMore: true }), []);
  assert.deepEqual(await highlighted([mic, { ...mic, text: "other" }], result), []);
  assert.deepEqual(await highlighted([{ ...mic, text: "please open the map later" }], result), [0]);
});

test("reopening an ambiguous result cannot mark the surviving row", async () => {
  const result = { ...audio };
  assert.deepEqual(await highlighted([mic, mic], result), []);
  assert.deepEqual(await highlighted([mic], result), []);
  assert.deepEqual(await highlighted([mic], { ...result }), [0]);
});

test("a closed detail cannot mark a result ambiguous", async () => {
  const result = { ...audio };
  let current = true;
  const done = showTranscript(new Element(), result, () => current);
  current = false;
  pending.get("/v1/context").resolve(Response.json({ transcript: { entries: [mic, mic] } }));
  pending.clear();
  await done;
  assert.deepEqual(await highlighted([mic], result), [0]);
});

test("different speech at the same time does not make a result permanently ambiguous", async () => {
  const result = { ...audio };
  assert.deepEqual(await highlighted([mic, { ...mic, text: "close the map" }], result), []);
  assert.deepEqual(await highlighted([mic], result), [0]);
});

test("search excerpts can be bolded or clipped within longer speech", async () => {
  for (const snippet of ["…**open** the map…", "please open…", "…map now", "…**map** now", "please **open**…"]) {
    assert.deepEqual(await highlighted([mic], { ...audio, snippet }), [0]);
  }
  assert.deepEqual(await highlighted([mic], { ...audio, snippet: "…" }), []);
});

test("a later page must begin after the selected second", async () => {
  const page = { hasMore: true, nextSince: mic.endedAt };
  assert.deepEqual(await highlighted([mic], audio, page), [0]);
  assert.deepEqual(await highlighted([mic], audio, { ...page, nextSince: mic.startedAt }), []);
  assert.deepEqual(await highlighted([mic], audio, { hasMore: true }), []);
  assert.deepEqual(await highlighted([mic], audio), [0]);
  const result = { ...audio };
  assert.deepEqual(await highlighted([mic, mic], result, { hasMore: true }), []);
  assert.deepEqual(await highlighted([mic], result), []);
});

test("Unicode speech matches across equivalent accent forms without a speaker name", async () => {
  for (const words of ["café", "地図を開く", "👩🏽‍💻", "తెలుగు"]) {
    const entry = { ...mic, text: words.normalize("NFD") };
    const result = { ...audio, snippet: `**${words}**` };
    assert.deepEqual(await highlighted([entry], result), [0]);
  }
});

test("a complete excerpt cannot match a fragment of changed speech", async () => {
  for (const [original, changed] of [
    ["open", "do not open"], ["打开", "不要打开"], ["👩", "👩🏽‍💻"],
  ]) {
    for (const snippet of [original, `**${original}**`]) {
      assert.deepEqual(await highlighted([{ ...mic, text: changed }], { ...audio, snippet }), []);
    }
  }
  assert.deepEqual(await highlighted([mic], { ...audio, snippet: "**open**…" }), []);
  assert.deepEqual(await highlighted([mic], { ...audio, snippet: "…**open**" }), []);
});

test("meaning search may return an interior chunk without highlighting", async () => {
  const chunk = "open the map now ".repeat(10);
  const entry = { ...mic, text: "earlier ".repeat(180) + chunk };
  assert.deepEqual(await highlighted([entry], { ...audio, snippet: chunk.slice(0, 160) + "…" }), [0]);
  const multiline = { ...mic, text: "first line\nopen the map" };
  assert.deepEqual(await highlighted([multiline], { ...audio, snippet: "open the map" }), [0]);
});

const after = (number) => new Date(Date.parse(mic.startedAt) + number * 1_000).toISOString();
const line = (number) => ({
  ...mic, startedAt: after(number), endedAt: after(number + 1), text: `line ${number}`,
});

function openSpeech(result, page, later, isCurrent = () => true) {
  const usual = laterSpeech;
  const asked = [];
  laterSpeech = (query) => {
    asked.push(query);
    return later(query);
  };
  const area = new Element();
  const shown = showTranscript(area, result, isCurrent);
  pending.get("/v1/context").resolve(Response.json({ transcript: page }));
  pending.clear();
  return { area, asked, done: shown.finally(() => { laterSpeech = usual; }) };
}

test("speech that does not fit one reply is loaded to the end of the minute", async () => {
  const pages = {
    [after(10)]: { entries: [line(10), line(20)], hasMore: true, nextSince: after(30) },
    [after(30)]: { entries: [line(30), line(59)], hasMore: false },
  };
  const result = { ...audio, startedAt: after(20), endedAt: after(21), snippet: "**line** 20" };
  const { area, asked, done } = openSpeech(
    result,
    { entries: [line(0)], hasMore: true, nextSince: after(10) },
    ({ since }) => Response.json(pages[since]),
  );
  await done;
  const rows = area.children[0].children;
  assert.deepEqual(rows.map(row => row.children[2].text), ["line 0", "line 10", "line 20", "line 30", "line 59"]);
  assert.deepEqual(rows.map(row => row.class === "hit"), [false, false, true, false, false]);
  assert.deepEqual(asked, [
    { since: after(10), until: after(80) }, { since: after(30), until: after(80) },
  ]);
  assert.equal(area.children.length, 1);
});

test("speech that fails to load later keeps the first lines and says so", async () => {
  const { area, done } = openSpeech(
    { ...audio },
    { entries: [mic], hasMore: true, nextSince: after(10) },
    () => Response.json({}, { status: 500 }),
  );
  await done;
  assert.equal(area.children[0].children.length, 1);
  assert.match(area.text, /please open the map now/);
  assert.match(area.text, /could not be loaded/);
});

test("a closed result asks for no more speech and draws none", async () => {
  let current = true;
  const { area, asked, done } = openSpeech(
    { ...audio },
    { entries: [mic], hasMore: true, nextSince: after(10) },
    () => {
      current = false;
      return Response.json({ entries: [line(10)], hasMore: true, nextSince: after(30) });
    },
    () => current,
  );
  await done;
  assert.equal(asked.length, 1);
  assert.doesNotMatch(area.text, /line 10/);
});

test("the first lines show while later speech is still loading", async () => {
  const waiting = Promise.withResolvers();
  const asked = Promise.withResolvers();
  const result = { ...audio, startedAt: after(10), endedAt: after(11), snippet: "**line** 10" };
  const opened = openSpeech(
    result,
    { entries: [line(0)], hasMore: true, nextSince: after(10) },
    () => {
      asked.resolve();
      return waiting.promise;
    },
  );
  await asked.promise;
  assert.match(opened.area.text, /line 0/);
  assert.match(opened.area.text, /Loading what was said/);
  waiting.resolve(Response.json({ entries: [line(10)], hasMore: false }));
  await opened.done;
  assert.deepEqual(opened.area.children[0].children.map(row => row.class === "hit"), [false, true]);
  assert.doesNotMatch(opened.area.text, /Loading what was said/);
});
