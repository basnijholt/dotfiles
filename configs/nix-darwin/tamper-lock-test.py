import importlib.util
import plistlib
import subprocess
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from typing import ClassVar
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("tamper_lock", Path(__file__).with_name("tamper-lock.py"))
assert SPEC and SPEC.loader
tamper_lock = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = tamper_lock
SPEC.loader.exec_module(tamper_lock)


class PlistTests(unittest.TestCase):
    def test_console_lock(self):
        remote = {"kCGSSessionOnConsoleKey": False, "CGSSessionScreenIsLocked": True}
        console = {"kCGSSessionOnConsoleKey": 1}
        for entries, expected in (
            ([remote, dict(console, CGSSessionScreenIsLocked=True)], True),
            ([remote, dict(console, CGSSessionScreenIsLocked=False)], False),
            ([remote, console], False),
            ([remote], True),
            ([], True),
        ):
            with self.subTest(entries=entries):
                self.assertIs(tamper_lock.parse_screen_locked({"IOConsoleUsers": entries}), expected)
        self.assertIs(tamper_lock.parse_screen_locked({}), True)
        self.assertIsNone(tamper_lock.parse_screen_locked(None))

    def test_clamshell_and_battery(self):
        for key in ("AppleClamshellState", "ExternalConnected"):
            for value, expected in ((True, True), (False, False), ("false", None)):
                with self.subTest(key=key, value=value):
                    self.assertIs(tamper_lock.parse_first_bool([{key: value}], key), expected)
            self.assertIsNone(tamper_lock.parse_first_bool([], key))
            self.assertIsNone(tamper_lock.parse_first_bool([{}], key))

    @patch("subprocess.check_output")
    def test_ioreg_reads_plist(self, output):
        entries = [{"AppleClamshellState": True}]
        output.return_value = plistlib.dumps(entries)
        self.assertEqual(tamper_lock.read_ioreg("-r", "-k", "AppleClamshellState"), entries)
        self.assertEqual(
            output.call_args.args[0], ["/usr/sbin/ioreg", "-r", "-k", "AppleClamshellState", "-d", "1", "-a"],
        )
        self.assertEqual(output.call_args.kwargs["timeout"], 5)

    @patch("subprocess.check_output")
    def test_ioreg_read_failure(self, output):
        for data in (b"not a plist", b"<?xml version='1.0'?><plist><dict>"):
            output.return_value = data
            self.assertIsNone(tamper_lock.read_ioreg("-n", "Root"))
        for error in (OSError(), subprocess.TimeoutExpired("ioreg", 5), subprocess.CalledProcessError(1, "ioreg")):
            output.side_effect = error
            self.assertIsNone(tamper_lock.read_ioreg("-n", "Root"))


class TransitionTests(unittest.TestCase):
    ready = tamper_lock.HardwareState(screen_locked=False, lid_closed=True, ac_connected=True)
    opened = replace(ready, lid_closed=False)
    unplugged = replace(ready, ac_connected=False)
    changed = replace(ready, lid_closed=False, ac_connected=False)

    def test_edges(self):
        for prev, curr, reason in (
            (None, self.changed, None),
            (self.ready, self.opened, "lid opened"),
            (self.opened, self.opened, None),
            (self.ready, self.unplugged, "AC power disconnected"),
            (self.unplugged, self.unplugged, None),
        ):
            with self.subTest(prev=prev, curr=curr):
                self.assertEqual(tamper_lock.evaluate_transition(prev, curr), (curr, reason))

    def test_changes_while_locked_or_lock_status_unknown(self):
        for screen_locked in (True, None):
            with self.subTest(screen_locked=screen_locked):
                curr = replace(self.changed, screen_locked=screen_locked)
                tracked, reason = tamper_lock.evaluate_transition(self.ready, curr)
                self.assertIsNone(reason)
                self.assertEqual(tracked, replace(self.changed, screen_locked=screen_locked is True))
                self.assertEqual(tamper_lock.evaluate_transition(tracked, self.changed), (self.changed, None))

    def test_transient_missing_fields(self):
        for prev in (self.ready, self.changed):
            curr = replace(prev, lid_closed=None, ac_connected=None)
            tracked, reason = tamper_lock.evaluate_transition(prev, curr)
            self.assertEqual((tracked, reason), (prev, None))
            self.assertEqual(tamper_lock.evaluate_transition(tracked, prev), (prev, None))
        unknown = replace(self.ready, lid_closed=None, ac_connected=None)
        self.assertEqual(tamper_lock.evaluate_transition(unknown, self.changed), (self.changed, None))


