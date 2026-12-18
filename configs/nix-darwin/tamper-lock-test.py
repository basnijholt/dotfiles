import importlib.util
import plistlib
import subprocess
import sys
import unittest
from dataclasses import replace
from pathlib import Path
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
    display = {"Location": "External", "IORegistryEntryID": 101}
    keyboard = {"Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 6, "IORegistryEntryID": 102}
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
