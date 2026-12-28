import base64
from contextlib import contextmanager
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import uuid

SCRIPTS = Path(__file__).resolve().parent
RUNNER = runpy.run_path(str(SCRIPTS / "verify-screen-images.py"))
from visual_loop import children, client, core, desktop, fixture, guardian


SCENE = core.Scene("first", "middle", "last", "2026-01-01T00:00:00.000Z",
                   "2026-01-01T00:00:04.000Z")
TIMES = ["2026-01-01T00:00:0%d.000Z" % i for i in (1, 2, 3)]
DENIED = core.Reply(json.dumps(core.UNAVAILABLE), ())
JPEG = b"\xff\xd8\x01\xff\xd9"
IMAGES = (b"first", b"middle", b"last")
REVISION = "a" * 40
BUNDLE = Path("/private/tmp/example/app/Recall.app")
VIDEO = "Visual record: recording, steady 1/s trial, 12 frames kept, 2 segments saved"
TEST_PID = 58231
AT = {"at": TIMES[-1]}


def stills(times=TIMES, images=IMAGES, query=SCENE.interval):
    start = core.when(query.get("since", query.get("at")))
    metadata = [dict(capturedAt=t, offsetMs=round((core.when(t) - start).total_seconds() * 1000),
                     display=1, mimeType="image/jpeg") for t in times]
    return core.Reply(json.dumps(dict(kind="screen_stills", requested=query,
                                      continuous=False, images=metadata)), images)


def review():
    return core.Reply(json.dumps(dict(kind="screen_stills_status", status="awaiting_approval",
        request=str(uuid.uuid4()).upper(), note="Waiting for the user to approve this preview in Recall. "
        "Call get_screen_image with just the same request ID to continue. Do not start a new request.")), ())


def status():
    return dict(pid=TEST_PID, verificationRevision=REVISION, appPath=str(BUNDLE),
                writtenAt=SCENE.since, state="recording", screenRecording="granted", accessibilityTrusted=True,
                launchID=str(uuid.uuid4()).upper(), sources=[desktop.NO_MIC, desktop.SILENT, VIDEO])


def control():
    return dict(callMode=False, visualRecordEnabled=True, visualTrial={"steadySampling": True})


@contextmanager
def lab():
    with tempfile.TemporaryDirectory() as path:
        folder = Path(path)
        (folder / "data").mkdir()
        yield desktop.Desktop(folder, BUNDLE, REVISION, folder / "Pattern", {"cleanup": {}, "counts": {}})