class AttachmentTests(unittest.TestCase):
    display: ClassVar = {"Location": "External", "IORegistryEntryID": 101}
    keyboard: ClassVar = {"Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 6, "IORegistryEntryID": 102}
    evaluate = staticmethod(tamper_lock.evaluate_transition)

    @staticmethod
    def sample(*, locked=False, closed=True, **probes):
        console = {"kCGSSessionOnConsoleKey": True, "CGSSessionScreenIsLocked": locked}
        plists = {
            "Root": b"" if locked is None else {"IOConsoleUsers": [console]},
            "AppleClamshellState": b"" if closed is None else [{"AppleClamshellState": closed}],
            "AppleSmartBattery": [{"ExternalConnected": True}],
            "DCPAVServiceProxy": b"",  # No matching services produces no stdout, not an empty plist.
            **probes,
        }

        def ioreg(argv, **_kwargs):
            data = plists.get(argv[-4], [])
            return data if isinstance(data, bytes) else plistlib.dumps(data)

        with patch("subprocess.check_output", side_effect=ioreg):
            return tamper_lock.read_hardware_state()

    def test_physical_attachment_edges(self):
        empty = self.sample()
        mouse = dict(self.keyboard, Transport="Bluetooth", PrimaryUsage=2)
        composite = {
            "Transport": "Bluetooth Low Energy", "PrimaryUsagePage": 12, "PrimaryUsage": 1,
            "DeviceUsagePairs": [{"DeviceUsagePage": 1, "DeviceUsage": 6}], "IORegistryEntryID": 103,
        }
        for probe, device, reason in (
            ("DCPAVServiceProxy", self.display, "external display attached"),
            ("IOHIDInterface", self.keyboard, "external keyboard or mouse attached"),
            ("IOHIDInterface", mouse, "external keyboard or mouse attached"),
            ("IOHIDInterface", composite, "external keyboard or mouse attached"),
            ("IOHIDInterface", dict(composite, Transport="BluetoothLowEnergy"), "external keyboard or mouse attached"),
            ("IOThunderboltSwitch", {"Route String": 1, "IORegistryEntryID": 104}, "Thunderbolt dock attached"),
        ):
            with self.subTest(probe=probe, device=device):
                attached = self.sample(**{probe: [device]})
                self.assertEqual(self.evaluate(empty, attached), (attached, reason))
                self.assertEqual(self.evaluate(attached, attached), (attached, None))
                second = self.sample(**{probe: [device, dict(device, IORegistryEntryID=105)]})
                self.assertEqual(self.evaluate(attached, second), (second, reason))
                detached, trigger = self.evaluate(second, empty)
                self.assertEqual((detached, trigger), (empty, None))
                self.assertEqual(self.evaluate(detached, attached), (attached, reason))

    def test_ignores_embedded_displays_nonphysical_hid_and_host_switches(self):
        ignored = self.sample(
            DCPAVServiceProxy=[dict(self.display, Location="Embedded")],
            IOHIDInterface=[
                dict(self.keyboard, **{"Built-In": True}),
                dict(self.keyboard, Transport="SPI"),
                dict(self.keyboard, Transport="Virtual"),
                dict(self.keyboard, PrimaryUsage=4),
                dict(self.keyboard, PrimaryUsagePage=12),
            ],
            IOThunderboltSwitch=[{"Route String": 0, "IORegistryEntryID": 104}],
        )
        empty = self.sample()
        self.assertEqual(ignored, empty)
        self.assertEqual(self.evaluate(None, ignored), (empty, None))

    def test_missing_probe_does_not_hide_other_additions_or_reset_tracking(self):
        initial = self.sample(DCPAVServiceProxy=[self.display])
        attached = self.sample(DCPAVServiceProxy=[self.display], IOHIDInterface=[self.keyboard])
        for unavailable in (b"invalid plist", {"Location": "External"}, [{"Location": "External"}]):
            with self.subTest(unavailable=unavailable):
                partial = self.sample(DCPAVServiceProxy=unavailable, IOHIDInterface=[self.keyboard])
                self.assertEqual(self.evaluate(initial, partial), (attached, "external keyboard or mouse attached"))
                self.assertEqual(self.evaluate(attached, partial), (attached, None))

    def test_unknown_console_defers_addition_even_if_device_is_gone_at_next_sample(self):
        empty = self.sample()
        unknown = self.sample(locked=None, DCPAVServiceProxy=[self.display])
        tracked, reason = self.evaluate(empty, unknown)
        self.assertIsNone(reason)
        tracked, reason = self.evaluate(tracked, self.sample(locked=None))
        self.assertIsNone(reason)
        self.assertEqual(self.evaluate(tracked, empty), (empty, "external display attached"))
        locked, reason = self.evaluate(tracked, self.sample(locked=True))
        self.assertIsNone(reason)
        self.assertEqual(self.evaluate(locked, empty), (empty, None))

    def test_attachment_while_locked_does_not_relock_on_unlock(self):
        unlocked = self.sample(DCPAVServiceProxy=[self.display])
        locked = replace(unlocked, screen_locked=True)
        self.assertEqual(self.evaluate(self.sample(), locked), (locked, None))
        self.assertEqual(self.evaluate(locked, unlocked), (unlocked, None))

    def test_startup_locks_once_only_if_closed_and_unlocked(self):
        attached = self.sample(DCPAVServiceProxy=[self.display])
        for prev in (None, self.sample(DCPAVServiceProxy=b"invalid plist")):
            self.assertEqual(self.evaluate(prev, attached), (attached, "external display attached"))
        pending, reason = self.evaluate(None, replace(attached, screen_locked=None))
        self.assertIsNone(reason)
        self.assertEqual(self.evaluate(pending, attached), (attached, "external display attached"))
        self.assertEqual(self.evaluate(attached, attached), (attached, None))
        for state in (replace(attached, screen_locked=True), replace(attached, lid_closed=False)):
            self.assertEqual(self.evaluate(None, state), (state, None))
            self.assertEqual(self.evaluate(state, attached), (attached, None))

    def test_startup_defers_attachment_until_lid_is_known(self):
        attached = self.sample(DCPAVServiceProxy=[self.display])
        for locked in (False, None):
            with self.subTest(locked=locked):
                unavailable = self.sample(locked=locked, closed=None, DCPAVServiceProxy=[self.display])
                tracked, reason = self.evaluate(None, unavailable)
                self.assertIsNone(reason)
                tracked, reason = self.evaluate(tracked, attached)
                self.assertEqual((tracked, reason), (attached, "external display attached"))
                self.assertEqual(self.evaluate(tracked, attached), (attached, None))

    def test_startup_does_not_replay_after_lock_or_open_lid(self):
        attached = self.sample(DCPAVServiceProxy=[self.display])
        unavailable = replace(attached, lid_closed=None)
        locked = replace(unavailable, screen_locked=True)
        opened = replace(attached, lid_closed=False)
        for samples in ((locked,), (unavailable, locked), (unavailable, opened)):
            with self.subTest(samples=samples):
                tracked = None
                for curr in samples:
                    tracked, reason = self.evaluate(tracked, curr)
                    self.assertIsNone(reason)
                self.assertEqual(self.evaluate(tracked, attached), (attached, None))

    def test_startup_deferral_does_not_delay_new_addition(self):
        initial = self.sample(closed=None, DCPAVServiceProxy=[self.display])
        tracked, reason = self.evaluate(None, initial)
        self.assertIsNone(reason)
        attached = self.sample(closed=None, DCPAVServiceProxy=[self.display], IOHIDInterface=[self.keyboard])
        tracked, reason = self.evaluate(tracked, attached)
        self.assertEqual(reason, "external keyboard or mouse attached")
        closed = replace(attached, lid_closed=True)
        self.assertEqual(self.evaluate(tracked, closed), (closed, None))

    def test_once_reports_counts_without_identifiers_and_never_locks(self):
        attached = self.sample(DCPAVServiceProxy=[self.display])
        with (
            patch.object(tamper_lock, "read_hardware_state", return_value=attached),
            patch.object(tamper_lock, "lock_screen") as lock,
            patch.object(sys, "argv", ["tamper-lock.py", "--once"]),
            self.assertLogs(level="INFO") as log,
        ):
            tamper_lock.main()
        lock.assert_not_called()
        self.assertIn("'external_displays': 1", log.output[0])
        self.assertIn("Would lock: external display attached", log.output[1])
        self.assertNotIn("101", "\n".join(log.output))


class PhysicalIdleTests(unittest.TestCase):
    def setUp(self):
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=1000))
        self.console = self.enterContext(patch.object(tamper_lock, "read_screen_locked", return_value=False))
        self.lock = self.enterContext(patch.object(tamper_lock, "lock_screen"))
        self.idle = tamper_lock.PhysicalIdle(600, dry_run=False)

    def input_at(self, now):
        self.clock.return_value = now
        self.idle.input()

    def test_only_input_at_threshold_locks_once_before_a_burst(self):
        self.input_at(1599)
        self.lock.assert_not_called()
        self.clock.return_value = 2199
        self.idle.check_console()
        self.lock.assert_not_called()
        self.lock.side_effect = lambda: self.idle.input() if self.lock.call_count == 1 else None
        self.idle.input()
        self.input_at(2200)
        self.lock.assert_called_once_with()

    def test_continued_use_does_not_probe_console_from_input(self):
        for now in range(1000, 6000, 599):
            self.input_at(now)
        self.console.assert_not_called()
        self.lock.assert_not_called()

    def test_native_lock_and_unlock_without_hid_resets_idle(self):
        self.clock.return_value = 1600
        self.console.return_value = True
        self.idle.check_console()
        self.console.return_value = None
        self.idle.check_console()
        self.clock.return_value = 2500
        self.console.return_value = False
        self.idle.check_console()
        self.input_at(2501)
        self.lock.assert_not_called()
        self.input_at(3101)
        self.lock.assert_called_once_with()

    def test_first_input_can_be_the_first_unlocked_observation(self):
        self.console.return_value = True
        self.idle.check_console()
        self.console.return_value = False
        self.input_at(2000)
        self.lock.assert_not_called()

    def test_locked_or_unknown_is_not_an_unlocked_session_and_does_not_queue(self):
        for screen_locked in (True, None):
            with self.subTest(screen_locked=screen_locked):
                self.clock.return_value = 1000
                self.idle = tamper_lock.PhysicalIdle(600, dry_run=False)
                self.console.return_value = screen_locked
                self.input_at(1600)
                self.console.return_value = False
                self.input_at(1601)
                self.lock.assert_not_called()

    def test_dry_run_reports_without_locking(self):
        def resume(idle):
            self.clock.return_value = 1600
            idle.input()

        with (
            patch.object(sys, "argv", ["tamper-lock.py", "--physical-idle-seconds", "600", "--dry-run"]),
            patch.object(tamper_lock, "run_physical_idle", side_effect=resume),
            self.assertLogs(level="INFO") as log,
        ):
            tamper_lock.main()
        self.assertIn("Would lock", log.output[0])
        self.lock.assert_not_called()

    def test_physical_once_only_observes_console(self):
        with (
            patch.object(sys, "argv", ["tamper-lock.py", "--physical-idle-seconds", "600", "--once"]),
            patch.object(tamper_lock, "read_hardware_state") as hardware,
            patch.object(tamper_lock.ctypes, "CDLL") as cdll,
            self.assertLogs(level="INFO"),
        ):
            tamper_lock.main()
        self.console.assert_called_once_with()
        hardware.assert_not_called()
        cdll.assert_not_called()
        self.lock.assert_not_called()


