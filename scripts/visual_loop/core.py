from __future__ import annotations

import base64
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import hashlib
import json
import re
import subprocess
import uuid


UNAVAILABLE = {
    "kind": "screen_stills_status", "status": "unavailable", "reason": "no_shareable_image",
    "note": ("Unavailable. Nothing was shared, and no other image stands in for it. Either no image "
             "was saved then, it is not saved yet, or Recall's sharing rules keep it back. Recall "
             "does not say which. Recall also keeps back pictures from before it could check them, "
             "ones recorded while private windows were included, and, if a browser was running, ones "
             "from before the user excluded another website. The user can check the session in Recall "
             "under Settings → AI Apps on This Mac → Manage. Do not assume permission is pending or "
             "that an image exists."),
}


NOT_READY = {
    "kind": "screen_stills_status", "status": "unavailable", "reason": "not_ready",
    "note": ("Unavailable. Nothing was looked up or shared. The Mac may be locked, image access may "
             "have changed, another request may be waiting for review, or this connection asked too "
             "often. Wait a minute and try again."),
}


class Hold(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Hold(reason)


def stamp(instant):
    return instant.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def when(text):
    require(isinstance(text, str) and re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,3})?Z", text
    ), "bad_time")
    try:
        return datetime.fromisoformat(text[:-1] + "+00:00")
    except ValueError:
        raise Hold("bad_time") from None


@dataclass(frozen=True)
class Scene:
    first: str
    middle: str
    last: str
    since: str
    until: str

    @property
    def interval(self):
        return dict(since=self.since, until=self.until)

    @property
    def missing(self):
        return dict(at=stamp(when(self.since) - timedelta(hours=6)))


@dataclass(frozen=True)
class Reply:
    text: str
    images: tuple[bytes, ...]

    @classmethod
    def parse(cls, payload, call):
        entries = payload.get("input")
        require(isinstance(entries, list), "missing_input")
        outputs = [x for x in entries if isinstance(x, dict)
                   and x.get("type") == "function_call_output" and x.get("call_id") == call]
        require(len(outputs) == 1, "wrong_call")
        data = outputs[0].get("output")
        if isinstance(data, str):
            data = [dict(type="input_text", text=data)]
        require(isinstance(data, list) and 1 <= len(data) <= 5, "bad_tool_output")
        texts, images = [], []
        for part in data:
            require(isinstance(part, dict), "bad_content_block")
            if part.get("type") in ("input_text", "text"):
                value = part.get("text")
                require(isinstance(value, str) and len(value) < 16_384 and
                        "data:image/" not in value and not re.search(r"[a-zA-Z0-9+/]{256}", value),
                        "unexpected_content")
                texts.append(value)
            else:
                require(part.get("type") == "input_image", "unexpected_content")
                url = part.get("image_url")
                require(isinstance(url, str) and url.startswith("data:image/jpeg;base64,"),
                        "jpeg_required")
                try:
                    pixels = base64.b64decode(url.split(",", 1)[1], validate=True)
                except ValueError:
                    raise Hold("invalid_image") from None
                require(len(pixels) <= 16 * 1024 * 1024 and pixels.startswith(b"\xff\xd8") and pixels.endswith(b"\xff\xd9"),
                        "invalid_image")
                images.append(pixels)
        text = re.sub(r"^Wall time: [0-9]+(?:\.[0-9]+)? seconds\nOutput:\n", "", "\n".join(texts))
        return cls(text.strip(), tuple(images))

    @property
    def note(self):
        try:
            parsed = json.loads(self.text)
        except ValueError:
            raise Hold("invalid_image_note") from None
        require(isinstance(parsed, dict), "invalid_image_note")
        return parsed

    def denied(self, expected=UNAVAILABLE):
        require(not self.images, "unexpected_pixels")
        require(self.note == expected, "unproven_refusal")

    def awaiting_review(self):
        require(not self.images, "unapproved_pixels")
        note = self.note
        require(note.get("kind") == "screen_stills_status" and note.get("status") == "awaiting_approval"
                and set(note) == {"kind", "status", "request", "note"}
                and isinstance(note.get("request"), str)
                and note["note"] == ("Waiting for the user to approve this preview in Recall. Call "
                                     "get_screen_image with just the same request ID to continue. "
                                     "Do not start a new request."), "review_not_confirmed")
        try:
            uuid.UUID(note["request"])
        except ValueError:
            raise Hold("review_not_confirmed") from None

    def image_times(self, query, count, *, display=1, age_ms=0):
        require(len(self.images) == count, "wrong_image_count")
        note = self.note
        info = note.get("images")
        require(note.get("kind") == "screen_stills" and note.get("continuous") is False
                and note.get("requested") == query and isinstance(info, list) and len(info) == count
                and all(isinstance(row, dict) for row in info), "invalid_image_note")
        times = [when(row.get("capturedAt")) for row in info]
        require(all(a < b for a, b in zip(times, times[1:])), "image_order")
        first = when(query.get("since", query.get("at")))
        last = when(query.get("until", query.get("at")))
        if "at" in query:
            require(times == [first - timedelta(milliseconds=age_ms)], "wrong_instant")
        else:
            require(first < last and all(first <= t <= last for t in times), "image_out_of_range")
        require(all(row.get("mimeType") == "image/jpeg"
                    and type(row.get("display")) is int and row["display"] >= 0
                    and type(row.get("offsetMs")) is int and row["offsetMs"] == round((t - first).total_seconds() * 1000)
                    for row, t in zip(info, times)), "bad_metadata")
        require(len({x["display"] for x in info}) == 1, "mixed_displays")
        require(type(display) is int and all(x["display"] == display for x in info), "wrong_display")
        return [stamp(t) for t in times]

    def revoked(self):
        require(not self.images, "revoked_pixels")
        require(self.text.startswith("tool call error: tool call failed for `recall-visual/get_screen_image`")
                and self.text.rstrip().endswith("Transport closed"), "revocation_not_confirmed")


def matches(pattern, token, data):
    process = subprocess.run([pattern, "match", token], input=data, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, timeout=8)
    require(process.returncode in (0, 1), "invalid_image")
    return process.returncode == 0


def digest(image):
    return hashlib.sha256(image).digest()


def scenario(lab, counts):
    scene = lab.capture()
    require(len({scene.first, scene.middle, scene.last}) == 3, "reused_pattern")
    missing = yield scene.missing
    missing.denied()
    counts["missing_refused"] = 1
    pictures = yield scene.interval
    times = pictures.image_times(scene.interval, 3, display=lab.display)
    for index, token in enumerate([scene.first, scene.middle, scene.last]):
        require(matches(lab.pattern, token, pictures.images[index]), "wrong_pattern")
    require(len(set(map(digest, pictures.images))) == 3, "reused_image")
    counts["verified_interval_images"] = 3
    lab.interval_seen(times, digest(pictures.images[0]))
    at = dict(at=times[-1])
    expected = digest(pictures.images[-1])
    del pictures

    def verify_exact(reply):
        reply.image_times(at, 1, display=lab.display)
        require(digest(reply.images[0]) == expected, "wrong_replay")

    verify_exact((yield at))
    counts["same_frame"] = 1
    lab.hide(True)
    hidden = yield at
    hidden.denied()
    require(hidden.note == missing.note, "nonuniform_refusal")
    counts["hidden_refused"] = 1
    lab.hide(False)
    verify_exact((yield at))
    counts["restored"] = 1
    lab.revoke()
    revoked = yield at
    counts[lab.confirm_revoked(revoked)] = 1
