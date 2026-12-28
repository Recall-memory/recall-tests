from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone


def serve(folder, mode):
    os.umask(0o077)
    exchange = folder / "exchange"
    linked = mode == "generated"
    if mode not in ("generated", "transport") or linked != exchange.is_dir():
        raise SystemExit(2)
    control = linked and (exchange / "control.json").exists()
    tag_base = 8 if control else 0
    name = "control" if control else "relay"
    with (folder / (name + ".pid")).open("x") as pid:
        pid.write(str(os.getpid()))

    def completed():
        with (folder / (name + ".done")).open("x") as receipt:
            receipt.write(str(os.getpid()))

    if not linked:
        frames = json.loads((folder / "times").read_bytes())
    number = 0
    for line in sys.stdin.buffer:
        message = json.loads(line)
        if "id" not in message:
            continue
        method = message["method"]
        if linked and method in ("initialize", "tools/list", "tools/call"):
            tag = tag_base + {"initialize": -2, "tools/list": -1, "tools/call": number}[method]
            if method == "tools/call":
                number += 1
            staged = exchange / "sending"
            with staged.open("xb") as stream:
                stream.write(line)
            staged.rename(exchange / f"request-{tag}.json")
            reply = exchange / f"response-{tag}.json"
            deadline = time.monotonic() + 20
            while not reply.exists():
                if (exchange / "abort").exists() or time.monotonic() >= deadline:
                    return
                time.sleep(0.02)
            response = json.loads(reply.read_bytes())
            reply.unlink()
            (exchange / f"request-{tag}.json").unlink()
            if response.get("id") != message["id"]:
                return
            print(json.dumps(response), flush=True)
            if tag == (10 if control else 5):
                completed()
                return
            continue
        if method == "initialize":
            result = dict(protocolVersion=message["params"]["protocolVersion"], capabilities={"tools": {}},
                          serverInfo={"name": "generated-test-only", "version": "1"})
        elif method == "tools/list":
            result = {"tools": [dict(name="get_screen_image", description="Generated test stills",
                                     inputSchema=dict(type="object", properties={
                                         k: {"type": "string"} for k in ("at", "since", "until")}))]}
        elif method == "tools/call" and message["params"]["name"] == "get_screen_image":
            if (folder / "revoked").exists():
                if number == 5:
                    completed()
                return
            number += 1
            query = message["params"]["arguments"]
            selected = []
            if not (folder / "hidden").exists():
                if query == frames["interval"]:
                    selected = [0, 1, 2]
                elif query == {"at": frames["times"][-1]}:
                    selected = [2]
            images = []
            if selected:
                note = dict(kind="screen_stills", requested=query, continuous=False, images=[])
                for index in selected:
                    filename = ["first.jpg", "middle.jpg", "last.jpg"][index]
                    image = base64.b64encode((folder / filename).read_bytes()).decode()
                    note["images"].append(dict(capturedAt=frames["times"][index],
                                               offsetMs=0 if "at" in query else 1000 * (index + 1),
                                               display=1, mimeType="image/jpeg"))
                    images.append(dict(type="image", mimeType="image/jpeg", data=image))
            else:
                note = frames["refusal"]
            result = dict(content=[dict(type="text", text=json.dumps(note))] + images)
        else:
            raise SystemExit(2)
        print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)


class Generated:
    display = 1

    def __init__(self, root, pattern, linked=False):
        from .core import Scene, UNAVAILABLE, stamp
        from .client import invoke
        self.pattern = pattern
        self.root = root
        self.linked = linked
        self.folder = root / "exchange" if linked else root
        if linked:
            self.folder.mkdir(mode=0o700)
        first, middle, last = (secrets.token_hex(8) for _ in range(3))
        start = datetime.now(timezone.utc) - timedelta(minutes=2)
        self.scene = Scene(first, middle, last, stamp(start), stamp(start + timedelta(seconds=4)))
        for label, token in [("first", first), ("middle", middle), ("last", last)]:
            data = subprocess.check_output([pattern, "jpeg", token], timeout=10)
            path = self.folder / (label + ".jpg")
            path.write_bytes(data)
            path.chmod(0o600)
        if not linked:
            (root / "times").write_text(json.dumps({
                "times": [stamp(start + timedelta(seconds=i)) for i in (1, 2, 3)],
                "interval": self.scene.interval, "refusal": UNAVAILABLE,
            }))
        helper = root / "bin/fixture.py"
        shutil.copyfile(__file__, helper)
        invoke(root, [root / "bin/codex", "mcp", "add", "recall-visual", "--",
                      "/usr/bin/python3", "-IB", helper, "generated" if linked else "transport"])

    def capture(self):
        if self.linked:
            from .core import Scene
            bounds = json.loads((self.folder / "ready.json").read_bytes())
            return Scene(self.scene.first, self.scene.middle, self.scene.last,
                         bounds["since"], bounds["until"])
        return self.scene

    def interval_seen(self, times, first_hash):
        from .core import when
        self.first_at = when(times[0])
        self.first_hash = first_hash

    def hide(self, enabled):
        if self.linked:
            return
        mark = self.root / "hidden"
        if enabled:
            mark.touch(exist_ok=False)
        else:
            mark.unlink()

    def revoke(self):
        if not self.linked:
            (self.root / "revoked").touch(exist_ok=False)

    def confirm_revoked(self, reply):
        if self.linked:
            from .core import NOT_READY
            reply.denied(NOT_READY)
            return "permission_withdrawal_refused"
        reply.revoked()
        return "simulated_close_seen"

    def control(self, counts):
        from .core import digest, require, stamp
        near = dict(at=stamp(self.first_at + timedelta(milliseconds=4999)))
        fresh = yield near
        fresh.image_times(near, 1, age_ms=4999)
        require(digest(fresh.images[0]) == self.first_hash, "wrong_boundary_frame")
        counts["fresh_control"] = 1
        stale = yield dict(at=stamp(self.first_at + timedelta(milliseconds=5001)))
        stale.denied()
        counts["stale_refused"] = 1
        recovery = yield near
        recovery.image_times(near, 1, age_ms=4999)
        require(digest(recovery.images[0]) == self.first_hash, "failed_after_stale")
        counts["after_stale"] = 1

    def drained(self, cleanup, control=False):
        from .children import exited
        from .core import require
        kind = "control" if control else "relay"
        cleanup[kind] = "unconfirmed"
        pid = int((self.root / (kind + ".pid")).read_text())
        require(exited(pid), "relay_still_running")
        receipt = self.root / (kind + ".done")
        require(receipt.is_file() and receipt.read_text() == str(pid), "relay_incomplete")
        cleanup[kind] = "completed"


if __name__ == "__main__":
    serve(Path(__file__).resolve().parents[1], sys.argv[1])