class ProtocolTests(unittest.TestCase):
    def test_correlates_codex_output_and_rejects_duplicate_calls(self):
        item = dict(type="function_call_output", call_id="id", output=[
            dict(type="input_text", text="Wall time: 0.001 seconds\nOutput:\n" + DENIED.text)])
        payload = {"input": [dict(item, call_id="previous"), item]}
        self.assertEqual(core.Reply.parse(payload, "id"), DENIED)
        with self.assertRaisesRegex(core.Hold, "wrong_call"):
            core.Reply.parse(payload, "missing")
        with self.assertRaisesRegex(core.Hold, "wrong_call"):
            core.Reply.parse({"input": [item, item]}, "id")

    def test_rejects_remote_urls_text_and_malformed_images(self):
        for url in ("https://example.org/test.jpg", "data:image/png;base64,gg==",
                    "data:image/jpeg;base64,##", "data:image/jpeg;base64,YWJj"):
            with self.subTest(url=url), self.assertRaises(core.Hold):
                self.parse_url(url)
        with self.assertRaisesRegex(core.Hold, "unexpected_content"):
            core.Reply.parse({"input": [{"type": "function_call_output", "call_id": "x",
                                         "output": "data:image/jpeg;base64,example"}]}, "x")

    @staticmethod
    def parse_url(url):
        return core.Reply.parse({"input": [dict(type="function_call_output", call_id="x",
                                output=[dict(type="input_image", image_url=url)])]}, "x")

    def test_accepts_an_inline_client_image_then_checks_the_pixels_separately(self):
        reply = self.parse_url("data:image/jpeg;base64," + base64.b64encode(JPEG).decode())
        self.assertEqual(reply.images, (JPEG,))
        with self.assertRaisesRegex(core.Hold, "unexpected_pixels"):
            reply.denied()

    def test_only_the_exact_uniform_denial_counts(self):
        DENIED.denied()
        core.Reply(json.dumps(core.NOT_READY), ()).denied(core.NOT_READY)
        for changes in ({"status": "awaiting_approval"}, {"images": []}, {"request": "other"},
                        {"requested": AT}, {"note": "something else"}, {"url": "https://example.org/"}):
            with self.subTest(changes=changes), self.assertRaisesRegex(core.Hold, "unproven_refusal"):
                core.Reply(json.dumps({**core.UNAVAILABLE, **changes}), ()).denied()
        with self.assertRaises(core.Hold):
            core.Reply("Connection lost", ()).denied()

    def test_approval_is_distinct_from_missing_and_denied(self):
        review().awaiting_review()
        with self.assertRaisesRegex(core.Hold, "review_not_confirmed"):
            DENIED.awaiting_review()
        with self.assertRaisesRegex(core.Hold, "unapproved_pixels"):
            core.Reply(review().text, (JPEG,)).awaiting_review()
        with self.assertRaises(core.Hold):
            core.Reply(json.dumps({**review().note, "request": "?"}), ()).awaiting_review()

    def test_revocation_does_not_accept_a_timeout_or_lost_image(self):
        text = "tool call error: tool call failed for `recall-visual/get_screen_image`: Transport closed"
        core.Reply(text, ()).revoked()
        for wrong in ("Transport closed", text.replace("closed", "timeout"), "Tool missing", DENIED.text):
            with self.assertRaisesRegex(core.Hold, "revocation_not_confirmed"):
                core.Reply(wrong, ()).revoked()
        with self.assertRaisesRegex(core.Hold, "revoked_pixels"):
            core.Reply(text, (JPEG,)).revoked()

    def test_only_one_tool_on_the_expected_server(self):
        entry = dict(type="namespace", name="mcp__recall_visual", tools=[dict(name=client.TOOL)])
        self.assertEqual(client.tool({"tools": [entry]}), (client.TOOL, entry["name"]))
        for items in ([], [entry, entry], [dict(entry, name="mcp__elsewhere")]):
            with self.assertRaises(core.Hold):
                client.tool({"tools": items})

    def test_rejects_mixed_displays_bad_mime_and_invalid_offsets(self):
        for bad in (dict(display=2), dict(display=True), dict(offsetMs=False), dict(offsetMs=2),
                    dict(mimeType="image/png"), dict(capturedAt=SCENE.since)):
            note = stills().note
            note["images"][1].update(bad)
            with self.subTest(bad=bad), self.assertRaises(core.Hold):
                core.Reply(json.dumps(note), IMAGES).image_times(SCENE.interval, 3)

    def test_a_consistently_wrong_display_cannot_pass(self):
        with self.assertRaisesRegex(core.Hold, "wrong_display"):
            stills().image_times(SCENE.interval, 3, display=2)
        with self.assertRaisesRegex(core.Hold, "wrong_display"):
            stills([TIMES[-1]], (IMAGES[-1],), AT).image_times(AT, 1, display=5)

    def test_checks_interval_order_query_and_reuse_instant(self):
        self.assertEqual(stills().image_times(SCENE.interval, 3), TIMES)
        for times in ([TIMES[0], TIMES[0], TIMES[2]], list(reversed(TIMES)),
                      TIMES[:2] + ["2026-01-01T00:00:04.001Z"]):
            with self.assertRaises(core.Hold):
                stills(times).image_times(SCENE.interval, 3)
        with self.assertRaises(core.Hold):
            stills().image_times(AT, 3)
        with self.assertRaisesRegex(core.Hold, "wrong_instant"):
            stills([TIMES[0]], (IMAGES[0],), AT).image_times(AT, 1)

    def test_boundary_failure_cannot_masquerade_as_persistent_outage(self):
        rig = object.__new__(fixture.Generated)
        rig.interval_seen(TIMES, core.digest(IMAGES[0]))
        steps = rig.control({})
        query = next(steps)
        self.assertEqual(query, {"at": "2026-01-01T00:00:05.999Z"})
        self.assertEqual(steps.send(stills([TIMES[0]], (IMAGES[0],), query)),
                         {"at": "2026-01-01T00:00:06.001Z"})
        self.assertEqual(steps.send(DENIED), query)
        with self.assertRaises(core.Hold):
            steps.send(DENIED)

    def test_duplicate_middle_or_end_images_fail_the_interval(self):
        fake = Mock(display=1)
        fake.capture.return_value = SCENE
        for images in ((b"first", b"last", b"last"), tuple(reversed(IMAGES))):
            steps = core.scenario(fake, {})
            self.assertEqual(next(steps), SCENE.missing)
            self.assertEqual(steps.send(DENIED), SCENE.interval)
            with patch.object(core, "matches", lambda _, t, b: t.encode() == b):
                with self.assertRaisesRegex(core.Hold, "wrong_pattern"):
                    steps.send(stills(images=images))

    def test_instant_lookup_needs_the_same_bytes(self):
        fake = Mock(display=1)
        fake.capture.return_value = SCENE
        steps = core.scenario(fake, {})
        next(steps)
        steps.send(DENIED)
        with patch.object(core, "matches", return_value=True):
            self.assertEqual(steps.send(stills()), AT)
        with self.assertRaisesRegex(core.Hold, "wrong_replay"):
            steps.send(stills([TIMES[-1]], (b"other",), AT))

    def test_missing_swift_pass_and_skips_fail(self):
        check = RUNNER["check_swift"]
        good = b"Test exerciseGeneratedImageLoop() passed after 1.1 seconds."
        check(good)
        for bad in (b"", b"Test somethingElse() passed after 1 second.", good + b"\n" + good,
                    b"Test exerciseGeneratedImageLoop() skipped", good + b"\nTest exerciseGeneratedImageLoop() failed"):
            with self.assertRaisesRegex(core.Hold, "missing_test_result"):
                check(bad)


