import { el, formatTime, message } from "./dom.js";
import { getJSON } from "./api.js";

const SPAN_SECONDS = 60;

const ambiguousResults = new WeakSet();
const speakersByResult = new WeakMap();
const firstTextByResult = new WeakMap();

export function rememberAmbiguousResults(results) {
  const groups = new Map();
  for (const result of results) {
    if (result.kind !== "audio" || !result.snippet) continue;
    const { startedAt, endedAt, stream, speaker, snippet } = result;
    const key = JSON.stringify([startedAt, endedAt, stream]);
    if (!groups.has(key)) groups.set(key, new Map());
    const speakers = groups.get(key);
    if (!speakers.has(speaker)) speakers.set(speaker, new Map());
    const group = speakers.get(speaker);
    const excerpt = excerptText(snippet);
    const previous = group.get(excerpt);
    if (previous) {
      ambiguousResults.add(previous);
      ambiguousResults.add(result);
    }
    group.set(excerpt, result);
    speakersByResult.set(result, speakers);
  }
}

export async function showTranscript(area, result, isCurrent) {
  area.replaceChildren(message("Loading what was said…"));
  const context = await getJSON("/v1/context", { at: result.startedAt, span: SPAN_SECONDS });
  if (!isCurrent()) return;
  const until = new Date(new Date(result.startedAt).getTime() + SPAN_SECONDS * 1_000).toISOString();
  let page = context.transcript;
  while (page.hasMore && page.nextSince) {
    drawTranscript(area, page, result, message("Loading what was said…"));
    const next = await getJSON("/v1/transcript", { since: page.nextSince, until }).catch(() => null);
    if (!isCurrent()) return;
    if (!next) break;
    page = { ...next, entries: [...page.entries, ...next.entries] };
  }
  drawTranscript(area, page, result,
    page.hasMore ? message("The lines after these could not be loaded.", "error") : null);
}

function drawTranscript(area, page, result, note) {
  const entries = page.entries;
  if (entries.length === 0) {
    area.replaceChildren(note ?? message("Nothing was transcribed within a minute of this time."));
    return;
  }
  const hit = confirmedHit(page, result);
  for (const [speaker, group] of speakersByResult.get(result) ?? []) {
    if (speaker === result.speaker) continue;
    for (const peer of group.values()) {
      if (!firstTextByResult.has(peer)) confirmedHit(page, peer);
    }
  }
  area.replaceChildren(el("ol", { class: "transcript" }, entries.map((entry) =>
    el("li", { class: entry === hit ? "hit" : null, "aria-current": entry === hit ? "true" : null }, [
      el("time", { datetime: entry.startedAt, text: formatTime(new Date(entry.startedAt)) }),
      el("span", { class: "speaker", text: entry.speaker ?? "Unknown speaker" }),
      el("span", { class: "said", text: entry.text }),
    ]))));
  if (note) area.append(note);
}

function confirmedHit(page, result) {
  if (result.kind !== "audio" || !result.stream ||
      !result.startedAt || !result.endedAt || !result.snippet) return;
  if (ambiguousResults.has(result)) return;
  const simultaneous = page.entries.filter(entry =>
    entry.kind === "audio" && entry.startedAt === result.startedAt &&
    entry.endedAt === result.endedAt && entry.stream === result.stream);
  const matches = simultaneous.filter(entry => entry.speaker === result.speaker);
  const excerpts = matches.filter(entry => matchesExcerpt(entry.text, result.snippet));
  if (excerpts.length > 1) ambiguousResults.add(result);
  if (excerpts.length !== 1) return;
  if (page.hasMore && !(Date.parse(page.nextSince) > Date.parse(result.startedAt))) return;
  const speakers = speakersByResult.get(result);
  if (matches.length !== 1 && !simultaneous.some(entry =>
    entry.speaker !== result.speaker && speakers?.has(entry.speaker) &&
    matchesExcerpt(entry.text, result.snippet))) return;
  const hit = excerpts[0];
  if (!ownsExcerpt(hit, result, speakers?.get(result.speaker))) return;
  const text = hit.text.normalize().trim();
  const first = firstTextByResult.get(result);
  if (first === undefined) firstTextByResult.set(result, text);
  else if (first !== text) return;
  if (matches.length === 1) return hit;
}

function ownsExcerpt(hit, result, group) {
  if (!group || group.size === 1) return true;
  const exact = group.get(hit.text.normalize().trim());
  if (exact) return exact === result;
  for (const other of group.values()) {
    if (other !== result && matchesExcerpt(hit.text, other.snippet)) return false;
  }
  return true;
}

function excerptText(snippet) {
  return snippet.replaceAll("**", "").normalize().trim();
}

function matchesExcerpt(text, snippet) {
  const speech = text.normalize().trim();
  const excerpt = excerptText(snippet);
  const fragment = excerpt.replace(/^…|…$/g, "").trim();
  if (!fragment) return false;
  if (speech === excerpt) return true;
  const left = excerpt.startsWith("…");
  const right = excerpt.endsWith("…");
  if (left && right) return speech.includes(fragment);
  if (left) return speech.endsWith(fragment);
  if (right) return snippet.includes("**") ? speech.startsWith(fragment) : speech.includes(fragment);
  return !snippet.includes("**") && speech.endsWith("\n" + fragment);
}
