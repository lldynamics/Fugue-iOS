"""Synthetic inventories only. These checks never query, launch or change simulators."""
from contextlib import redirect_stderr
from io import StringIO
import unittest

from simulator_destination import destination


class SimulatorDestinationTests(unittest.TestCase):
    def setUp(self):
        self.items = [
            dict(deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType." + model,
                 name="Renamed", udid=uid, state="Shutdown", isAvailable=True)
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

    def test_busy_or_ambiguous_device_is_not_selected(self):
        with redirect_stderr(StringIO()), self.assertRaises(ValueError):
            self.items[0]["state"] = "Booted"
            destination("iPhone", "", self.inventory, "a")
        self.items[0]["state"] = "Shutdown"
        self.items.append(self.items[0])
        with self.assertRaises(ValueError):
            destination("iPhone", "", self.inventory, "a")

    def test_standard_selection_excludes_special_runtime(self):
        self.inventory["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"] = self.items
        self.inventory["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-2"] = []
        with self.assertRaises(ValueError):
            destination("iPhone", "", self.inventory, "a")

    def test_missing_assignment_never_selects_a_local_device(self):
        for request in ("", "platform=iOS Simulator,id=a"):
            with self.subTest(request=request), self.assertRaises(ValueError):
                destination("iPhone", request, self.inventory)