class IsolationTests(unittest.TestCase):
    def test_no_secrets_or_operator_paths_in_the_child_environment(self):
        root = Path("/private/tmp/recall-loop-02468ace13579bdf")
        with patch.dict(os.environ, {"HOME": "/operator", "CODEX_HOME": "/operator",
                                     "OPENAI_API_KEY": "sentinel", "RECALL_DATA_DIR": "/operator",
                                     "HTTP_PROXY": "sentinel"}):
            for env in (RUNNER["compiler_environment"](root), RUNNER["build_environment"](root),
                        client.environment(root)):
                self.assertNotIn("sentinel", str(env))
                self.assertNotIn("/operator", str(env))
                self.assertEqual(env["HOME"], str(root / "home"))
                self.assertNotIn("OPENAI_API_KEY", env)
            self.assertNotIn("CODEX_HOME", RUNNER["build_environment"](root))

    def test_no_general_network_rule_for_the_endpoint(self):
        root = Path("/private/tmp/recall-loop-02468ace13579bdf")
        sandbox = client.profile(root, 30524)
        self.assertIn("(deny network*)", sandbox)
        self.assertIn('localhost:30524', sandbox)
        self.assertNotIn("localhost:*", sandbox)
        self.assertIn("(deny device-microphone)", sandbox)
        self.assertIn("(deny device-camera)", sandbox)
        self.assertNotIn("localhost", client.profile(root))

    def test_invalid_sandbox_paths_fail_closed(self):
        with self.assertRaisesRegex(core.Hold, "unsafe_sandbox_path"):
            client.profile(Path('/private/tmp/bad"name'))

    def test_no_native_grant_for_a_weakened_signature(self):
        for key in ("com.apple.security.get-task-allow", "com.apple.security.cs.allow-dyld-environment-variables",
                    "com.apple.security.cs.disable-library-validation"):
            info = Mock(returncode=0, stderr=b"flags=0x10000(runtime)\nTeamIdentifier=ABCDEFGHIJ\n")
            grants = Mock(returncode=0, stdout=client.plistlib.dumps({key: True}))
            with patch.object(client.subprocess, "run", side_effect=[info, grants]):
                with self.assertRaisesRegex(core.Hold, "ineligible_signature"):
                    client.signing_details(BUNDLE)

    def test_no_authorization_from_the_wrong_team(self):
        with patch.object(client, "signing_details", return_value="OTHERTEAM1"), \
             patch.object(client.subprocess, "run", return_value=Mock(returncode=0)):
            with self.assertRaisesRegex(core.Hold, "native_codex_team"):
                client.signed_client(Path("/private/tmp/codex"))

    def test_stopped_relay_alone_is_insufficient(self):
        with tempfile.TemporaryDirectory() as path, patch.object(children, "exited", return_value=True):
            trial = object.__new__(fixture.Generated)
            trial.root = Path(path)
            (trial.root / "relay.pid").write_text("23456")
            with self.assertRaisesRegex(core.Hold, "relay_incomplete"):
                trial.drained({})
            (trial.root / "relay.done").write_text("23456")
            cleanup = {}
            trial.drained(cleanup)
            self.assertEqual(cleanup, {"relay": "completed"})

    def test_forced_cleanup_is_a_failure(self):
        for code, forced, proof in [(0, True, "forced"), (-signal.SIGTERM, False, "failed")]:
            cleanup = {}
            with patch.object(children.subprocess, "Popen", return_value=Mock(returncode=code)), \
                 patch.object(children, "drain", return_value=forced):
                with self.assertRaisesRegex(core.Hold, "child_exit_failure"):
                    with children.group(cleanup, "client", ["fake"]):
                        pass
            self.assertEqual(cleanup["client"], proof)

    def test_working_directory_deleted_even_on_failure(self):
        report = {"cleanup": {"test_keys": "unconfirmed"}}
        with self.assertRaisesRegex(core.Hold, "intentional_failure"):
            with RUNNER["workspace"](report) as root:
                self.assertEqual(root.stat().st_mode & 0o777, 0o700)
                (root / "throwaway").touch()
                raise core.Hold("intentional_failure")
        self.assertFalse(root.exists())
        self.assertEqual(report["cleanup"], {"workspace": "removed", "test_keys": "unconfirmed"})

    def test_real_install_and_symlinks_never_reach_preflight(self):
        with self.assertRaisesRegex(core.Hold, "test_bundle_required"):
            desktop.check_bundle(Path("/Applications/Recall.app"), REVISION)
        with tempfile.TemporaryDirectory() as path:
            base = Path(path).resolve()
            (base / "app").mkdir()
            link = base / "app/Recall.app"
            link.symlink_to(base)
            with self.assertRaisesRegex(core.Hold, "test_bundle_required"):
                desktop.check_bundle(link, REVISION)
            with self.assertRaises(OSError):
                desktop.read_json(link)

    def test_wrong_revision_and_missing_verification_marker_stop(self):
        with tempfile.TemporaryDirectory() as path:
            bundle = Path(path).resolve() / "app/Recall.app"
            bundle.mkdir(parents=True)
            with self.assertRaisesRegex(core.Hold, "expected_revision_required"):
                desktop.check_bundle(bundle, "aaaaa")
            with self.assertRaisesRegex(core.Hold, "verification_build_required"):
                desktop.check_bundle(bundle, REVISION)

    def test_remote_or_noninteractive_launch_is_refused(self):
        with patch.object(desktop.os, "getuid", return_value=506), \
             patch.object(desktop.os, "geteuid", return_value=506), \
             patch.object(desktop.os, "getgroups", return_value=[20]), \
             patch.object(desktop.pwd, "getpwuid", return_value=Mock(pw_name="tester")), \
             patch.object(desktop.sys, "stdin", Mock(isatty=lambda: False)), \
             patch.object(desktop.subprocess, "run") as launch:
            with self.assertRaisesRegex(core.Hold, "local_console_required"):
                desktop.verify_console("tester")
            launch.assert_not_called()

    def test_synthetic_storage_budget_stops_early(self):
        with tempfile.TemporaryDirectory() as path, \
             patch.object(desktop.shutil, "disk_usage", return_value=Mock(free=100)):
            with self.assertRaisesRegex(core.Hold, "disk_space"):
                desktop.check_capacity(Path(path))


