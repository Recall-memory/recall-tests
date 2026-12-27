process.env.TZ = "America/New_York";

import assert from "node:assert/strict";
import test from "node:test";

class Element {
  children = [];
  listeners = {};
  value = "";
  textContent = "";
  hidden = true;
  focus() { focused = this; }
  querySelectorAll() { return []; }
  addEventListener(name, handler) { this.listeners[name] = handler; }
  setAttribute(name, value) { this[name] = value; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  get text() {
    return this.textContent + this.children.map(child => child.text ?? child).join(" ");
  }
}

let focused;
let ids;
let requests;
let reply;

const byId = (id) => {
  if (!ids.has(id)) ids.set(id, new Element());
  return ids.get(id);
};
const settled = async () => {
  for (let turn = 0; turn < 20; turn += 1) await new Promise(resolve => setImmediate(resolve));
};
const buttonsIn = (node) => (node.children ?? []).flatMap(child =>
  child.class === "result" ? [child] : buttonsIn(child));

const moment = Math.floor(new Date(2026, 10, 28, 14, 3, 5).getTime() / 1000);
const iso = (seconds) => new Date(seconds * 1000).toISOString();
const notes = {
  app: "Notes", windowTitle: "Packing list", startedAt: iso(moment), text: "Passport\nCharger",
};

globalThis.document = Object.assign(new Element(), {
  getElementById: byId,
  createElement: () => new Element(),
});
globalThis.window = new Element();
globalThis.history = { replaceState() {} };
globalThis.sessionStorage = { getItem: () => "test", setItem() {} };
globalThis.fetch = async (address) => {
  const url = new URL(address, "http://127.0.0.1");
  const query = Object.fromEntries(url.searchParams);
  requests.push({ path: url.pathname, query });
  const answer = await reply(url.pathname, query);
  return answer instanceof Response ? answer : Response.json(answer);
};

function answers({ frames = [], saved = notes, windows = [], paused = false } = {}) {
  return (path, query) => {
    if (path === "/v1/frames") return { frames };
    if (path === "/v1/activity") return { windows };
    if (path === "/v1/recording") return { paused };
    if (path === "/v1/context" && query.span === "1") return { moment: saved };
    if (path === "/v1/context") return { transcript: { entries: [], hasMore: false } };
    return { names: [], modes: ["keyword"], searches: [], token: "test" };
  };
}

let visits = 0;
async function openPage(hash, answer) {
  ids = new Map();
  requests = [];
  focused = undefined;
  reply = answer;
  globalThis.location = { hash, pathname: "/ui/", search: "", origin: "http://127.0.0.1" };
  byId("search-form").elements = Object.fromEntries(
    ["q", "mode", "kind", "app", "speaker", "when", "from", "to"].map(name => [name, new Element()]));
  byId("search-form").elements.mode.options = [];
  await import(`../Sources/RecallServer/SearchPage/app.js?visit=${++visits}`);
  await settled();
}

test("a link to a moment opens that moment instead of an empty search", async () => {
  await openPage(`#ticket=x&at=${moment}`, answers({
    windows: [{ app: "Mail", windowTitle: "Booking", firstSeen: iso(moment - 600), lastSeen: iso(moment - 60) }],
  }));

  assert.equal(byId("detail").hidden, false);
  assert.match(byId("detail-heading").text, /November 28, 2026, 0?2:03:05\sPM$/);
  assert.equal(focused, byId("detail-heading"));
  assert.match(byId("frame-area").text, /Passport/);
  assert.match(byId("status").textContent, /30 minutes either side of .*0?2:03:05\sPM/);
  assert.match(byId("results").text, /On screen around then/);
  assert.match(byId("results").text, /Booking/);
  assert.match(byId("results").text, /0?1:53:05\sPM/);
  assert.doesNotMatch(byId("results").text, /Pick up where you left off/);
  const activity = requests.find(request => request.path === "/v1/activity").query;
  assert.equal(Date.parse(activity.since), (moment - 1800) * 1000);
  assert.equal(Date.parse(activity.until), (moment + 1800) * 1000);
  const serverMaximum = 100;
  assert.equal(Number(activity.limit), serverMaximum);
  assert.equal(byId("search-form").elements.when.value, "custom");
});

test("the window that was on screen stays in the list of a busy half hour", async () => {
  const visit = (app, first, last) => ({
    app, windowTitle: `${app} window`, firstSeen: iso(moment + first), lastSeen: iso(moment + last),
  });
  const later = [6, 5, 4, 3, 2, 1].map(step => visit(`Later${step}`, step * 200, step * 200 + 60));
  await openPage(`#ticket=x&at=${moment}`, answers({ windows: [...later, visit("Current", -30, 30)] }));

  const shown = buttonsIn(byId("results")).map(button => button.text);
  assert.equal(shown.length, 5);
  assert.match(shown[4], /Current/);
  assert.match(shown[0], /Later4/);
});

test("a late list of windows does not replace search results", async () => {
  const late = Promise.withResolvers();
  const answer = answers();
  await openPage(`#ticket=x&at=${moment}`, (path, query) => {
    if (path === "/v1/activity") return late.promise;
    return path === "/v1/search" ? { results: [] } : answer(path, query);
  });
  byId("search-form").elements.q.value = "passport";
  byId("search-form").listeners.submit({ preventDefault() {} });
  await settled();
  late.resolve({ windows: [{ app: "Mail", firstSeen: iso(moment), lastSeen: iso(moment) }] });
  await settled();
  assert.doesNotMatch(byId("results").text, /On screen around then/);
});

test("the time filter holds the linked moment when clocks spring forward", async () => {
  const change = Date.UTC(2026, 2, 8, 7, 10) / 1000;
  await openPage(`#ticket=x&at=${change}`, answers());
  const { from, to } = byId("search-form").elements;
  assert.equal(from.value, "2026-03-08T01:40");
  assert.equal(to.value, "2026-03-08T03:40");
});

for (const minutes of [5 * 60 + 35, 5 * 60 + 45, 6 * 60 + 20]) {
  test(`the time filter holds a moment ${minutes} minutes into the day clocks fall back`, async () => {
    const linked = Date.UTC(2026, 10, 1, 0, minutes);
    await openPage(`#ticket=x&at=${linked / 1000}`, answers());
    const { from, to } = byId("search-form").elements;
    assert.ok(new Date(from.value) <= linked);
    assert.ok(new Date(to.value) > linked);
  });
}

test("closing a moment opened from a link leaves the reader in the search box", async () => {
  await openPage(`#ticket=x&at=${moment}`, answers());
  byId("detail-close").listeners.click();
  assert.equal(byId("detail").hidden, true);
  assert.equal(focused, byId("query"));
});

test("a paused recorder is mentioned after which moment is shown", async () => {
  await openPage(`#ticket=x&at=${moment}`, answers({ paused: true }));
  assert.match(byId("status").textContent, /30 minutes either side.*Recall is paused/);
  await openPage(`#ticket=x&at=${moment}`, answers());
  assert.doesNotMatch(byId("status").textContent, /paused/);
  await openPage("#ticket=x", answers({ paused: true }));
  assert.match(byId("status").textContent, /^Recall is paused/);
});

test("a quiet start speaks only of windows, because speech is not checked", async () => {
  await openPage("#ticket=x", answers());
  assert.match(byId("status").textContent, /^No windows were saved in the last 2 hours\..*speech/);
});

test("a page that cannot tell whether recording is paused still shows the moment", async () => {
  const visit = { app: "Mail", firstSeen: iso(moment), lastSeen: iso(moment) };
  const answer = answers({ windows: [visit] });
  await openPage(`#ticket=x&at=${moment}`, (path, query) =>
    path === "/v1/recording" ? new Response("{}", { status: 500 }) : answer(path, query));
  assert.match(byId("results").text, /On screen around then/);
  assert.doesNotMatch(byId("status").textContent, /paused/);
});

test("a late paused notice does not replace a search result count", async () => {
  const late = Promise.withResolvers();
  const answer = answers();
  await openPage(`#ticket=x&at=${moment}`, (path, query) => {
    if (path === "/v1/recording") return late.promise;
    return path === "/v1/search" ? { results: [] } : answer(path, query);
  });
  byId("search-form").elements.q.value = "passport";
  byId("search-form").listeners.submit({ preventDefault() {} });
  await settled();
  late.resolve({ paused: true });
  await settled();
  assert.match(byId("status").textContent, /^Nothing found/);
});

for (const hash of ["#ticket=x", "#ticket=x&at=soon"]) {
  test(`a page opened with ${hash} still starts at the search box`, async () => {
    await openPage(hash, answers({
      windows: [{ app: "Mail", windowTitle: "Booking", firstSeen: iso(moment), lastSeen: iso(moment) }],
    }));
    assert.equal(byId("detail").hidden, true);
    assert.equal(focused, byId("query"));
    assert.match(byId("results").text, /Pick up where you left off/);
  });
}

async function openResultWithoutPicture(answer) {
  await openPage("#ticket=x", (path, query) => path === "/v1/activity"
    ? { windows: [{ ...notes, firstSeen: iso(moment), lastSeen: iso(moment) }] }
    : answer(path, query));
  requests = [];
  await buttonsIn(byId("results"))[0].listeners.click();
  await settled();
  return byId("frame-area").text;
}

test("an opened result with no picture shows its saved screen text", async () => {
  const shown = await openResultWithoutPicture(answers());
  assert.match(shown, /No picture/);
  assert.match(shown, /Screen text saved at or just before 0?2:03:05\sPM/);
  assert.match(shown, /Packing list/);
  assert.match(shown, /Passport\nCharger/);
});

test("the text lookup stays inside the second the result was saved", async () => {
  await openResultWithoutPicture(answers());
  const lookup = requests.find(request => request.path === "/v1/context" && request.query.span === "1");
  const linkAllowance = 2000;
  assert.equal(Date.parse(lookup.query.at) + linkAllowance, (moment + 1) * 1000);
});

test("an opened result with neither picture nor text says so", async () => {
  const shown = await openResultWithoutPicture(answers({ saved: null }));
  assert.match(shown, /No picture/);
  assert.match(shown, /No screen text was saved at 0?2:03:05\sPM/);
});

async function openResultWithPicture(secondsAway, pictured) {
  const frame = moment - secondsAway;
  const answer = answers();
  return openResultWithoutPicture((path, query) => {
    if (path === "/v1/frames") return { frames: [{ id: 1, capturedAt: iso(frame) }] };
    if (path === "/v1/frame") return new Response("image");
    const isFrameText = path === "/v1/context" && query.span === "1" && Date.parse(query.at) === frame * 1000;
    return isFrameText ? { moment: pictured } : answer(path, query);
  });
}

const mail = { app: "Mail", windowTitle: "Booking", startedAt: iso(moment - 290), text: "Seat 14A" };

test("a picture from minutes away does not stand in for the opened text", async () => {
  const shown = await openResultWithPicture(290, mail);
  assert.match(shown, /Seat 14A/);
  assert.match(shown, /Screen text saved at or just before 0?2:03:05\sPM/);
  assert.match(shown, /Passport/);
});

test("the same text is not shown twice beside an older picture", async () => {
  const shown = await openResultWithPicture(290, notes);
  assert.equal(shown.match(/Passport/g).length, 1);
});

test("a picture taken seconds later does not hide the opened text", async () => {
  const shown = await openResultWithPicture(-9, mail);
  assert.match(shown, /Seat 14A/);
  assert.match(shown, /Passport/);
});

test("a failed lookup for the picture still shows the opened text", async () => {
  const frame = moment - 290;
  const answer = answers();
  const shown = await openResultWithoutPicture((path, query) => {
    if (path === "/v1/frames") return { frames: [{ id: 1, capturedAt: iso(frame) }] };
    const isFrameText = path === "/v1/context" && Date.parse(query.at) === frame * 1000;
    return isFrameText ? Response.json({}, { status: 500 }) : answer(path, query);
  });
  assert.match(shown, /Passport/);
});

test("a picture from the opened moment needs no second text", async () => {
  const shown = await openResultWithPicture(4, notes);
  assert.equal(shown.match(/Passport/g).length, 1);
  assert.doesNotMatch(shown, /at or just before/);
});

test("a failed text lookup keeps the note about the picture", async () => {
  const answer = answers();
  const shown = await openResultWithoutPicture((path, query) =>
    path === "/v1/context" && query.span === "1"
      ? Response.json({ error: { message: "The history is busy." } }, { status: 500 })
      : answer(path, query));
  assert.match(shown, /No picture/);
  assert.match(shown, /The history is busy/);
});

test("closing the result discards a late text lookup", async () => {
  const answer = answers();
  const late = Promise.withResolvers();
  await openPage("#ticket=x", (path, query) => {
    if (path === "/v1/activity") {
      return { windows: [{ ...notes, firstSeen: iso(moment), lastSeen: iso(moment) }] };
    }
    return path === "/v1/context" && query.span === "1" ? late.promise : answer(path, query);
  });
  const done = buttonsIn(byId("results"))[0].listeners.click();
  await settled();
  byId("detail-close").listeners.click();
  late.resolve({ moment: notes });
  await done;
  assert.doesNotMatch(byId("frame-area").text, /Passport/);
});

const nodesIn = (node) => [node, ...(node.children ?? []).flatMap(nodesIn)];
const inFrames = (matches) => nodesIn(byId("frame-area")).find(matches);
const shownPicture = () => inFrames(node => node.class === "frame");

async function press(name) {
  inFrames(node => node.textContent === name).listeners.click();
  await settled();
}

function twoFrames(failingPath) {
  const answer = answers();
  const later = moment + 2;
  return (path, query) => {
    if (path === "/v1/frames") {
      return { frames: [{ id: 1, capturedAt: iso(moment) }, { id: 2, capturedAt: iso(later) }] };
    }
    const isLater = query.id === "2" || Date.parse(query.at) === later * 1000;
    if (path === failingPath && isLater) {
      return Response.json({ error: { message: "This part is gone." } }, { status: 404 });
    }
    return path === "/v1/frame" ? new Response("image") : answer(path, query);
  };
}

test("a picture that cannot be loaded does not leave the one before under its time", async () => {
  await openResultWithoutPicture(twoFrames("/v1/frame"));
  assert.ok(shownPicture());
  await press("Next frame");
  assert.match(byId("frame-area").text, /frame 2 of 2/);
  assert.equal(shownPicture(), undefined);
  assert.match(inFrames(node => node["aria-live"] === "polite").text, /0?2:03:07\sPM/);
  assert.match(byId("frame-area").text, /This part is gone/);
  assert.match(byId("frame-area").text, /Passport/);
  await press("Previous frame");
  assert.ok(shownPicture());
  assert.doesNotMatch(byId("frame-area").text, /This part is gone/);
});

test("a picture is shown even when its text cannot be loaded", async () => {
  await openResultWithoutPicture(twoFrames("/v1/context"));
  const before = shownPicture().src;
  await press("Next frame");
  assert.match(byId("frame-area").text, /This part is gone/);
  assert.notEqual(shownPicture().src, before);
});

function manyFrames(failsAt = Infinity) {
  const serverMaximum = 1000;
  const saved = Array.from({ length: 3000 }, (_, index) => ({
    id: index + 1, capturedAt: iso(moment - 300 + Math.floor(index / 5)),
  }));
  const answer = answers();
  let requests = 0;
  return (path, query) => {
    if (path === "/v1/frame") return new Response("image");
    if (path !== "/v1/frames") return answer(path, query);
    if (++requests >= failsAt) {
      return Response.json({ error: { message: "The pictures are gone." } }, { status: 500 });
    }
    const found = saved.filter(({ capturedAt }) =>
      Date.parse(capturedAt) >= Date.parse(query.since) && Date.parse(capturedAt) < Date.parse(query.until));
    return { frames: found.slice(0, serverMaximum), hasMore: found.length > serverMaximum };
  };
}

test("the opened time is found among more frames than one reply holds", async () => {
  const shown = await openResultWithoutPicture(manyFrames());
  assert.match(shown, /0?2:03:05\sPM, frame 1501 of 3000/);
});

test("the nearest loaded frame shows when a later reply fails", async () => {
  const shown = await openResultWithoutPicture(manyFrames(2));
  assert.match(shown, /0?2:01:24\sPM, frame \d+ of 1000/);
  assert.match(shown, /Passport/);
  assert.doesNotMatch(shown, /The pictures are gone/);
});

test("an error shows when no frame could be loaded", async () => {
  const shown = await openResultWithoutPicture(manyFrames(1));
  assert.match(shown, /The pictures are gone/);
});