class HIDTests(unittest.TestCase):
    @patch("ctypes.CDLL")
    def test_no_input_monitoring_access_never_opens_manager(self, cdll):
        hid = cdll.return_value
        hid.IOHIDCheckAccess.return_value = 1
        with self.assertLogs(level="WARNING") as log:
            tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=False))
        self.assertEqual(len(log.output), 1)
        self.assertIn("Input Monitoring", log.output[0])
        hid.IOHIDCheckAccess.assert_called_once_with(1)
        hid.IOHIDManagerOpen.assert_not_called()
        hid.IOHIDRequestAccess.assert_not_called()

    @patch("ctypes.c_void_p.in_dll")
    @patch("ctypes.CDLL")
    def test_remapped_typing_prevents_false_lock_on_mouse_movement(self, cdll, _mode):
        api = cdll.return_value
        api.IOHIDCheckAccess.return_value = 0
        api.IOHIDManagerOpen.return_value = -536870203  # Signed kIOReturnExclusiveAccess (0xE00002C5).
        api.IOHIDElementGetUsage.return_value = 0x30
        api.IOHIDElementIsRelative.return_value = True
        api.IOHIDValueGetIntegerValue.return_value = 1
        with (
            patch.object(tamper_lock, "read_screen_locked", return_value=False),
            patch.object(tamper_lock.time, "monotonic", return_value=1000) as clock,
            patch.object(tamper_lock, "lock_screen") as lock,
            self.assertLogs(level="WARNING"),
        ):
            def run_loop(*_args):
                callback = api.IOHIDManagerRegisterInputValueCallback.call_args.args[1]
                matches = plistlib.loads(api.CFDataCreate.call_args.args[1])
                keyboard = {
                    "DeviceUsagePage": 1, "DeviceUsage": 6, "Manufacturer": "pqrs.org",
                    "SerialNumber": "pqrs.org:Karabiner-DriverKit-VirtualHIDKeyboard",
                }
                # A seized keyboard is only visible through the matching remapper output.
                if any(all(keyboard.get(key) == value for key, value in match.items()) for match in matches):
                    api.IOHIDElementGetUsagePage.return_value = 7
                    for now in (1300, 1600, 1900):
                        clock.return_value = now
                        callback(None, 0, None, 1)
                api.IOHIDElementGetUsagePage.return_value = 1
                clock.return_value = 1901
                callback(None, 0, None, 1)
                lock.assert_not_called()
                clock.return_value = 2501
                callback(None, 0, None, 1)
                return 1  # Stop the mock run loop.

            api.CFRunLoopRunInMode.side_effect = run_loop
            tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=False))
        lock.assert_called_once_with()

    @patch("ctypes.c_void_p.in_dll")
    @patch("ctypes.CDLL")
    def test_hid_matching_filters_noise_and_never_reads_key_identities(self, cdll, _mode):
        api = cdll.return_value
        api.IOHIDCheckAccess.return_value = api.IOHIDManagerOpen.return_value = 0
        with (
            patch.object(tamper_lock, "read_screen_locked", return_value=False),
            patch.object(tamper_lock.time, "monotonic", return_value=1000) as clock,
            patch.object(tamper_lock, "lock_screen") as lock,
            self.assertLogs(level="WARNING"),
        ):
            def run_loop(*_args):
                callback = api.IOHIDManagerRegisterInputValueCallback.call_args.args[1]
                clock.return_value = 1599
                for page, usage, relative, integer in (
                    (1, 0x30, False, 40), (1, 0x32, True, 40), (0xFF00, 0, True, 1),
                    (1, 0x31, True, 0), (7, None, False, 0), (9, None, False, 0),
                ):
                    api.IOHIDElementGetUsagePage.return_value = page
                    api.IOHIDElementGetUsage.return_value = usage
                    api.IOHIDElementIsRelative.return_value = relative
                    api.IOHIDValueGetIntegerValue.return_value = integer
                    callback(None, 0, None, 1)
                api.IOHIDElementGetUsagePage.return_value = 12
                api.IOHIDElementIsRelative.return_value = False
                api.IOHIDElementGetLogicalMin.return_value = 0
                # Ignore a wide selector, a non-keyboard control, and a key release.
                for maximum, keyboard, integer in ((0x300, True, 1), (1, False, 1), (1, True, 0)):
                    api.IOHIDElementGetLogicalMax.return_value = maximum
                    api.IOHIDDeviceConformsTo.return_value = keyboard
                    api.IOHIDValueGetIntegerValue.return_value = integer
                    callback(None, 0, 2, 1)
                api.IOHIDValueGetIntegerValue.return_value = 1
                callback(None, 1, 2, 1)  # Failed callback, even if the payload is nonzero.
                lock.assert_not_called()
                api.IOHIDElementGetUsage.reset_mock()
                clock.return_value = 1600
                # Each press or scroll must trigger after its own full idle interval.
                for count, (page, axis) in enumerate(((12, None), (7, None), (9, None), (1, 0x38), (12, 0x238)), 1):
                    api.IOHIDElementGetUsagePage.return_value = page
                    api.IOHIDElementIsRelative.return_value = axis is not None
                    api.IOHIDElementGetUsage.return_value = axis
                    callback(None, 0, 2, 1)
                    self.assertEqual(lock.call_count, count, f"page={page}, axis={axis}")
                    if axis is None:
                        api.IOHIDElementGetUsage.assert_not_called()
                    clock.return_value += 600
                return 1  # No sources remain; exit instead of spinning.

            api.CFRunLoopRunInMode.side_effect = run_loop
            tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=False))
        self.assertEqual(lock.call_count, 5)
        api.IOHIDManagerOpen.assert_called_once_with(api.IOHIDManagerCreate.return_value, 0)
        api.IOHIDManagerSetDeviceMatchingMultiple.assert_called_once_with(
            api.IOHIDManagerCreate.return_value, api.CFPropertyListCreateWithData.return_value,
        )
        matches = plistlib.loads(api.CFDataCreate.call_args.args[1])
        physical = [
            {"DeviceUsagePage": 1, "DeviceUsage": usage, "Transport": transport}
            for usage in (2, 6) for transport in (
                "USB", "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy", "FIFO", "SPI",
            )
        ]
        self.assertCountEqual(matches, physical + [
            {
                "DeviceUsagePage": 1, "DeviceUsage": usage, "Manufacturer": "pqrs.org",
                "SerialNumber": f"pqrs.org:Karabiner-DriverKit-VirtualHID{kind}",
            }
            for usage, kind in ((2, "Pointing"), (6, "Keyboard"))
        ])


class LockTests(unittest.TestCase):
    @patch("subprocess.run")
    @patch("ctypes.CDLL")
    def test_lock_uses_login_framework(self, cdll, run):
        tamper_lock.lock_screen()
        cdll.return_value.SACLockScreenImmediate.assert_called_once_with()
        run.assert_not_called()

    @patch("subprocess.run")
    @patch("ctypes.CDLL", side_effect=OSError("login framework unavailable"))
    def test_fallback_to_display_sleep(self, _cdll, run):
        with self.assertLogs(level="WARNING"):
            tamper_lock.lock_screen()
        run.assert_called_once_with(["/usr/bin/pmset", "displaysleepnow"], check=True, timeout=5)


if __name__ == "__main__":
    unittest.main()