class DesktopTests(unittest.TestCase):
    def validate(self, state=None, current=None):
        start = core.when(SCENE.since).timestamp()
        desktop.validate_status(state or status(), current or control(), BUNDLE, TEST_PID, REVISION,
                                start, start + 1)

    def test_rejects_wrong_build_process_path_and_expired_status(self):
        self.validate()
        for update in (dict(pid=TEST_PID + 1), dict(appPath="/other"), dict(verificationRevision=None),
                       dict(revision=REVISION), dict(writtenAt="2025-12-31T23:55:00.000Z"),
                       dict(writtenAt="2026-01-01T00:03:00.000Z")):
            with self.subTest(update=update), self.assertRaises(core.Hold):
                self.validate(dict(status(), **update))

    def test_screen_recording_requires_both_permissions_and_no_audio(self):
        for update in (dict(screenRecording="denied"), dict(accessibilityTrusted=False),
                       dict(sources=[VIDEO, desktop.SILENT]), dict(sources=[VIDEO, desktop.NO_MIC]),
                       dict(sources=[VIDEO, desktop.NO_MIC, "Audio: system recording, 1 clip saved"])):
            with self.subTest(update=update), self.assertRaises(core.Hold):
                self.validate(dict(status(), **update))
        for change in (dict(callMode=True), dict(visualRecordEnabled=False), dict(visualTrial={})):
            with self.assertRaises(core.Hold):
                self.validate(current=dict(control(), **change))

    def test_can_wait_for_permissions_while_paused(self):
        self.validate(dict(status(), state="paused", accessibilityTrusted=False, screenRecording="denied",
                           sources=[desktop.NO_MIC]))
        with lab() as rig:
            rig.app = Mock()
            rig.app.poll.return_value = None
            rig.status = Mock(return_value=dict(status(), state="paused", accessibilityTrusted=False))
            desktop.write_json(rig.data / "control.json", dict(control(), paused=True))
            self.assertFalse(rig.setup_ready())
            rig.status.return_value["accessibilityTrusted"] = True
            self.assertFalse(rig.setup_ready())
            (rig.data / "onboarding.json").touch()
            self.assertTrue(rig.setup_ready())
            rig.app.poll.return_value = 0
            with self.assertRaisesRegex(core.Hold, "relaunch_after_permissions"):
                rig.setup_ready()

    def test_waits_for_kept_video_after_screen_text_starts(self):
        with lab() as rig:
            rig.status = Mock(side_effect=[
                dict(status(), sources=[desktop.NO_MIC, desktop.SILENT]),
                dict(status(), sources=[VIDEO.replace("12 frames", "0 frames")]), status()])
            self.assertFalse(rig.recording_ready())
            self.assertFalse(rig.recording_ready())
            self.assertTrue(rig.recording_ready())

    def test_timestamps_must_match_displayed_phase(self):
        with lab() as rig:
            rig.middle_at = core.when(TIMES[1])
            rig.last_at = core.when(TIMES[2])
            rig.interval_seen(TIMES, None)
            with self.assertRaisesRegex(core.Hold, "wrong_frame_time"):
                rig.interval_seen([TIMES[0], TIMES[0], TIMES[2]], None)

    def test_loss_of_focus_pauses_before_teardown(self):
        with lab() as rig:
            actions = []
            rig.fixture = Mock()
            rig.app = Mock()
            rig.fixture.poll.return_value = None
            rig.authorized = Mock(return_value=True)
            rig.show = Mock()
            rig.command = lambda action: actions.append(action)
            rig.recording_ready = Mock(side_effect=core.Hold("fixture_cancelled"))
            rig.pause = lambda: actions.append("pause")
            with self.assertRaisesRegex(core.Hold, "fixture_cancelled"):
                rig.capture()
            self.assertEqual(actions, ["resume", "pause"])

    def test_control_alone_cannot_confirm_screen_capture_has_paused(self):
        complete = dict(status(), state="paused", sources=[
            "Screen text: paused", "Visual record: paused", desktop.NO_MIC, desktop.SILENT])
        paused = dict(control(), paused=True)
        requested = core.when(SCENE.since).timestamp()
        self.assertTrue(desktop.sources_paused(complete, paused, requested))
        for sources in ([], ["Screen text: paused"], ["Visual record: paused"],
                        [*complete["sources"], VIDEO], [*complete["sources"], "Screen text: recording"]):
            self.assertFalse(desktop.sources_paused(dict(complete, sources=sources), paused, requested))
        self.assertFalse(desktop.sources_paused(complete, dict(paused, paused=False), requested))
        self.assertFalse(desktop.sources_paused(complete, paused, requested + 2))

    def test_supervisor_channel_closing_aborts_the_test_copy(self):
        read, write = os.pipe()
        with os.fdopen(read, "rb") as channel:
            os.close(write)
            self.assertFalse(guardian.listen(Mock(poll=lambda: None), channel.fileno(), timeout=1))

    def test_deadline_holds_even_when_the_supervisor_is_still_connected(self):
        read, write = os.pipe()
        with os.fdopen(read, "rb") as channel, os.fdopen(write, "wb", buffering=0) as owner:
            owner.write(b"R")
            self.assertFalse(guardian.listen(Mock(poll=lambda: None), channel.fileno(),
                                             timeout=3, recording_limit=0.01))

    def test_emergency_pause_failure_still_attempts_a_targeted_quit(self):
        app = Mock(pid=TEST_PID)
        app.poll.return_value = None
        command = Mock(side_effect=[OSError(), None])
        guardian.emergency_stop(app, command)
        self.assertEqual([call.args[0] for call in command.call_args_list],
                         [["pause"], ["quit", "--app-pid", str(TEST_PID)]])
        app.terminate.assert_not_called()

    def test_dedicated_admin_permission_never_allows_root_or_ssh(self):
        with patch.object(desktop.os, "getuid", return_value=509), \
             patch.object(desktop.os, "geteuid", return_value=509) as euid, \
             patch.object(desktop.os, "getgroups", return_value=[20, 80]), \
             patch.object(desktop.pwd, "getpwuid", return_value=Mock(pw_name="tester")), \
             patch.object(desktop.sys, "stdin", Mock(isatty=lambda: True)), \
             patch.object(desktop.sys, "stderr", Mock(isatty=lambda: True)), \
             patch.object(desktop.os, "stat", return_value=Mock(st_uid=509)), \
             patch.object(desktop.shutil, "disk_usage", return_value=Mock(free=11 * 1024**3)), \
             patch.object(desktop.subprocess, "run", return_value=Mock(returncode=1, stderr=b"")), \
             patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(core.Hold, "dedicated_standard_account_required"):
                desktop.verify_console("tester")
            desktop.verify_console("tester", admin_test=True)
            with self.assertRaisesRegex(core.Hold, "dedicated_account_required"):
                desktop.verify_console("someoneelse", admin_test=True)
            os.environ["SSH_CONNECTION"] = "test"
            with self.assertRaisesRegex(core.Hold, "local_console_required"):
                desktop.verify_console("tester", admin_test=True)
            euid.return_value = 0
            with self.assertRaisesRegex(core.Hold, "dedicated_account_required"):
                desktop.verify_console("tester", admin_test=True)

    def test_active_cancellation_signal_keeps_the_fixture_until_pause(self):
        with lab() as rig, patch.object(desktop.os, "stat", return_value=Mock(st_uid=os.getuid())), \
             patch.object(desktop.select, "select", return_value=([object()], [], [])):
            rig.fixture = Mock()
            rig.fixture.poll.return_value = None
            rig.app = Mock()
            rig.app.poll.return_value = None
            with self.assertRaisesRegex(core.Hold, "fixture_cancelled"):
                rig.status()
            rig.fixture.terminate.assert_not_called()

    def test_new_session_demands_review_of_a_proven_frame(self):
        with lab() as rig:
            rig.connected = rig.paused = Mock(return_value=True)
            rig.replay = AT
            desktop.write_json(rig.registration, {"kind": "codex"})
            for bad in (DENIED, stills([TIMES[-1]], (JPEG,), AT)):
                test = rig.control()
                self.assertEqual(next(test), AT)
                with self.assertRaises(core.Hold):
                    test.send(bad)
            test = rig.control()
            self.assertEqual(next(test), AT)
            with self.assertRaises(StopIteration):
                test.send(review())

    def test_extant_registration_cannot_pass_as_revoked(self):
        with lab() as rig:
            rig.paused = Mock(return_value=True)
            rig.registration.touch()
            with self.assertRaisesRegex(core.Hold, "inconclusive_revocation"):
                rig.confirm_revoked(Mock())

    def test_lost_process_and_stale_lease_do_not_count_as_drained(self):
        with lab() as rig, patch.object(children, "exited", return_value=False) as exited:
            rig.session_pid = TEST_PID
            self.assertFalse(rig.drained())
            exited.return_value = True
            sessions = rig.data / "sessions"
            sessions.mkdir()
            (sessions / "test.session").touch()
            self.assertFalse(rig.drained())

    @patch.object(children, "exited", return_value=True)
    def test_quit_is_attempted_even_if_pause_fails(self, exited):
        with lab() as rig:
            rig.app = Mock(pid=TEST_PID, returncode=0)
            rig.app.poll.side_effect = [None, 0]
            rig.app.wait.return_value = 0
            rig.command = Mock(side_effect=[core.Hold("failed_pause"), None])
            with self.assertRaisesRegex(core.Hold, "failed_pause"):
                rig.stop_app()
            self.assertEqual([item.args for item in rig.command.call_args_list],
                             [("pause",), ("quit", "--app-pid", str(TEST_PID))])

    @patch.object(children, "exited", return_value=True)
    def test_crashed_app_at_shutdown_cannot_pass(self, exited):
        with lab() as rig:
            rig.finished = True
            rig.app = Mock()
            rig.app.poll.return_value = -1
            with self.assertRaisesRegex(core.Hold, "test_app_exited"):
                rig.stop_app()
            self.assertEqual(rig.cleanup["app"], "unexpected_exit")

    @patch.object(children, "exited", return_value=True)
    def test_key_cleanup_failure_is_not_coalesced_with_workspace_removal(self, exited):
        with lab() as rig:
            rig.app = Mock()
            rig.app.poll.return_value = 0
            rig.cleanup_tool = rig.root / "cleanup"
            rig.cleanup["test_keys"] = "unconfirmed"
            with patch.object(desktop.subprocess, "run", return_value=Mock(returncode=1)):
                with self.assertRaisesRegex(core.Hold, "cleanup_incomplete"):
                    rig.stop()
            self.assertEqual(rig.cleanup["test_keys"], "unconfirmed")


if __name__ == "__main__":
    unittest.main()
