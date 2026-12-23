"""Local fixtures only. No simulator or live touches."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import simulator_touch as touch


class SimulatorTouchTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.container = Path(directory.name).resolve() / "assigned" / "runner"
        self.token = "12345678-1234-1234-1234-123456789ABC"
        self.request = self.container / "tmp" / ("fugue-" + self.token)
        self.request.parent.mkdir(parents=True)
        self.request.write_text("[25, 55, 440, 956, 1]")
        self.response = self.request.with_suffix(".done")

    def test_rejects_unusable_or_expired_touches(self):
        for values in ([0, 50, 440, 956, 1], [440, 50, 440, 956, 1], [12, 956, 440, 956, 1],
                       [10, 50, 440, 956, 9], [True, 50, 440, 956, 1],
                       [float("nan"), 50, 440, 956, 1], [10], {}):
            self.request.write_text(json.dumps(values))
            with self.subTest(values=values), self.assertRaises(ValueError):
                touch.read_input(self.request, "touch")
        self.request.write_text("[25, 55, 440, 956, 0.11]")
        link = self.request.with_suffix(".link")
        link.symlink_to(self.request)
        with self.assertRaises(ValueError):
            touch.read_input(link, "touch")
        os.utime(self.request, (0, 0))
        with self.assertRaises(ValueError):
            touch.read_input(self.request, "touch")

    def test_limits_keyboard_input_to_the_literal_search_query(self):
        for value in ("WebDAV\n", "\tWebDAV", "webdav", "--help", "", None, ["WebDAV"], [5, 5, 20, 20, 1]):
            self.request.write_text(json.dumps(value))
            with self.subTest(value=value), self.assertRaises(ValueError):
                touch.read_input(self.request, "keys")
        self.request.write_text(json.dumps("WebDAV"))
        self.assertEqual(touch.read_input(self.request, "keys"), ["type", "WebDAV"])
        with self.assertRaises(ValueError):
            touch.read_input(self.request, "touch")
        os.utime(self.request, (0, 0))
        with self.assertRaises(ValueError):
            touch.read_input(self.request, "keys")

    @patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="1")
    def test_pinyin_only_allows_an_explicit_editor_fixture(self):
        entry = "friendMemory.newEntryInput"
        summary = "friendMemory.summaryInput"
        for payload in (None, "WebDAV", [], [entry, None], [entry, "常交流田野"],
                        [summary, "观察手记\n"], [entry, "每周日清晨在", "更多"],
                        ["commandPalette.search", "观察手记"], [entry, "--help"], [entry, "A"],
                        ["commandPalette.search", "webdav"], ["commandPalette.search", "检视器\n"],
                        ["reading.noteText", "WebDAV"], [summary, "林舟"],
                        ["reading.noteText", "观察手记"], ["reading.noteText", " walking\n"],
                        ["reading.noteText", "walking"], ["reading.noteText", "A walking route"]):
            self.request.write_text(json.dumps(payload))
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                touch.read_input(self.request, "pinyin")
        self.request.write_text(json.dumps([entry, "每周日清晨在"]))
        for action in ("touch", "keys"):
            with self.assertRaises(ValueError):
                touch.read_input(self.request, action)
        with patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="0"), self.assertRaises(ValueError):
            touch.read_input(self.request, "pinyin")
        os.utime(self.request, (0, 0))
        with self.assertRaises(ValueError):
            touch.read_input(self.request, "pinyin")

    def note_screen(self, value):
        bar = {"type": "Button", "AXLabel": "选定", "enabled": True,
               "frame": {"x": 210, "y": 1073.5, "width": 342, "height": 64.5}}
        return [{"frame": {"width": 756, "height": 1158}, "children": [
            {"AXUniqueId": "reading.noteText", "AXValue": value},
            {"children": [bar, dict(bar)]}
        ]}]

    @patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="1")
    @patch("simulator_touch.check_session")
    @patch("simulator_touch.subprocess.check_output")
    @patch("simulator_touch.subprocess.run")
    def test_english_note_commits_words_and_spaces_on_the_pinyin_keyboard(self, run, output, check):
        for prefix, phrase, expected in (
            ("", "A", ["tap --id shift", "tap --label A", "tap --id A"]),
            ("A", " walking", ["type walking", "tap --id walking"]),
            ("A walking", " route", ["type route", "tap --id route"]),
        ):
            output.side_effect = [str(self.container), json.dumps(self.note_screen(prefix)),
                                  json.dumps(self.note_screen(prefix + " "))]
            self.request.write_text(json.dumps(["reading.noteText", phrase]))
            touch.deliver("axe", "assigned", "test.runner", "pinyin", self.token)
            if prefix:
                output.assert_called_with(["axe", "describe-ui", "--udid", "assigned"], timeout=6)
                self.assertEqual(run.call_args_list[-2].args[0], [
                    "axe", "touch", "-x", "381.0", "-y", "1105.75", "--down", "--up", "--delay", "0.11",
                    "--udid", "assigned",
                ])
            args = run.call_args.args[0]
            self.assertEqual([args[i + 1] for i, arg in enumerate(args) if arg == "--step"], expected)
            self.assertEqual(args[-2:], ["--udid", "assigned"])
            self.assertEqual(self.response.read_text(), "ok")
            self.response.unlink()
        self.assertEqual(run.call_count, 5)
        self.assertEqual(check.call_count, 3)

    @patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="1")
    @patch("simulator_touch.check_session")
    @patch("simulator_touch.subprocess.check_output")
    @patch("simulator_touch.subprocess.run")
    def test_next_word_is_not_sent_when_space_did_not_commit(self, run, output, check):
        self.request.write_text(json.dumps(["reading.noteText", " route"]))
        for unexpected in ("A walking", "A walking人", "A walking  "):
            run.reset_mock()
            output.side_effect = [str(self.container), json.dumps(self.note_screen("A walking")),
                                  json.dumps(self.note_screen(unexpected))]
            with self.subTest(value=unexpected), self.assertRaises(ValueError):
                touch.deliver("axe", "assigned", "test.runner", "pinyin", self.token)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][1], "touch")
            self.assertFalse(self.response.exists())

    def test_note_space_requires_one_unambiguous_visible_key_and_the_expected_editor(self):
        root = self.note_screen("A")[0]
        buttons = root["children"][1]["children"]
        bar = buttons[0]
        with self.assertRaises(ValueError):
            touch.note_space_tap(root, "A walking")
        for screen in (None, [], [root, root], {"children": [None]}, dict(root, frame=None)):
            with self.subTest(screen=screen), self.assertRaises(ValueError):
                touch.note_space_tap(screen, "A")
        invalid = [[], [bar, dict(bar, frame=dict(bar["frame"], x=230))], [dict(bar, enabled=False)],
                   [dict(bar, AXLabel="其他")], [dict(bar, type="TextField")], [dict(bar, frame=None)]]
        for change in ({"y": 12}, {"x": 760}, {"width": 45}, {"height": None}, {"y": float("nan")}):
            invalid.append([dict(bar, frame=dict(bar["frame"], **change))])
        for keys in invalid:
            buttons[:] = keys
            with self.subTest(keys=keys), self.assertRaises(ValueError):
                touch.note_space_tap(root, "A")
        buttons[:] = [bar]
        self.assertEqual(touch.note_space_tap(root, "A")[1:5], ["-x", "381.0", "-y", "1105.75"])

    @patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="1")
    @patch("simulator_touch.check_session")
    @patch("simulator_touch.subprocess.check_output")
    @patch("simulator_touch.subprocess.run")
    def test_commits_exact_candidates_on_the_assigned_simulator(self, run, container, check):
        container.return_value = str(self.container)
        for field, text, keys, words in (
            ("commandPalette.search", "检视器", "jianshi qi", "检视 器"),
            ("commandPalette.search", "林舟", "lin zhou", "林 舟"),
            ("commandPalette.search", "WebDAV", "WebDAV", "WebDAV"),
            ("friendMemory.newEntryInput", "每周日清晨在", "meizhouri qingchen zai", "每周日 清晨 在"),
            ("friendMemory.newEntryInput", "东山步道观鸟", "dongshan budao guanniao", "东山 步道 观鸟"),
            ("friendMemory.summaryInput", "常交流田野", "chang jiaoliu tianye", "常 交流 田野"),
            ("friendMemory.summaryInput", "观察手记", "guancha shouji", "观察 手记"),
        ):
            self.request.write_text(json.dumps([field, text]))
            touch.deliver("axe", "assigned", "test.runner", "pinyin", self.token)
            args = run.call_args.args[0]
            self.assertEqual(args[:4], ["axe", "batch", "--ax-cache", "perStep"])
            self.assertEqual(args[-2:], ["--udid", "assigned"])
            steps = [args[i + 1] for i, arg in enumerate(args) if arg == "--step"]
            self.assertEqual(steps[::2], ["type " + key for key in keys.split()])
            self.assertEqual(steps[1::2], ["tap --id " + word for word in words.split()])
            self.assertEqual(self.response.read_text(), "ok")
            self.response.unlink()
        self.assertEqual(run.call_count, 7)
        self.assertEqual(check.call_count, 7)

    @patch("simulator_touch.check_session")
    @patch("simulator_touch.subprocess.check_output")
    @patch("simulator_touch.subprocess.run")
    def test_only_the_assigned_runner_can_request_a_touch(self, run, container, check):
        container.return_value = str(self.container)
        with self.assertRaises(ValueError):
            touch.deliver("axe", "other-device", "test.runner", "touch", self.token)
        run.assert_not_called()
        self.assertFalse(self.response.exists())
        touch.deliver("axe", "assigned", "test.runner", "touch", self.token)
        check.assert_called()
        self.assertEqual(container.call_args.args[0][2:], ["get_app_container", "assigned", "test.runner", "data"])
        self.assertEqual(run.call_args.args[0][1:], [
            "touch", "-x", "25", "-y", "55", "--down", "--up", "--delay", "1", "--udid", "assigned"
        ])
        self.assertEqual(self.response.read_text(), "ok")
        self.request.write_text(json.dumps("WebDAV"))
        touch.deliver("axe", "assigned", "test.runner", "keys", self.token)
        self.assertEqual(run.call_args.args[0], ["axe", "type", "WebDAV", "--udid", "assigned"])

    @patch("simulator_touch.check_session")
    @patch("simulator_touch.subprocess.Popen")
    @patch("simulator_touch.deliver")
    def test_no_repeat_or_false_pass_on_delivery_failure(self, deliver, popen, check):
        process = popen.return_value.__enter__.return_value
        marker = f"    t =    12.34s Fugue simulator touch {self.token}\n"
        process.stdout = ["unrelated output\n", marker, marker]
        process.wait.return_value = 0
        deliver.side_effect = subprocess.TimeoutExpired("touch", 10)
        env = dict(FUGUE_SIMULATOR_AXE=sys.executable, CODEX_SIM_MANAGED_UDID="assigned",
                   REGRESSION_BUNDLE_ID="test.regression")
        args = ["test-without-building", "-destination", "platform=iOS Simulator,id=assigned",
                "-parallel-testing-enabled", "NO", "IOSBOX_BUNDLE_ID=test.regression"]
        with patch.dict(os.environ, env), patch("builtins.print"):
            with self.assertRaises(ValueError):
                touch.main(args + ["-destination", "another"])
            popen.assert_not_called()
            self.assertNotEqual(touch.main(args), 0)
            deliver.assert_called_once_with(
                Path(sys.executable), "assigned", "test.regression.uitests.xctrunner", "touch", self.token
            )
            deliver.reset_mock()
            process.stdout = [marker.replace("touch", "keys"), marker.replace("touch", "keys")]
            self.assertNotEqual(touch.main(args), 0)
            deliver.assert_called_once_with(
                Path(sys.executable), "assigned", "test.regression.uitests.xctrunner", "keys", self.token
            )
            deliver.reset_mock()
            process.stdout = [marker.replace("touch", "pinyin")] * 2
            with patch.dict(os.environ, FUGUE_SIMULATOR_PINYIN="1"):
                self.assertNotEqual(touch.main(args), 0)
            self.assertEqual(popen.call_args.kwargs["env"]["TEST_RUNNER_FUGUE_SIMULATOR_PINYIN"], "1")
            deliver.assert_called_once_with(
                Path(sys.executable), "assigned", "test.regression.uitests.xctrunner", "pinyin", self.token
            )
            process.stdout = []
            process.wait.return_value = 65
            self.assertEqual(touch.main(args), 65)
