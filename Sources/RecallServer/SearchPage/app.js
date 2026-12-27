import { el, message, formatDay, formatTime } from "./dom.js";
import { PageError, getJSON, startSession } from "./api.js";
import { loadFilterChoices, searchParameters, syncControls } from "./filters.js";
import { enableArrowKeys, renderResults, resultItem } from "./results.js";
import { showFrames } from "./scrubber.js";
import { rememberAmbiguousResults, showTranscript } from "./transcript.js";

const HOUR_MS = 60 * 60_000;
const AROUND_MS = HOUR_MS / 2;
const PAUSED = "Recall is paused, so nothing new is saved. "
  + "Choose Resume Recording in the Recall menu to start again.";

const form = document.getElementById("search-form");
const status = document.getElementById("status");
const results = document.getElementById("results");
const detail = document.getElementById("detail");
const query = document.getElementById("query");

let searchAbort = null;
let detailGeneration = 0;
let stopFrames = () => {};
let openedFrom = null;
let searched = false;

function showProblem(error) {
  status.textContent = "";
  results.replaceChildren(message(error.message, "error"));
  if (error instanceof PageError && error.kind !== "server") {
    for (const control of form.elements) control.disabled = true;
  }
}

async function search() {
  const parameters = searchParameters(form);
  if (!parameters.q) return;
  searched = true;
  searchAbort?.abort();
  searchAbort = new AbortController();
  status.textContent = "Searching…";
  try {
    const answer = await getJSON("/v1/search", parameters, searchAbort.signal);
    rememberAmbiguousResults(answer.results);
    renderResults(results, answer.results, openResult);
    const count = answer.results.length;
    const note = answer.note ? ` ${answer.note}` : "";
    status.textContent = count === 0
      ? `Nothing found for "${parameters.q}". Try fewer words, another mode, or a wider time range.${note}`
      : `${count} result${count === 1 ? "" : "s"}. Press ↓ to browse.${note}`;
  } catch (error) {
    if (error.name !== "AbortError") showProblem(error);
  }
}

async function openResult(result, button) {
  const generation = ++detailGeneration;
  const isCurrent = () => generation === detailGeneration;
  openedFrom = button;
  stopFrames();
  const time = new Date(result.startedAt);
  const heading = document.getElementById("detail-heading");
  const who = result.kind === "audio" ? (result.speaker ?? "Unknown speaker") : result.app;
  heading.textContent = [momentName(time), who].filter(Boolean).join(", ");
  detail.hidden = false;
  heading.focus();
  const frameArea = document.getElementById("frame-area");
  const transcriptArea = document.getElementById("transcript-area");
  const showError = (area, error) => {
    if (isCurrent()) area.replaceChildren(message(error.message, "error"));
  };
  await Promise.all([
    showFrames(frameArea, time, isCurrent).then(stop => {
      if (isCurrent()) stopFrames = stop;
      else stop?.();
    }, error => showError(frameArea, error)),
    showTranscript(transcriptArea, result, isCurrent).catch(error => showError(transcriptArea, error)),
  ]);
}

function closeDetail() {
  ++detailGeneration;
  stopFrames();
  stopFrames = () => {};
  detail.hidden = true;
  (openedFrom ?? query).focus();
}

function momentName(time) {
  return `${formatDay(time)}, ${formatTime(time)}`;
}

function linkedTime(value) {
  if (!value) return null;
  const at = new Date(/^\d+$/.test(value) ? Number(value) * 1000 : value);
  return Number.isNaN(at.getTime()) ? null : at;
}

function around(at) {
  return {
    since: new Date(at.getTime() - AROUND_MS).toISOString(),
    until: new Date(at.getTime() + AROUND_MS).toISOString(),
  };
}

