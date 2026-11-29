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

    def test_external_displays(self):
        entries = [
            {"IORegistryEntryID": 1, "Transport": None},  # built-in Retina
            {"IORegistryEntryID": 2, "Transport": {"Upstream": "DP", "Downstream": "DP"}},
            {"IORegistryEntryID": 3, "Transport": {"Upstream": "HDMI", "Downstream": "HDMI"}},
            {"IORegistryEntryID": 4, "Transport": {"Upstream": "Internal", "Downstream": "DP"}},
            {"IORegistryEntryID": 5, "Transport": {"Upstream": "DP", "Downstream": "Embedded"}},
            {"IORegistryEntryID": 6, "Transport": {}},
            {"IORegistryEntryID": 7, "Transport": "DP"},
        ]
        self.assertEqual(tamper_lock.parse_external_displays(entries), frozenset({2, 3}))
        self.assertEqual(tamper_lock.parse_external_displays([]), frozenset())
        self.assertIsNone(tamper_lock.parse_external_displays(None))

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
    ready = tamper_lock.HardwareState(screen_locked=False, lid_closed=True, ac_connected=True, external_displays=frozenset())
    opened = replace(ready, lid_closed=False)
    unplugged = replace(ready, ac_connected=False)
    display = replace(ready, external_displays=frozenset({10}))
    changed = replace(display, lid_closed=False, ac_connected=False)

    def test_edges(self):
        for prev, curr, reason in (
            (None, self.changed, None),
            (self.ready, self.opened, "lid opened"),
            (self.opened, self.opened, None),
            (self.ready, self.unplugged, "AC power disconnected"),
            (self.unplugged, self.unplugged, None),
            (self.ready, self.display, "external display attached"),
            (self.display, self.display, None),
            (self.display, self.ready, None),  # detach isn't an attachment
            (self.display, replace(self.display, external_displays=frozenset({20})), "external display attached"),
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
            curr = replace(prev, lid_closed=None, ac_connected=None, external_displays=None)
            tracked, reason = tamper_lock.evaluate_transition(prev, curr)
            self.assertEqual((tracked, reason), (prev, None))
            self.assertEqual(tamper_lock.evaluate_transition(tracked, prev), (prev, None))
        unknown = replace(self.ready, lid_closed=None, ac_connected=None, external_displays=None)
        self.assertEqual(tamper_lock.evaluate_transition(unknown, self.changed), (self.changed, None))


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
