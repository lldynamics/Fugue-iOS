"""Synthetic inventories only. These checks never query, launch or change simulators."""
from contextlib import redirect_stderr
from io import StringIO
import unittest

from simulator_destination import assignment, destination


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