function applyAt(at) {
  const local = (ms) =>
    new Date(ms - new Date(ms).getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
  form.elements.when.value = "custom";
  form.elements.from.value = local(at.getTime() - AROUND_MS);
  form.elements.to.value = local(at.getTime() + AROUND_MS);
  if (form.elements.to.value <= form.elements.from.value) {
    form.elements.to.value = local(at.getTime() + AROUND_MS + HOUR_MS);
  }
}

async function start() {
  const at = linkedTime(new URLSearchParams(location.hash.slice(1)).get("at"));
  try {
    await startSession();
    await loadFilterChoices(form);
  } catch (error) {
    showProblem(error);
    return;
  }
  if (at) applyAt(at);
  syncControls(form);
  if (at) {
    showMoment(at);
    return;
  }
  status.textContent = "Type a word or a description and press Enter.";
  query.focus();
  showStartingPoints();
}

async function showMoment(at) {
  const hint = `Type a word to search the 30 minutes either side of ${momentName(at)}.`;
  status.textContent = hint;
  openResult({ kind: "screen", startedAt: at.toISOString() }, null);
  const [activity, recording] = await Promise.allSettled([
    getJSON("/v1/activity", { ...around(at), limit: 100 }),
    getJSON("/v1/recording"),
  ]);
  if (searched) return;
  const places = activity.status === "fulfilled" ? placesNear(at, activity.value.windows) : [];
  if (places.length > 0) {
    results.replaceChildren(windowList(places, "On screen around then", firstSeen));
  }
  if (isPaused(recording)) status.textContent = `${hint} ${PAUSED}`;
}

function isPaused(recording) {
  return recording.status === "fulfilled" && recording.value.paused;
}

async function showStartingPoints() {
  const [activity, searches, recording] = await Promise.allSettled([
    getJSON("/v1/activity", { limit: 30 }),
    getJSON("/v1/searches", { limit: 8 }),
    getJSON("/v1/recording"),
  ]);
  if (searched) return;
  const windows = activity.status === "fulfilled" ? lastPlaces(activity.value.windows) : [];
  const queries = searches.status === "fulfilled" ? searches.value.searches : [];
  const sections = [];
  if (windows.length > 0) sections.push(windowList(windows, "Pick up where you left off", justBeforeLeaving));
  if (queries.length > 0) sections.push(recentSearches(queries));
  results.replaceChildren(...sections);
  if (isPaused(recording)) {
    status.textContent = PAUSED;
  } else if (activity.status === "fulfilled" && activity.value.windows.length === 0
    && queries.length === 0) {
    status.textContent = "No windows were saved in the last 2 hours. Search to find speech or anything older.";
  }
}

function placesNear(at, windows) {
  const gap = (visit) =>
    Math.max(new Date(visit.firstSeen) - at, at - new Date(visit.lastSeen), 0);
  return lastPlaces(windows.toSorted((a, b) => gap(a) - gap(b)))
    .sort((a, b) => firstSeen(b) - firstSeen(a));
}

function lastPlaces(windows) {
  const seen = new Set();
  return windows.filter((visit) => {
    if (visit.url?.startsWith(location.origin)) return false;
    const place = visit.url ? `${visit.app} ${visit.url.split(/[?#]/)[0]}` : visit.app;
    if (seen.has(place)) return false;
    seen.add(place);
    return true;
  }).slice(0, 5);
}

function firstSeen(visit) {
  return new Date(visit.firstSeen);
}

function justBeforeLeaving(visit) {
  return new Date(Math.max(firstSeen(visit).getTime(), new Date(visit.lastSeen).getTime() - 10_000));
}

function windowList(windows, title, opensAt) {
  const items = windows.map((visit) => resultItem({
    kind: "screen",
    startedAt: opensAt(visit).toISOString(),
    app: visit.app,
    windowTitle: visit.windowTitle,
    url: visit.url,
    snippet: "",
  }, openResult));
  return el("section", { class: "day", "aria-labelledby": "windows-heading" }, [
    el("h3", { id: "windows-heading", text: title }),
    el("ul", { class: "result-list" }, items),
  ]);
}

function recentSearches(queries) {
  const pick = (text) => {
    query.value = text;
    query.focus();
    search();
  };
  return el("section", { class: "recent", "aria-labelledby": "recent-heading" }, [
    el("h3", { id: "recent-heading", text: "Your web searches from the last day" }),
    el("ul", {}, queries.map((item) =>
      el("li", {}, el("button", { type: "button", text: item.query, onclick: () => pick(item.query) })))),
  ]);
}

form.addEventListener("submit", (event) => {
  event.preventDefault();
  search();
});
form.addEventListener("change", (event) => {
  syncControls(form);
  if (event.target.name !== "q") search();
});
document.getElementById("detail-close").addEventListener("click", closeDetail);
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && !detail.hidden) closeDetail();
  const typing = event.target.closest("input, select, textarea");
  if (event.key === "/" && !typing && !event.metaKey && !event.ctrlKey && !event.altKey) {
    event.preventDefault();
    query.focus();
    query.select();
  }
});
window.addEventListener("hashchange", () => {
  if (location.hash.includes("ticket=")) location.reload();
});
enableArrowKeys(results, query);
start();
