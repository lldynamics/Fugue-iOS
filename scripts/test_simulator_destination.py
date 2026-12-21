"""Synthetic inventories only. These checks never query, launch or change simulators."""
from contextlib import redirect_stderr
from io import StringIO
import unittest
from unittest.mock import patch

from simulator_destination import assignment, destination, wait_for_duo


@patch("simulator_destination.springboard_start", return_value="2026-10-01 08:00:00")
class DuoReadinessTests(unittest.TestCase):
    service = "state = running\n\tpid = 321\n"
    milestone = "Milestone reached: FBSServiceMilestoneDataMigrationCompleted"
    success = "Device already booted, nothing to do.\nData migration details:\n\tplugin : duration: 1, status: success"

    @patch("simulator_destination.time.sleep")
    @patch("simulator_destination.subprocess.check_output")
    def test_waits_for_current_springboard_despite_early_boot_status(self, command, sleep, start):
        command.side_effect = ["state = waiting", "pid = 123", "", self.service, self.milestone, self.success]
        with redirect_stderr(StringIO()):
            wait_for_duo("assigned")
        self.assertEqual(sleep.call_count, 2)
        calls = [call.args[0] for call in command.call_args_list]
        self.assertTrue(all(call[3] == "assigned" for call in calls))
        self.assertIn("123", calls[2])
        self.assertIn("321", calls[4])
        self.assertIn(start.return_value, calls[4])
        start.assert_called_with("321")
        self.assertEqual(calls[-1][2:], ["bootstatus", "assigned", "-d"])

    @patch("simulator_destination.subprocess.check_output")
    def test_incomplete_or_failed_migration_blocks_tests(self, command, start):
        for details in ["Device already booted, nothing to do.", self.success + "\nother : status: failed"]:
            command.side_effect = [self.service, self.milestone, details]
            with self.subTest(details=details), self.assertRaisesRegex(ValueError, "migration"):
                wait_for_duo("assigned")

    @patch("simulator_destination.time.sleep")
    @patch("simulator_destination.time.monotonic", side_effect=[0, 1, 2, 61])
    @patch("simulator_destination.subprocess.check_output", side_effect=[service, ""])
    def test_missing_milestone_times_out_without_rebooting(self, command, clock, sleep, start):
        with self.assertRaisesRegex(ValueError, "Timed out"):
            wait_for_duo("assigned")
        self.assertEqual(command.call_count, 2)


class SimulatorDestinationTests(unittest.TestCase):
    def setUp(self):
        self.items = [
            dict(deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType." + model,
                 name="Renamed", udid=uid, state="Booted", isAvailable=True)
            for model, uid in (("iPhone-18-Pro", "a"), ("iPhone-18-Pro", "b"), ("iPad-Pro-13-inch-M5", "c"))
        ]
        self.inventory = {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": self.items}}

    def test_lock_selects_exact_device_even_after_rename(self):
        with redirect_stderr(StringIO()):
            self.assertEqual(destination("iPhone", "", self.inventory, "a"), "platform=iOS Simulator,id=a")
            self.assertEqual(destination("iPad", "", self.inventory, "c"), "platform=iOS Simulator,id=c")

    def test_conflicting_destination_and_stale_pool_fail_without_fallback(self):
        for request, assignment in [("platform=iOS Simulator,id=b", "a"), ("", "unknown"), ("", "c"), ("", "")]:
            with self.subTest(assignment=assignment), self.assertRaises(ValueError):
                destination("iPhone", request, self.inventory, assignment)

    def test_unready_or_ambiguous_device_is_not_selected(self):
        with redirect_stderr(StringIO()), self.assertRaises(ValueError):
            self.items[0]["state"] = "Shutdown"
            destination("iPhone", "", self.inventory, "a")
        self.items[0]["state"] = "Booted"
        self.items.append(self.items[0])
        with self.assertRaises(ValueError):
            destination("iPhone", "", self.inventory, "a")

    def test_standard_selection_excludes_special_runtime(self):
        self.inventory["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"] = self.items
        self.inventory["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-2"] = []
        with self.assertRaises(ValueError):
            destination("iPhone", "", self.inventory, "a")

    def test_duo_requires_its_own_lane_model_and_runtime(self):
        runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
        duo = dict(self.items[0], deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType.iPhone-Duo")
        inventory = {"devices": {runtime: [duo, self.items[1]]}}
        with redirect_stderr(StringIO()):
            self.assertEqual(destination("iPhone", "", inventory, "a", pool="duo"),
                             "platform=iOS Simulator,id=a")
        for family, assigned, pool in [("iPhone", "a", "ordinary-iphone"), ("iPhone", "b", "duo"),
                                       ("iPad", "a", "duo")]:
            with self.subTest(family=family, assigned=assigned, pool=pool), self.assertRaises(ValueError):
                destination(family, "", inventory, assigned, pool=pool)
        self.items.append(dict(duo, udid="d"))
        for pool in ("duo", "ordinary-iphone"):
            with self.subTest(pool=pool), self.assertRaises(ValueError):
                destination("iPhone", "", self.inventory, "d", pool=pool)

    def test_duo_rejects_invalid_runtime_or_unready_device(self):
        duo = dict(self.items[0], deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType.iPhone-Duo")
        for suffix, state in [("17-5-iPhone19-4", "Booted"), ("27-2-iPhone19-4-beta", "Booted"),
                              ("27-2-iPhone19-4", "Shutdown")]:
            runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + suffix
            inventory = {"devices": {runtime: [dict(duo, state=state)]}}
            with self.subTest(runtime=runtime, state=state), redirect_stderr(StringIO()), self.assertRaises(ValueError):
                destination("iPhone", "", inventory, "a", pool="duo")

    def test_missing_assignment_never_selects_a_local_device(self):
        for request in ("", "platform=iOS Simulator,id=a"):
            with self.subTest(request=request), self.assertRaises(ValueError):
                destination("iPhone", request, self.inventory)

    def test_only_managed_assignment_is_valid(self):
        environment = {"CODEX_SIM_IPHONE_UDID": "a", "CODEX_SIM_IPAD_UDID": ""}
        with self.assertRaises(KeyError):
            assignment("iPhone", environment)
        environment["CODEX_SIM_MANAGED_UDID"] = "b"
        with self.assertRaises(ValueError):
            assignment("iPhone", environment)
        environment["CODEX_SIM_MANAGED_UDID"] = "a"
        self.assertEqual(assignment("iPhone", environment), "a")
        with self.assertRaises(ValueError):
            assignment("iPad", environment)

    def test_unregistered_override_cannot_bypass_assignment(self):
        with self.assertRaises(ValueError):
            destination("iPhone", "platform=iOS Simulator,name=Custom", self.inventory, "a")

    def test_no_substitution_when_assigned_runtime_is_old_or_unavailable(self):
        self.items[0]["isAvailable"] = False
        with self.assertRaises(ValueError):
            destination("iPhone", "", self.inventory, "a")
        inventory = {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-17-5": self.items}}
        with self.assertRaises(ValueError):
            destination("iPhone", "", inventory, "b")
