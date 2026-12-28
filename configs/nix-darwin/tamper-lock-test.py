import gc
import importlib.util
import itertools
import os
import plistlib
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
import weakref
from contextlib import nullcontext
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, call, patch

SPEC = importlib.util.spec_from_file_location("tamper_lock", Path(__file__).with_name("tamper-lock.py"))
assert SPEC and SPEC.loader
tamper_lock = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = tamper_lock
SPEC.loader.exec_module(tamper_lock)


def then_repeat(*values):
    return itertools.chain(values, itertools.repeat(values[-1]))


def mock_hold_apis(api):
    def fill(value):
        def read(*args):
            args[-1]._obj.value = value
            return 0
        return read

    def displays(_limit, entries, count):
        entries[0], count._obj.value = 8, 1
        return 0

    api.CFStringCreateWithCString.side_effect = itertools.cycle((1, 2))
    if api.CGGetOnlineDisplayList.side_effect is None:
        api.CGGetOnlineDisplayList.side_effect = displays
        api.CGDisplayIsBuiltin.return_value = True
    api.IOPMAssertionCreateWithName.side_effect = fill(42)
    api.IOPMAssertionCreateWithName.__name__ = "IOPMAssertionCreateWithName"
    api.IOPMAssertionRelease.return_value = api.DisplayServicesSetBrightness.return_value = 0
    api.DisplayServicesGetBrightness.side_effect = fill(0.625)


def mock_panel(test, api):
    marker = Path(test.enterContext(tempfile.TemporaryDirectory())) / "ddc.lock"
    marker.touch()
    test.enterContext(patch.object(tamper_lock, "DDC_LOCK", marker))

    def launch(op):
        api.ddc(op)
        if op == "standby":
            marker.write_bytes(b"1")
        return Mock(**{"poll.side_effect": lambda: finish(op)})

    def finish(op):
        result = api.ddc_result(op)
        if op == "wake" and result == 0:
            marker.write_bytes(b"")
        return result

    api.ddc_result.side_effect = lambda op: int(op != "wake")
    return test.enterContext(patch.object(tamper_lock, "launch_ddc", side_effect=launch))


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

    @patch("subprocess.check_output")
    def test_first_touch_allows_five_seconds_to_read_console(self, output):
        output.return_value = plistlib.dumps({"IOConsoleUsers": [{"kCGSSessionOnConsoleKey": True}]})
        with (
            patch.object(tamper_lock.time, "monotonic", side_effect=(1000, 1600)),
            patch.object(tamper_lock, "lock_screen") as lock,
        ):
            tamper_lock.PhysicalIdle(600, dry_run=False).input()
        output.assert_called_once_with(["/usr/sbin/ioreg", "-n", "Root", "-d", "1", "-a"], stderr=subprocess.DEVNULL, timeout=5)
        lock.assert_called_once_with()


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
            if isinstance(data, subprocess.SubprocessError):
                raise data
            return data if isinstance(data, bytes) else plistlib.dumps(data)

        with patch("subprocess.check_output", side_effect=ioreg):
            return tamper_lock.read_hardware_state()

    def test_physical_hardware_edges(self):
        empty = self.sample(closed=False)
        mouse = dict(self.keyboard, Transport="Bluetooth", PrimaryUsage=2)
        composite = {
            "Transport": "Bluetooth Low Energy", "PrimaryUsagePage": 12, "PrimaryUsage": 1,
            "DeviceUsagePairs": [{"DeviceUsagePage": 1, "DeviceUsage": 6}], "IORegistryEntryID": 103,
        }
        for probe, device, label in (
            ("DCPAVServiceProxy", self.display, "external display"),
            ("IOHIDInterface", self.keyboard, "external keyboard or mouse"),
            ("IOHIDInterface", mouse, "external keyboard or mouse"),
            ("IOHIDInterface", composite, "external keyboard or mouse"),
            ("IOHIDInterface", dict(composite, Transport="BluetoothLowEnergy"), "external keyboard or mouse"),
            ("IOThunderboltSwitch", {"Route String": 1, "IORegistryEntryID": 104}, "Thunderbolt dock"),
        ):
            with self.subTest(probe=probe, device=device):
                attached = self.sample(closed=False, **{probe: [device]})
                replacement = dict(device, IORegistryEntryID=105)
                second = self.sample(closed=False, **{probe: [device, replacement]})
                swapped = self.sample(closed=False, **{probe: [replacement]})
                self.assertEqual(self.evaluate(empty, attached), (attached, f"{label} attached"))
                self.assertEqual(self.evaluate(attached, attached), (attached, None))
                self.assertEqual(self.evaluate(attached, second), (second, f"{label} attached"))
                self.assertEqual(self.evaluate(attached, swapped), (swapped, f"{label} attached"))
                self.assertEqual(self.evaluate(second, attached), (attached, f"{label} detached"))
                self.assertEqual(self.evaluate(attached, empty), (empty, f"{label} detached"))
                self.assertEqual(self.evaluate(empty, empty), (empty, None))

    def test_addition_takes_precedence_over_detachment(self):
        display = self.sample(DCPAVServiceProxy=[self.display])
        keyboard = self.sample(IOHIDInterface=[self.keyboard])
        self.assertEqual(self.evaluate(display, keyboard), (keyboard, "external keyboard or mouse attached"))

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
        empty = self.sample()
        initial = self.sample(DCPAVServiceProxy=[self.display])
        attached = self.sample(DCPAVServiceProxy=[self.display], IOHIDInterface=[self.keyboard])
        detached = self.sample(IOHIDInterface=[self.keyboard])
        for unavailable in (
            b"invalid plist", {"Location": "External"}, [{"Location": "External"}],
            subprocess.CalledProcessError(1, "ioreg"),
        ):
            with self.subTest(unavailable=unavailable):
                partial = self.sample(DCPAVServiceProxy=unavailable, IOHIDInterface=[self.keyboard])
                first = self.sample(DCPAVServiceProxy=unavailable)
                self.assertEqual(self.evaluate(first, empty), (empty, None))
                self.assertEqual(self.evaluate(initial, partial), (attached, "external keyboard or mouse attached"))
                tracked, reason = self.evaluate(attached, partial)
                self.assertEqual((tracked, reason), (attached, None))
                self.assertEqual(self.evaluate(tracked, detached), (detached, "external display detached"))

    def test_hardware_changes_defer_for_unknown_console_and_clear_on_lock(self):
        present = [self.display]
        for before, after, action in (([], present, "attached"), (present, [], "detached")):
            with self.subTest(action=action):
                initial = self.sample(DCPAVServiceProxy=before)
                changed = self.sample(DCPAVServiceProxy=after)
                unknown = replace(changed, screen_locked=None)
                tracked, reason = self.evaluate(initial, unknown)
                self.assertIsNone(reason)

                locked = replace(changed, screen_locked=True)
                for prev in (initial, tracked):
                    self.assertEqual(self.evaluate(prev, locked), (locked, None))
                self.assertEqual(self.evaluate(locked, unknown), (locked, None))
                self.assertEqual(self.evaluate(locked, changed), (changed, None))

                tracked, reason = self.evaluate(tracked, replace(initial, screen_locked=None))
                self.assertIsNone(reason)
                self.assertEqual(self.evaluate(tracked, initial), (initial, f"external display {action}"))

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

    def test_headless_detachment_locks_unless_dry_run(self):
        attached = self.sample(closed=False, DCPAVServiceProxy=[self.display])
        detached = self.sample(closed=False)
        for dry_run, action in ((False, "Locking"), (True, "Would lock")):
            with (
                self.subTest(dry_run=dry_run),
                patch.object(tamper_lock.ctypes, "CDLL") as cdll,
                patch.object(tamper_lock, "read_hardware_state", side_effect=(attached, detached)),
                patch.object(tamper_lock, "lock_screen") as lock,
                patch.object(tamper_lock.time, "sleep", side_effect=(None, KeyboardInterrupt)),
                self.assertLogs(level="INFO") as log,
            ):
                mock_hold_apis(cdll.return_value)
                with self.assertRaises(KeyboardInterrupt):
                    tamper_lock.run_headless(once=False, dry_run=dry_run)
                self.assertEqual(lock.call_args_list, [] if dry_run else [call()])
                self.assertIn(f"INFO:root:{action}: external display detached", log.output)


class HeadlessBacklightTests(unittest.TestCase):
    def test_lid_backlight(self):
        closed = tamper_lock.HardwareState(False, True, True, external_displays=frozenset())
        opened, unknown = replace(closed, lid_closed=False), replace(closed, lid_closed=None)
        docked = replace(closed, external_displays=frozenset({101}))
        dim, lock = call.DisplayServicesSetBrightness(8, 0.0), call.lock_screen()
        wake = call.DisplayServicesSetBrightness(8, 0.5)
        for name, samples, readings, expected in (
            ("close and open", (opened, closed, opened), (0.625, 0.625, 0.0), [dim, lock, wake]),
            ("restart while closed", (closed, opened), (0.0, 0.0), [lock, wake]),
            ("restart after opening", (opened, opened), (0.0, 0.5), [lock, wake]),
            ("unreadable console", (closed, replace(opened, screen_locked=None)), (0.0, 0.0), [lock, wake]),
            ("already locked", (closed, replace(opened, screen_locked=True)), (0.0, 0.0), [wake]),
            ("external display", (docked,), (), [lock]),
            ("unreadable lid", (docked, unknown), (), [lock, lock]),
            ("API failure", (closed, closed, opened), (), [lock]),
            ("dry run", (closed, opened), (), []),
            ("once", (closed,), (), []),
        ):
            api = Mock()
            mock_hold_apis(api)
            levels = iter(readings)

            def get(_panel, out):
                if name == "API failure":
                    raise OSError("DisplayServices unavailable")
                out._obj.value = next(levels)
                return 0

            api.DisplayServicesGetBrightness.side_effect = get
            with (
                self.subTest(name=name),
                patch.object(tamper_lock.ctypes, "CDLL", return_value=api),
                patch.object(tamper_lock, "read_hardware_state", side_effect=samples),
                patch.object(tamper_lock, "lock_screen", api.lock_screen),
                patch.object(tamper_lock.time, "sleep", side_effect=[None] * (len(samples) - 1) + [KeyboardInterrupt]),
                patch.object(tamper_lock.logging, "warning") as warning,
            ):
                once = name == "once"
                with nullcontext() if once else self.assertRaises(KeyboardInterrupt):
                    tamper_lock.run_headless(once=once, dry_run=name == "dry run")
                self.assertEqual([c for c in api.method_calls if c[0] in ("DisplayServicesSetBrightness", "lock_screen")], expected)
                self.assertEqual(warning.call_count, int(name == "API failure"))


class PhysicalIdleTests(unittest.TestCase):
    docked = tamper_lock.HardwareState(False, True, True, external_displays=frozenset({101}))
    undocked = replace(docked, external_displays=frozenset())
    open_on_ac = replace(undocked, lid_closed=False)

    def setUp(self):
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=1000))
        self.console = self.enterContext(patch.object(tamper_lock, "read_screen_locked", return_value=False))
        self.pmset = self.enterContext(patch("subprocess.check_output", return_value=b""))
        self.lock = self.enterContext(patch.object(tamper_lock, "lock_screen"))
        self.idle = tamper_lock.PhysicalIdle(600, dry_run=False)
        self.samples = self.enterContext(patch.object(tamper_lock, "HardwareSample", side_effect=self.manual_sample))
        mock_panel(self, Mock())

    @staticmethod
    def manual_sample(started):
        sample = Mock(started=started, outdated=False, state=None)
        sample.is_alive.return_value = True
        return sample

    def poll_at(self, now, completed=None, *, locked=False):
        if completed is not None:
            self.assertIsNotNone(self.idle.sample, "no in-flight sample to complete")
            self.idle.sample.state = completed
            self.idle.sample.is_alive.return_value = False
        self.clock.return_value = now
        self.console.return_value = locked
        self.idle.poll_hardware(allow_hold=True)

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
        self.lock.assert_called_once_with()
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

    def test_hardware_uses_existing_dock_as_baseline_at_full_idle(self):
        self.poll_at(1299)
        self.samples.assert_not_called()
        self.poll_at(1600)
        self.poll_at(1601, replace(self.docked, lid_closed=None))
        self.poll_at(1602, self.docked)
        self.poll_at(1603, replace(self.docked, external_displays=None))
        self.lock.assert_not_called()  # Neither lid recovery nor a failed device probe is an edge.
        self.poll_at(1604, self.undocked)
        self.lock.assert_called_once_with()
        self.input_at(1604)
        self.lock.assert_called_once_with()

    def test_hardware_dry_run_reports_attachment(self):
        self.idle.dry_run = True
        self.poll_at(1600)
        self.poll_at(1601, self.undocked)
        with self.assertLogs(level="INFO") as log:
            self.poll_at(1602, self.docked)
        self.assertIn("Would lock: external display attached", log.output[0])
        self.lock.assert_not_called()

    def test_slow_unrelated_probe_does_not_hide_persistent_ac_loss(self):
        powered = replace(self.docked, thunderbolt_docks=frozenset({102}))
        unplugged = replace(powered, ac_connected=False)
        self.poll_at(1598)
        self.poll_at(1599, powered)
        self.poll_at(1600)
        self.poll_at(1601)  # AC disconnects while the read started at 599 s is still in flight.
        self.poll_at(1602, replace(unplugged, thunderbolt_docks=None))  # Stale; keep the powered baseline.
        self.lock.assert_not_called()
        self.assertEqual(self.idle.hardware, powered)
        with self.assertLogs(level="INFO") as log:
            self.poll_at(1603, unplugged)
        self.assertIn("Locking: AC power disconnected", log.output[0])
        self.lock.assert_called_once_with()

    def test_unreadable_console_discards_sweep_but_not_baseline(self):
        self.poll_at(1600)
        self.poll_at(1601, self.docked)
        self.poll_at(1602, locked=None)
        self.assertEqual(self.samples.call_count, 2)
        self.poll_at(1603, self.undocked)  # Started before the gap; do not act on it even after recovery.
        self.lock.assert_not_called()
        self.poll_at(1604, self.undocked)
        self.lock.assert_called_once_with()

    def test_hardware_waits_for_new_idle_after_native_unlock(self):
        self.poll_at(1600)
        self.poll_at(1601, self.docked)
        self.poll_at(1602, self.undocked, locked=True)
        self.poll_at(1700)
        self.poll_at(1999)
        self.assertEqual(self.samples.call_count, 2)
        self.poll_at(2299)
        self.poll_at(2300, self.undocked)
        self.poll_at(2301, self.undocked)
        self.lock.assert_not_called()

    def test_lock_seen_only_by_slow_worker_restarts_idle(self):
        self.poll_at(1600)
        self.poll_at(1601, self.docked)
        self.poll_at(1607, replace(self.undocked, screen_locked=True))
        self.poll_at(1608)  # First live unlocked check after the worker's lock observation.
        self.poll_at(1907)
        self.assertEqual(self.samples.call_count, 2)
        self.poll_at(2207)
        self.poll_at(2208, self.undocked)
        self.poll_at(2209, self.undocked)
        self.lock.assert_not_called()

    def hold_apis(self):
        cdll = self.enterContext(patch.object(tamper_lock.ctypes, "CDLL"))
        mock_hold_apis(cdll.return_value)
        return cdll

    def hold_at_threshold(self):
        self.poll_at(1599)
        self.poll_at(1600, self.open_on_ac)

    def test_idle_to_hold_to_dark_to_touch(self):
        api = self.hold_apis().return_value
        api.attach_mock(self.lock, "lock_screen")
        self.idle = tamper_lock.PhysicalIdle(24, dry_run=False)
        with self.assertLogs(level="INFO") as log:
            self.poll_at(1012)
            self.poll_at(1013, self.open_on_ac)
            self.assertEqual(api.IOPMAssertionCreateWithName.call_args.args[:3], (1, 255, 2))
            api.CFStringCreateWithCString.assert_any_call(None, b"PreventUserIdleDisplaySleep", 0x08000100)
            self.poll_at(1016, self.open_on_ac)  # A slow read is discarded without releasing the hold.
            api.IOPMAssertionRelease.assert_not_called()
            for now in range(1017, 1024):
                self.poll_at(now, self.open_on_ac)
            api.DisplayServicesSetBrightness.assert_not_called()
            self.poll_at(1024, self.open_on_ac)
            self.poll_at(1025, self.open_on_ac)
            self.input_at(1026)
            api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
            api.IOPMAssertionRelease.assert_not_called()
            self.poll_at(1026)
        self.assertEqual([c for c in api.method_calls if not c[0].startswith("CG")][-3:], [
            call.lock_screen(), call.DisplayServicesSetBrightness(8, 0.625), call.IOPMAssertionRelease(42),
        ])
        self.assertEqual(len(log.output), 3)  # Start, lock, end.

    def test_unplugging_while_dark_locks_before_next_poll_restores_brightness(self):
        api = self.hold_apis().return_value
        api.attach_mock(self.lock, "lock_screen")
        self.hold_at_threshold()
        self.poll_at(1610, self.open_on_ac)  # Too stale to renew the hold.
        self.poll_at(1611, replace(self.open_on_ac, ac_connected=False))  # The hold would also expire this poll.
        self.lock.assert_called_once_with()
        api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
        api.IOPMAssertionRelease.assert_not_called()
        self.poll_at(1612)
        self.assertEqual([c for c in api.method_calls if not c[0].startswith("CG")][-3:], [
            call.lock_screen(), call.DisplayServicesSetBrightness(8, 0.625), call.IOPMAssertionRelease(42),
        ])

    def test_video_or_failed_read_defers_dimming_but_agent_assertions_do_not(self):
        api = self.hold_apis().return_value
        agents = b"\n".join(b'pid 123(agent): NoDisplaySleepAssertion named: "%s"' % name for name in (
            b"Capturing", b"MindRoom Desktop Control", b"Codex Computer Use interaction", b"caffeinate command-line tool",
        ))
        video = b'pid 85430(Spotify): [0x0003e0a600058a11] 00:11:57 NoDisplaySleepAssertion named: "Video Wake Lock"'

        def video_at_threshold(*_args, **_kwargs):
            self.samples.assert_called_with(1600)
            return agents + b"\n" + video

        self.pmset.side_effect = video_at_threshold
        self.poll_at(1598)
        self.poll_at(1599, self.open_on_ac)
        self.pmset.assert_not_called()
        self.poll_at(1600, self.open_on_ac)
        api.DisplayServicesSetBrightness.assert_not_called()
        api.IOPMAssertionCreateWithName.assert_called_once()
        api.IOPMAssertionRelease.assert_not_called()

        for now, failure in enumerate((
            OSError(), subprocess.TimeoutExpired("pmset", 1), subprocess.CalledProcessError(1, "pmset"),
        ), start=1601):
            self.pmset.side_effect = failure
            self.poll_at(now, self.open_on_ac)
            api.DisplayServicesSetBrightness.assert_not_called()
        self.pmset.side_effect = None
        self.pmset.return_value = agents
        self.poll_at(1604, self.open_on_ac)
        api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
        self.pmset.return_value += b"\n" + video
        self.poll_at(1605, self.open_on_ac)
        self.assertEqual(self.pmset.call_args_list, [
            call(["/usr/bin/pmset", "-g", "assertions"], stderr=subprocess.DEVNULL, timeout=0.5),
        ] * 5)
        api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
        self.input_at(1606)
        self.lock.assert_called_once_with()
        self.poll_at(1606)
        api.DisplayServicesSetBrightness.assert_called_with(8, 0.625)

    def test_hold_expires_after_ten_seconds_without_confirmation(self):
        api = self.hold_apis().return_value
        for change in (
            {"ac_connected": False}, {"lid_closed": True}, {"external_displays": frozenset({101})},
            {"external_displays": None}, {"screen_locked": None}, {"screen_locked": True},
        ):
            with self.subTest(change=change):
                api.reset_mock()
                self.clock.return_value = 1000
                self.idle = tamper_lock.PhysicalIdle(600, dry_run=False)
                locked = change.get("screen_locked", False)
                if locked is True:
                    self.hold_at_threshold()
                    self.poll_at(1601, locked=True)
                else:
                    self.poll_at(1598)
                    self.poll_at(1599, self.open_on_ac)
                    # Change before the lock threshold so only the hold's timeout is in play.
                    sample = self.open_on_ac if locked is None else replace(self.open_on_ac, **change)
                    self.poll_at(1599.5, sample, locked=locked)
                    self.poll_at(1600, locked=locked)
                    self.poll_at(1609, locked=locked)
                    api.IOPMAssertionRelease.assert_not_called()
                    self.poll_at(1610, self.open_on_ac if locked is False else None, locked=locked)
                api.DisplayServicesSetBrightness.assert_called_with(8, 0.625)
                api.IOPMAssertionRelease.assert_called_once_with(42)

    def test_early_hardware_change_updates_baseline_without_locking_or_resetting_idle(self):
        self.poll_at(1596)
        self.poll_at(1597, self.docked)
        self.poll_at(1598, self.undocked)
        self.lock.assert_not_called()
        self.assertEqual(self.idle.hardware, self.undocked)
        self.assertEqual(self.idle.last_input, 1000)
        self.poll_at(1599, self.docked)
        self.poll_at(1600, self.docked)
        self.poll_at(1601, self.undocked)
        self.lock.assert_called_once_with()

    def test_hold_api_failure_warns_once_and_does_not_disable_lock(self):
        api = self.hold_apis().return_value
        api.IOPMAssertionCreateWithName.side_effect = None
        api.IOPMAssertionCreateWithName.return_value = -1
        with self.assertLogs(level="WARNING") as log:
            self.hold_at_threshold()
            self.poll_at(1601, self.open_on_ac)
            self.input_at(1602)
        self.assertEqual(len(log.output), 1)
        api.IOPMAssertionCreateWithName.assert_called_once()
        api.DisplayServicesSetBrightness.assert_not_called()
        self.lock.assert_called_once_with()

    def test_brightness_failure_releases_assertion(self):
        api = self.hold_apis().return_value
        api.DisplayServicesGetBrightness.__name__ = "DisplayServicesGetBrightness"
        api.DisplayServicesGetBrightness.side_effect = None
        api.DisplayServicesGetBrightness.return_value = -1
        with self.assertLogs(level="WARNING") as log:
            self.hold_at_threshold()
            self.poll_at(1601, self.open_on_ac)
        self.assertEqual(len(log.output), 1)
        api.DisplayServicesSetBrightness.assert_not_called()
        api.IOPMAssertionRelease.assert_called_once_with(42)

    def test_dry_run_hold_calls_neither_api(self):
        cdll = self.hold_apis()
        self.idle = tamper_lock.PhysicalIdle(600, dry_run=True)
        with self.assertLogs(level="INFO") as log:
            self.hold_at_threshold()
            self.input_at(1601)
            self.poll_at(1601)
        self.assertEqual([line.split(":root:")[1] for line in log.output], [
            "Would hold off auto-lock", "Would lock: physical input resumed after idle", "Would end auto-lock hold",
        ])
        cdll.assert_not_called()
        self.lock.assert_not_called()

    def dock_with_ddc(self):
        api = self.hold_apis().return_value
        mock_panel(self, api)
        api.ddc_result.return_value = 0
        api.ddc_result.side_effect = None
        api.attach_mock(self.lock, "lock_screen")
        self.idle.lid = Mock(awake=True, **{
            "closed.return_value": True, "on_ac.return_value": True, "external_count.return_value": 1,
        })
        return api

    def poll_docked(self, state=None):
        self.poll_at(1000)
        self.poll_at(1001)
        self.poll_at(1300)
        for now in (1301, 1598, 1599, 1600, 1601):
            self.poll_at(now, state or self.docked)

    def test_docked_closed_goes_dark_then_locks_before_retrying_wake(self):
        api = self.dock_with_ddc()
        self.poll_docked()
        api.IOPMAssertionCreateWithName.assert_called_once()
        self.assertEqual(api.ddc.call_args_list, [call("probe"), call("standby")])
        api.DisplayServicesSetBrightness.assert_not_called()
        api.reset_mock()
        api.ddc_result.side_effect = then_repeat(1, 0)
        self.input_at(1602)
        for now in range(1602, 1607):
            self.poll_at(now)
        self.assertEqual(api.method_calls[0], call.lock_screen())
        self.assertEqual(api.ddc.call_args_list, [call("wake")] * 2)

    def test_standby_that_cannot_start_returns_auto_lock_to_macos(self):
        api = self.dock_with_ddc()
        launch = tamper_lock.launch_ddc.side_effect

        def too_many_processes(op):
            if op == "standby":
                raise BlockingIOError(35, "Resource temporarily unavailable")
            return launch(op)

        tamper_lock.launch_ddc.side_effect = too_many_processes
        with self.assertLogs(level="WARNING") as log:
            self.poll_docked()
        self.assertEqual(len(log.output), 1)
        api.IOPMAssertionCreateWithName.assert_called_once()
        api.IOPMAssertionRelease.assert_called_once_with(42)

    def test_builtin_missing_from_one_display_list_is_dimmed_on_the_next_poll(self):
        api = self.hold_apis().return_value
        mock_panel(self, api)
        online = api.CGGetOnlineDisplayList.side_effect
        api.CGGetOnlineDisplayList.side_effect = None
        api.CGGetOnlineDisplayList.return_value = -1
        self.hold_at_threshold()
        api.DisplayServicesSetBrightness.assert_not_called()
        api.CGGetOnlineDisplayList.side_effect = online
        self.poll_at(1601, self.open_on_ac)
        api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)

    def test_unreadable_console_on_touch_still_locks_before_the_wake(self):
        api = self.dock_with_ddc()
        self.poll_docked()
        self.console.return_value = None
        self.input_at(1602)
        self.lock.assert_not_called()
        self.poll_at(1602, locked=None)
        order = [c for c in api.mock_calls if c in (call.lock_screen(), call.ddc("wake"))]
        self.assertEqual(order, [call.lock_screen(), call.ddc("wake")])

    def test_reconnected_display_locks_then_wakes(self):
        api = self.dock_with_ddc()
        self.poll_docked()
        api.reset_mock()
        self.idle.lid.external_count.return_value = 0
        self.poll_at(1602, self.undocked)
        api.ddc.assert_not_called()
        self.idle.lid.external_count.return_value = 1
        self.poll_at(1603)  # Already unlocked again: waking the Dell must not lock a returned user.
        self.idle.hold.stop()
        self.assertEqual(api.method_calls[0], call.lock_screen())
        self.lock.assert_called_once()
        api.ddc.assert_called_with("wake")

    def test_session_locks_before_either_panel_lights_up(self):
        api = self.open_dock()
        dark = [call.ddc("standby"), call.DisplayServicesSetBrightness(8, 0.0)]
        lit = [call.lock_screen(), call.DisplayServicesSetBrightness(8, 0.625), call.ddc("wake")]
        for case, standby in (("standby fails", 1), ("console unreadable", 0), ("standby running", None), ("stalled", 0)):
            with self.subTest(case=case):
                api.reset_mock()
                self.idle.last_input, self.idle.was_locked = 1000, False
                tamper_lock.DDC_LOCK.write_bytes(b"")
                api.ddc_result.side_effect = lambda op: standby if op == "standby" else 0
                self.poll_docked(replace(self.docked, lid_closed=False))
                if case == "console unreadable" or case == "standby running":
                    self.console.return_value = None
                    self.input_at(1602)
                    self.poll_at(1602, locked=None)
                elif case == "stalled":
                    self.poll_at(1612)
                    self.poll_at(1613)
                else:
                    self.poll_at(1602)
                expected = dark + (lit[:2] if standby is None else lit)
                self.assertEqual([c for c in api.mock_calls if c in dark + lit], expected)
                self.idle.hold.stop()

    def test_lock_seen_only_by_worker_is_not_repeated_before_the_wake(self):
        api = self.dock_with_ddc()
        self.poll_docked()
        self.poll_at(1602, replace(self.docked, screen_locked=True))
        self.poll_at(1603)
        self.lock.assert_not_called()
        api.ddc.assert_called_with("wake")

    def test_failed_probe_repeats_only_when_display_set_changes_or_after_input(self):
        api = self.dock_with_ddc()
        api.ddc_result.side_effect = lambda op: int(op == "probe")
        self.poll_docked(replace(self.docked, external_displays=frozenset({101, 102})))
        api.ddc.assert_not_called()
        self.poll_at(1602, self.docked)  # Hardware change ends this idle interval.
        self.lock.assert_called_once()
        self.poll_at(1902)
        self.poll_at(1903, self.docked)
        self.poll_at(1904, self.docked)
        self.poll_at(2000, self.docked)
        self.poll_at(2001, replace(self.docked, external_displays=frozenset({102})))
        self.assertEqual(api.ddc.call_args_list, [call("probe"), call("probe")])
        api.IOPMAssertionCreateWithName.assert_not_called()

    def test_marker_stat_failure_does_not_block_probing(self):
        api = self.dock_with_ddc()
        with patch.object(tamper_lock, "DDC_LOCK", Mock(**{"stat.side_effect": PermissionError})):
            self.poll_docked()
        api.ddc.assert_any_call("probe")
        api.IOPMAssertionCreateWithName.assert_called_once()

    def test_video_defers_standby_then_ac_loss_locks_before_wake(self):
        api = self.dock_with_ddc()
        self.pmset.return_value = b'named: "Video Wake Lock"'
        self.poll_docked()
        api.IOPMAssertionCreateWithName.assert_called_once()
        self.assertNotIn(call("standby"), api.ddc.call_args_list)
        self.pmset.return_value = b""
        self.poll_at(1602, self.docked)
        api.ddc.assert_any_call("standby")
        api.reset_mock()
        self.idle.lid.on_ac.return_value = False
        self.poll_at(1603, replace(self.docked, ac_connected=False))
        self.assertEqual(api.method_calls[0], call.lock_screen())
        api.ddc.assert_called_once_with("wake")

    def test_ac_loss_before_the_threshold_leaves_auto_lock_to_macos(self):
        api = self.open_dock()
        opened = replace(self.docked, lid_closed=False)
        for now in (1000, 1001, 1300):
            self.poll_at(now)
        for now in (1301, 1302, 1303):
            self.poll_at(now, opened)
        api.IOPMAssertionCreateWithName.assert_called_once()
        self.idle.lid.on_ac.return_value = False
        for now in (1420, 1421, 1600, 1601, 1602):
            self.poll_at(now, replace(opened, ac_connected=False))
        api.IOPMAssertionRelease.assert_called_once_with(42)
        self.lock.assert_not_called()

    def test_probe_finishing_on_battery_does_not_qualify_the_display(self):
        api = self.open_dock()
        opened = replace(self.docked, lid_closed=False)
        api.ddc_result.side_effect = lambda op: None
        for now in (1000, 1001, 1300):
            self.poll_at(now)
        for now in (1301, 1302):
            self.poll_at(now, opened)
        api.ddc.assert_called_once_with("probe")
        self.idle.lid.on_ac.return_value = False
        self.poll_at(1303, replace(opened, ac_connected=False))
        api.ddc_result.side_effect = lambda op: 0
        for now in (1304, 1600, 1601, 1602):
            self.poll_at(now, replace(opened, ac_connected=False))
        api.IOPMAssertionCreateWithName.assert_not_called()
        self.lock.assert_not_called()

    def open_dock(self):
        api = self.dock_with_ddc()
        self.idle.lid.closed.return_value = False

        def online(_limit, ids, count):
            ids[:2], count._obj.value = [9, 8], 2
            return 0

        api.CGGetOnlineDisplayList.side_effect = online
        api.CGMainDisplayID.return_value = 9
        api.CGDisplayIsBuiltin.side_effect = lambda entry: entry == 8
        return api

    def test_open_dock_dims_builtin_and_native_lock_wakes(self):
        api = self.open_dock()
        self.poll_docked(replace(self.docked, lid_closed=False))
        api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
        self.poll_at(1602, locked=True)
        self.lock.assert_not_called()
        api.DisplayServicesSetBrightness.assert_called_with(8, 0.625)
        self.assertEqual(api.ddc.call_args, call("wake"))

    def test_running_standby_defers_normal_wake_but_not_stop(self):
        api = self.dock_with_ddc()
        api.ddc_result.side_effect = lambda op: None if op == "standby" else 0
        self.poll_docked()
        job = self.idle.hold.ddc_job[1]
        self.input_at(1602)
        self.poll_at(1602)
        self.assertEqual(api.ddc.call_args, call("standby"))
        with patch.object(tamper_lock.time, "sleep") as sleep:
            self.idle.hold.stop()
        self.assertEqual(api.ddc.call_args, call("wake"))
        job.wait.assert_not_called()
        sleep.assert_not_called()

    def real_mock_lid(self, api, *, closed=True):
        api.IOPSGetTimeRemainingEstimate.return_value = -2.0
        api.CFBooleanGetValue.return_value = closed
        api.IOServiceOpen.return_value = api.IOConnectCallScalarMethod.return_value = 0
        with patch.object(tamper_lock.ctypes.c_uint32, "in_dll", return_value=4):
            self.idle.lid = tamper_lock.LidControl(api, api, dry_run=False)

    def test_second_core_graphics_display_prevents_standby(self):
        api = self.dock_with_ddc()
        self.real_mock_lid(api)

        def online(_limit, ids, count):
            ids[:2], count._obj.value = [9, 10], 2
            return 0

        api.CGGetOnlineDisplayList.side_effect = online
        api.CGDisplayIsBuiltin.return_value = False
        self.poll_docked()
        self.assertNotIn(call("standby"), api.ddc.call_args_list)
        api.IOPMAssertionCreateWithName.assert_not_called()

    def test_failed_display_read_counts_as_a_detach_and_wakes_once_readable(self):
        api = self.dock_with_ddc()
        self.real_mock_lid(api)
        api.CGDisplayIsBuiltin.return_value = False
        self.poll_docked()
        api.ddc.assert_any_call("standby")
        online = api.CGGetOnlineDisplayList.side_effect
        api.CGGetOnlineDisplayList.side_effect = None
        api.CGGetOnlineDisplayList.return_value = -1
        self.poll_at(1602)
        self.lock.assert_called_once()
        api.CGGetOnlineDisplayList.side_effect = online
        self.poll_at(1603, locked=True)
        self.assertEqual(api.ddc.call_args, call("wake"))
        self.assertEqual(api.IOConnectCallScalarMethod.call_args.args[2][0], 1)

    def test_docked_brightness_restores_when_builtin_comes_back_online(self):
        api = self.dock_with_ddc()
        self.real_mock_lid(api, closed=False)

        def online(_limit, ids, count):
            ids[:2] = [9, 8]
            count._obj.value = 1 if api.CFBooleanGetValue.return_value else 2
            return 0

        api.CGGetOnlineDisplayList.side_effect = online
        api.CGDisplayIsBuiltin.side_effect = lambda entry: entry == 8
        brightness = api.DisplayServicesSetBrightness
        brightness.__name__ = "DisplayServicesSetBrightness"
        brightness.side_effect = lambda *_: -1 if api.CFBooleanGetValue.return_value else 0
        opened = replace(self.docked, lid_closed=False)
        self.poll_docked(opened)
        brightness.assert_called_once_with(8, 0.0)
        api.CFBooleanGetValue.return_value = True
        self.poll_at(1602)
        self.lock.assert_not_called()
        self.input_at(1603)
        self.poll_at(1603)
        brightness.assert_called_once_with(8, 0.0)
        api.CFBooleanGetValue.return_value = False
        self.poll_at(1604)
        brightness.assert_called_with(8, 0.625)
        self.assertFalse(self.idle.hold.failed)
        self.poll_at(1903)
        for now in (1904, 1905, 2202, 2203):
            self.poll_at(now, opened)
        self.assertEqual(api.ddc.call_args_list.count(call("standby")), 2)


class DDCTests(unittest.TestCase):
    def test_empty_start_is_quiet_and_marked_start_wakes_and_clears(self):
        with (
            tempfile.TemporaryDirectory() as scratch,
            patch.object(tamper_lock, "external_display_ids", return_value=frozenset({101})),
            patch.object(tamper_lock, "ddc_panel", return_value=True) as panel,
            patch.object(tamper_lock.signal, "alarm"),
        ):
            marker, lock = Path(scratch) / "ddc.lock", Mock()

            def launch(argv, *, pass_fds, **_kwargs):
                ok = tamper_lock.ddc_transfer(argv[-2], pass_fds[0])
                return Mock(**{"poll.return_value": int(not ok)})

            with patch.object(tamper_lock, "DDC_LOCK", marker, create=True), patch("subprocess.Popen", side_effect=launch) as spawn:
                hold = tamper_lock.DisplayHold(dry_run=False, lock=lock)
                hold.poll_ddc(True)
                spawn.assert_not_called()
                marker.write_bytes(b"")
                hold.poll_ddc(True)
                spawn.assert_not_called()
                marker.write_bytes(b"1")
                tamper_lock.DisplayHold(dry_run=True, lock=lock).poll_ddc(True)
                spawn.assert_not_called()
                tamper_lock.DisplayHold(dry_run=False, lock=lock).poll_ddc(True)
                spawn.assert_called_once()
                lock.assert_called_once()
                panel.assert_called_once_with("wake", 101)
                self.assertEqual(marker.read_bytes(), b"")

    def test_standby_reserves_the_bus_before_spawn_and_stop_wake_is_detached(self):
        api = Mock()
        api.bus.__enter__ = Mock(return_value=api.bus)
        api.bus.__exit__ = Mock(return_value=False)
        api.bus.fileno.return_value = 9
        with (
            patch.object(tamper_lock.Path, "open", return_value=api.bus),
            patch.object(tamper_lock.os, "ftruncate", api.write),
            patch.object(tamper_lock.fcntl, "flock", api.flock),
            patch("subprocess.Popen", api.launch),
        ):
            tamper_lock.launch_ddc("standby")
            tamper_lock.launch_ddc("wake")
        calls = [c for c in api.mock_calls if c[0] in ("flock", "write", "launch")]
        self.assertEqual([c[0] for c in calls], ["flock", "write", "launch", "launch"])
        self.assertEqual(calls[0].args, (9, tamper_lock.fcntl.LOCK_EX | tamper_lock.fcntl.LOCK_NB))
        self.assertEqual(calls[1], call.write(9, 1))
        self.assertEqual(calls[2].kwargs["pass_fds"], (9,))
        self.assertTrue(calls[3].kwargs["start_new_session"])
        api.flock.side_effect = BlockingIOError
        api.launch.reset_mock()
        with patch.object(tamper_lock.Path, "open", return_value=api.bus), patch.object(tamper_lock.fcntl, "flock", api.flock):
            self.assertIsNone(tamper_lock.launch_ddc("standby"))
        api.launch.assert_not_called()

    def test_probe_and_standby_retry_until_confirmed_but_never_on_another_input(self):
        api = Mock()
        api.IOAVServiceWriteI2C.return_value = 0

        def read(_av, _address, _data_address, reply, _size):
            code, current, valid = next(replies)
            frame = [0x6E, 0x88, 2, 0, code, 0, 0, 0, current >> 8, current & 0xFF]
            checksum = 0x50
            for byte in frame:
                checksum ^= byte
            reply[:] = [*frame, checksum ^ int(not valid)]
            return 0

        api.IOAVServiceReadI2C.side_effect = read
        with (
            patch.object(tamper_lock, "external_display_ids", return_value=frozenset({102})),
            patch.object(tamper_lock.ctypes, "CDLL", return_value=api),
            patch.object(tamper_lock, "video_wake_lock", return_value=False) as video,
            patch.object(tamper_lock.signal, "alarm"), patch.object(tamper_lock.time, "sleep"),
        ):
            source, power, standby = b"\x01\x60", b"\x01\xd6", b"\x03\xd6\x00\x04"
            for op, power_replies, expected in (
                ("probe", [(0xD6, 1, False)] * 2 + [(0xD6, 1, True)], [power] * 3),
                # The first standby write is lost, and the Dell answers badly while it goes dark.
                ("standby", [(0xD6, 1, True), (0x60, 0x1919, True), (0xD6, 4, False), (0xD6, 4, True)],
                 [standby, power, source, standby, power, power]),
            ):
                replies = iter([(0x60, 0x1919, False)] * 2 + [(0x60, 0x1919, True)] + power_replies)
                api.IOAVServiceWriteI2C.reset_mock()
                self.assertTrue(tamper_lock.ddc_transfer(op, 0))
                frames = [c.args[3][1:-1] for c in api.IOAVServiceWriteI2C.call_args_list]
                self.assertEqual(frames, [source] * 3 + expected)
            replies = iter([(0x60, 0x1918, True)])
            api.IOAVServiceWriteI2C.reset_mock()
            self.assertFalse(tamper_lock.ddc_transfer("standby", 0))
            api.IOAVServiceWriteI2C.assert_called_once()
            video.assert_not_called()

    def test_wake_locks_bus_then_retries_all_discovered_displays(self):
        api = Mock()
        api.external_display_ids.side_effect = (frozenset({101}), frozenset({102, 103}))
        api.ddc_panel.side_effect = (False, True, True)
        with (
            patch.object(tamper_lock, "external_display_ids", api.external_display_ids),
            patch.object(tamper_lock, "ddc_panel", api.ddc_panel),
            patch.object(tamper_lock.fcntl, "flock", api.flock),
            patch.object(tamper_lock.os, "fstat", return_value=Mock(st_size=1)),
            patch.object(tamper_lock.os, "ftruncate", api.clear),
            patch.object(tamper_lock.signal, "alarm", api.alarm),
            patch.object(tamper_lock.time, "sleep", api.sleep),
        ):
            self.assertTrue(tamper_lock.ddc_transfer("wake", 9))
        self.assertEqual(api.mock_calls[:2], [call.alarm(20), call.flock(9, tamper_lock.fcntl.LOCK_EX)])
        self.assertEqual(api.mock_calls[-1], call.clear(9, 0))
        self.assertEqual(api.ddc_panel.call_args_list[0], call("wake", 101))
        self.assertCountEqual(api.ddc_panel.call_args_list[1:], [call("wake", 102), call("wake", 103)])


class HIDTests(unittest.TestCase):
    def setUp(self):
        self.api = self.enterContext(patch.object(tamper_lock.ctypes, "CDLL")).return_value
        self.mode = self.enterContext(patch.object(tamper_lock.ctypes.c_void_p, "in_dll")).return_value
        self.enterContext(patch.object(tamper_lock.ctypes.c_uint32, "in_dll", return_value=4))
        self.console = self.enterContext(patch.object(tamper_lock, "read_screen_locked", return_value=False))
        self.enterContext(patch.object(tamper_lock, "read_hardware_state", side_effect=AssertionError("unstubbed probe")))
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=1000))
        self.lock = self.enterContext(patch.object(tamper_lock, "lock_screen"))
        self.api.IOHIDCheckAccess.return_value = self.api.IOHIDManagerOpen.return_value = 0
        self.api.CFRunLoopRunInMode.return_value = 1  # Prevent a hang if a failed open still enters the loop.
        self.api.CGEventTapCreate.return_value = 2
        self.api.CFMachPortCreateRunLoopSource.return_value = 3
        self.api.IOPSGetTimeRemainingEstimate.return_value = -2.0
        self.api.IOServiceOpen.return_value = self.api.IOConnectCallScalarMethod.return_value = 0
        self.api.IOConnectCallScalarMethod.__name__ = "IOConnectCallScalarMethod"
        self.api.CFBooleanGetValue.return_value = False
        self.api.CGGetOnlineDisplayList.side_effect = self.online_displays
        self.api.CGDisplayIsBuiltin.return_value = True
        mock_panel(self, self.api)
        self.enterContext(patch.object(tamper_lock.time, "sleep"))

    @staticmethod
    def online_displays(_limit, displays, count):
        displays[0], count._obj.value = 8, 1
        return 0

    def run_monitor(self, *, dry_run=False):
        tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=dry_run))

    def lid_commands(self):
        return [(entry.args[1], entry.args[2][0]) for entry in self.api.IOConnectCallScalarMethod.call_args_list]

    def stop_monitor(self, *ticks, dry_run=False):
        steps = iter((*ticks, 1))

        def tick(*_args):
            step = next(steps)
            return step() if callable(step) else step

        self.api.CFRunLoopRunInMode.side_effect = tick
        with self.assertLogs(level="INFO") as log:
            self.run_monitor(dry_run=dry_run)
        return "\n".join(log.output)

    def test_close_and_open_on_ac(self):
        mock_hold_apis(self.api)
        self.api.attach_mock(self.lock, "lock_screen")
        self.api.CFBooleanGetValue.side_effect = then_repeat(False, True, False)

        def on_open():
            self.lock.assert_called_once_with()
            self.api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
            return 3

        with patch("subprocess.check_output", return_value=b'named: "Video Wake Lock"') as pmset:
            self.stop_monitor(3, 3, on_open)
        self.assertEqual(self.lid_commands(), [(12, 1)] * 4 + [(12, 0)])  # Also reasserts after a wake.
        self.assertEqual([entry for entry in self.api.method_calls if entry[0] in (
            "DisplayServicesSetBrightness", "lock_screen", "IOPMAssertionRelease",
        )], [call.DisplayServicesSetBrightness(8, 0.0), call.lock_screen(),
             call.DisplayServicesSetBrightness(8, 0.625), call.IOPMAssertionRelease(42)])
        pmset.assert_not_called()

    def test_unplug_locks_before_allowing_sleep_only_if_closed_and_unlocked(self):
        mock_hold_apis(self.api)
        for closed, locked, builtin in ((True, False, True), (True, False, False), (True, True, True), (False, False, True)):
            with self.subTest(closed=closed, locked=locked, builtin=builtin):
                self.api.reset_mock()
                self.lock.reset_mock()
                self.console.return_value = locked
                self.api.CGDisplayIsBuiltin.return_value = builtin
                self.api.CFBooleanGetValue.return_value = closed
                self.api.IOPSGetTimeRemainingEstimate.side_effect = then_repeat(-2.0, -1.0, 42.0)
                self.lock.side_effect = lambda: self.assertEqual(self.lid_commands(), [(12, 1)])

                def on_battery():
                    self.assertEqual(self.lid_commands(), [(12, 1), (12, 0)])
                    return 3

                self.stop_monitor(3, on_battery)
                self.assertEqual(self.lid_commands(), [(12, 1), (12, 0)])
                self.assertEqual(self.lock.call_count, int(closed and not locked))

    def test_first_check_on_battery_clears_setting_once(self):
        self.api.IOPSGetTimeRemainingEstimate.return_value = 60.0
        self.stop_monitor(3)
        self.assertEqual(self.lid_commands(), [(12, 0)])
        self.lock.assert_not_called()

    def test_restart_on_battery_with_lid_closed_locks_before_allowing_sleep(self):
        self.api.CFBooleanGetValue.return_value = True  # A killed guard left the setting on, then AC was lost.
        self.api.IOPSGetTimeRemainingEstimate.return_value = 60.0
        self.lock.side_effect = lambda: self.assertEqual(self.lid_commands(), [])
        self.stop_monitor(3)
        self.assertEqual(self.lid_commands(), [(12, 0)])
        self.lock.assert_called_once_with()

    def test_unreadable_console_uses_the_last_known_lock_state(self):
        for last, change in ((False, "unplug"), (False, "open"), (True, "unplug"), (True, "open")):
            with self.subTest(last=last, change=change):
                self.lock.reset_mock()
                self.console.side_effect = then_repeat(last, None)
                self.api.CFBooleanGetValue.side_effect = then_repeat(True, change == "unplug")
                self.api.IOPSGetTimeRemainingEstimate.side_effect = then_repeat(-2.0, 60.0 if change == "unplug" else -2.0)
                self.stop_monitor(3)
                self.assertEqual(self.lock.call_count, int(not last))

    def test_stop_locks_a_closed_unlocked_session_before_allowing_sleep(self):
        mock_hold_apis(self.api)
        self.api.CFBooleanGetValue.return_value = True
        for locked in (False, True):
            with self.subTest(locked=locked):
                self.api.IOConnectCallScalarMethod.reset_mock()
                self.lock.reset_mock()
                self.console.return_value = locked
                self.lock.side_effect = lambda: self.assertEqual(self.lid_commands(), [(12, 1)])
                self.stop_monitor()
                self.assertEqual(self.lid_commands(), [(12, 1), (12, 0)])
                self.assertEqual(self.lock.call_count, int(not locked))

    def test_stop_or_restart_locks_before_waking_a_dark_dell(self):
        self.api.attach_mock(self.lock, "lock_screen")
        self.api.CGDisplayIsBuiltin.return_value = False
        wake, lock = call.ddc("wake"), call.lock_screen()
        for owed, console, access, expected in (
            (b"1", False, 0, [lock, wake]),  # The Dell went dark under a killed guard.
            (b"1", False, 1, [lock, wake]),
            (b"1", None, 0, [lock, wake]),
            (b"1", True, 0, [wake]),
            (b"22", False, 0, [wake]),  # Locked since, so an unlocked session belongs to a returned user.
        ):
            with self.subTest(owed=owed, console=console, access=access):
                self.api.reset_mock()
                self.api.IOHIDCheckAccess.return_value = access
                self.console.return_value = console
                tamper_lock.DDC_LOCK.write_bytes(owed)
                self.stop_monitor(3)
                self.assertEqual([c for c in self.api.mock_calls if c in (lock, wake)], expected)
        self.api.reset_mock()
        self.stop_monitor(lambda: tamper_lock.DDC_LOCK.write_bytes(b"1"))  # Stopped while dark.
        self.assertEqual([c for c in self.api.mock_calls if c in (lock, wake)], [lock, wake])

    def test_docked_return_to_ac_prevents_lid_sleep_and_stop_keeps_it(self):
        self.api.CGDisplayIsBuiltin.return_value = False
        self.api.CFBooleanGetValue.side_effect = then_repeat(False, True)
        self.api.IOPSGetTimeRemainingEstimate.side_effect = then_repeat(60.0, -2.0)
        self.stop_monitor(3)
        self.assertEqual(self.lid_commands(), [(12, 0), (12, 1)])  # powerd does not know that we cleared it.
        self.lock.assert_not_called()

    def test_failed_refresh_right_after_closing_locks_before_allowing_sleep(self):
        self.api.CFBooleanGetValue.side_effect = then_repeat(False, True)
        self.api.IOConnectCallScalarMethod.side_effect = (0, -1, 0)
        self.lock.side_effect = lambda: self.assertEqual(self.lid_commands(), [(12, 1)] * 2)
        self.stop_monitor(3, 3)
        self.assertEqual(self.lid_commands(), [(12, 1), (12, 1), (12, 0)])
        self.lock.assert_called_once_with()

    def test_restart_without_input_monitoring_clears_a_leftover_setting(self):
        for failure, closed, docked in itertools.product(("access", "manager", "tap"), (True, False), (True, False)):
            with self.subTest(failure=failure, closed=closed, docked=docked):
                self.api.reset_mock()
                self.lock.reset_mock()
                self.api.CFBooleanGetValue.return_value = closed
                self.api.CGDisplayIsBuiltin.return_value = not docked
                self.api.IOHIDCheckAccess.return_value = int(failure == "access")
                self.api.IOHIDManagerOpen.return_value = int(failure == "manager")
                self.api.CGEventTapCreate.return_value = None if failure == "tap" else 2
                self.lock.side_effect = lambda: self.assertEqual(self.lid_commands(), [])
                self.stop_monitor(3)
                self.assertEqual(self.lid_commands(), [] if docked else [(12, 0)])
                self.assertEqual(self.lock.call_count, int(closed and not docked))

    def test_quick_close_and_open_on_battery_does_not_lock(self):
        self.api.IOPSGetTimeRemainingEstimate.return_value = 60.0
        self.api.CFBooleanGetValue.side_effect = then_repeat(False, True, False)
        self.stop_monitor(3, 3)
        self.lock.assert_not_called()

    def check_hardware_flow(self, initial, *steps):
        def advance(now, state, locks, returning=None):
            nonlocal current
            self.assertEqual(self.lock.call_count, locks, f"before check at {now}")
            if returning is not None:
                pending.state = returning
            current = state
            self.clock.return_value = now
            self.console.return_value = state.screen_locked
            self.api.CFBooleanGetValue.return_value = state.lid_closed
            self.api.CGDisplayIsBuiltin.return_value = not state.external_displays
            self.api.IOPSGetTimeRemainingEstimate.return_value = -2.0 if state.ac_connected else 60.0
            return 3

        def completed(started):
            nonlocal pending
            pending = PhysicalIdleTests.manual_sample(started)
            pending.state = current
            pending.is_alive.return_value = False
            return pending

        current, pending = initial, None
        advance(1000, initial, 0)
        mock_hold_apis(self.api)
        with patch.object(tamper_lock, "HardwareSample", side_effect=completed), patch(
            "subprocess.check_output", return_value=b"",
        ):
            return self.stop_monitor(*(lambda step=step: advance(*step) for step in steps))

    def test_idle_hardware_changes_lock_once(self):
        docked, undocked, opened = PhysicalIdleTests.docked, PhysicalIdleTests.undocked, PhysicalIdleTests.open_on_ac
        for before, after, immediate, reason in (
            (docked, replace(docked, lid_closed=False), False, "lid opened"),
            (undocked, opened, True, "lid opened"),
            (opened, replace(opened, ac_connected=False), False, "AC power disconnected"),
        ):
            with self.subTest(before=before, immediate=immediate, reason=reason):
                self.api.reset_mock()
                self.lock.reset_mock()
                log = self.check_hardware_flow(
                    before, (1598, before, 0), (1599, before, 0), (1600, after, 0, after if immediate else None),
                    (1601, after, int(immediate)), (1602, after, 1), (1603, after, 1),
                )
                self.assertIn(f"Locking: {reason}", log)
                self.lock.assert_called_once_with()
                if not after.ac_connected:
                    self.assertEqual(self.lid_commands(), [(12, 1)] * 3 + [(12, 0)])

    def test_open_after_authenticating_retires_pending_idle_sample(self):
        closed, opened = PhysicalIdleTests.undocked, PhysicalIdleTests.open_on_ac
        self.check_hardware_flow(
            closed, (1598, closed, 0), (1599, closed, 0),
            (1600, replace(closed, screen_locked=True), 0, opened), (1601, opened, 0), (1602, opened, 0),
        )
        self.lock.assert_not_called()

    def test_open_after_unplug_lock_does_not_relock(self):
        closed = PhysicalIdleTests.undocked
        battery = replace(closed, ac_connected=False)
        # The user may unlock before the next poll can observe the guard's lock.
        self.check_hardware_flow(closed, (1001, battery, 0), (1002, replace(battery, lid_closed=False), 1))
        self.lock.assert_called_once_with()

    def test_docked_with_recent_input_does_not_hold_or_lock_on_open(self):
        closed = PhysicalIdleTests.docked
        for displays in (closed.external_displays, frozenset()):
            with self.subTest(external_on_open=bool(displays)):
                self.api.reset_mock()
                self.check_hardware_flow(closed, (1001, replace(closed, lid_closed=False, external_displays=displays), 0))
                self.assertEqual(self.lid_commands(), [(12, 1)] * 2 + ([] if displays else [(12, 0)]))
                self.api.IOPMAssertionCreateWithName.assert_not_called()
                self.lock.assert_not_called()

    def test_unreadable_lid_keeps_closed_state_until_the_hold_times_out(self):
        mock_hold_apis(self.api)
        self.api.IORegistryEntryCreateCFProperty.side_effect = then_repeat(7, None, None, 7)
        self.api.CFBooleanGetValue.side_effect = then_repeat(True, False)

        def after_missing_read(now, releases):
            self.lock.assert_not_called()
            self.api.DisplayServicesSetBrightness.assert_any_call(8, 0.0)
            self.assertEqual(self.api.IOPMAssertionRelease.call_count, releases)
            self.clock.return_value = now
            return 3

        self.stop_monitor(3, lambda: after_missing_read(1011, 0), lambda: after_missing_read(1011, 1))
        self.lock.assert_called_once_with()

    def test_unplug_locks_then_ends_hold_then_allows_sleep(self):
        mock_hold_apis(self.api)
        self.api.attach_mock(self.lock, "lock_screen")
        self.api.CFBooleanGetValue.return_value = True
        for readable, locked in itertools.product((True, False), (True, False)):
            with self.subTest(readable=readable, locked=locked):
                self.api.reset_mock()
                self.console.side_effect = then_repeat(False, locked)
                self.api.IORegistryEntryCreateCFProperty.side_effect = then_repeat(7, 7 if readable else None)
                self.api.IOPSGetTimeRemainingEstimate.side_effect = then_repeat(-2.0, 60.0)
                self.stop_monitor(3)
                order = [entry[0] for entry in self.api.method_calls if entry[0] in (
                    "lock_screen", "DisplayServicesSetBrightness", "IOPMAssertionRelease", "IOConnectCallScalarMethod",
                )]
                self.assertEqual(order, [
                    "DisplayServicesSetBrightness", "IOConnectCallScalarMethod", *([] if locked else ["lock_screen"]),
                    "DisplayServicesSetBrightness", "IOPMAssertionRelease", "IOConnectCallScalarMethod",
                ])
                self.assertEqual(self.lid_commands(), [(12, 1), (12, 0)])

    def test_failed_lid_clear_is_retried_once_in_cleanup(self):
        self.api.IOPSGetTimeRemainingEstimate.side_effect = then_repeat(-2.0, 60.0)
        self.api.IOConnectCallScalarMethod.side_effect = (0, -1, 0)
        self.assertEqual(self.stop_monitor(3, 3).count("Lid sleep control unavailable:"), 1)
        self.assertEqual(self.lid_commands(), [(12, 1), (12, 0), (12, 0)])

    def test_lid_api_failure_warns_once_and_falls_back(self):
        self.api.CFBooleanGetValue.return_value = True
        mock_hold_apis(self.api)

        def resume(*_args):
            self.clock.return_value = 1600
            self.emit(7)
            raise KeyboardInterrupt

        for missing_symbol in (False, True):
            with self.subTest(missing_symbol=missing_symbol):
                self.api.reset_mock()
                self.lock.reset_mock()
                self.clock.return_value = 1000
                self.api.IOConnectCallScalarMethod.side_effect = (0, -1, 0)
                tamper_lock.ctypes.c_uint32.in_dll.side_effect = ValueError("mach_task_self_") if missing_symbol else None
                ticks = iter((lambda: 3, lambda: 3, resume))
                self.api.CFRunLoopRunInMode.side_effect = lambda *_: next(ticks)()
                with self.assertLogs(level="WARNING") as log, self.assertRaises(KeyboardInterrupt):
                    self.run_monitor()
                self.assertEqual(len(log.output), 1)
                self.assertEqual(self.lid_commands(), [] if missing_symbol else [(12, 1), (12, 1), (12, 0)])
                self.assertEqual(self.api.IOPMAssertionRelease.call_count, int(not missing_symbol))
                # Losing control while closed locks before the Mac may sleep; the later input locks in both cases.
                self.assertEqual(self.lock.call_count, 1 if missing_symbol else 2)

    def test_failed_lid_control_leaves_open_lid_hold_running(self):
        opened = PhysicalIdleTests.open_on_ac
        self.api.IOConnectCallScalarMethod.side_effect = (0, 0, 0, -1, 0)
        log = self.check_hardware_flow(opened, (1598, opened, 0), (1599, opened, 0), (1600, opened, 0))
        self.assertEqual(log.count("Lid sleep control unavailable:"), 1)
        self.assertEqual(self.lid_commands(), [(12, 1)] * 4 + [(12, 0)])
        self.assertEqual(self.api.DisplayServicesSetBrightness.call_args_list, [call(8, 0.0), call(8, 0.625)])

    def test_failed_closed_hold_does_not_clear_lid_override(self):
        self.api.CFBooleanGetValue.return_value = True
        mock_hold_apis(self.api)
        self.api.IOPMAssertionCreateWithName.side_effect = None
        self.api.IOPMAssertionCreateWithName.return_value = -1
        self.api.CFRunLoopRunInMode.side_effect = (3, 3, KeyboardInterrupt)
        with self.assertLogs(level="WARNING") as log, self.assertRaises(KeyboardInterrupt):
            self.run_monitor()
        self.assertEqual(len(log.output), 1)
        self.assertEqual(self.lid_commands(), [(12, 1)] * 3 + [(12, 0)])

    def test_dry_run_only_logs_closed_hold_and_open_lock(self):
        self.api.CFBooleanGetValue.side_effect = then_repeat(True, False)
        log = self.stop_monitor(3, dry_run=True)
        self.assertIn("Would prevent lid sleep", log)
        self.assertIn("Would hold off auto-lock", log)
        self.assertIn("Would lock: lid opened", log)
        self.assertEqual(self.lid_commands(), [])
        self.api.IOServiceOpen.assert_not_called()
        self.api.IOPMAssertionCreateWithName.assert_not_called()
        self.api.DisplayServicesSetBrightness.assert_not_called()
        self.lock.assert_not_called()

    def test_sigterm_while_dark_cleans_up_and_exits_nonzero(self):
        mock_hold_apis(self.api)
        self.enterContext(patch("subprocess.check_output", return_value=b""))
        original = signal.getsignal(signal.SIGTERM)
        self.lock.side_effect = lambda: signal.raise_signal(signal.SIGTERM)

        def tick(_mode, seconds, _return_after_source):
            self.assertEqual(seconds, 1.0)
            self.clock.return_value = max(1599, self.clock.return_value + 1)
            if self.clock.return_value == 1601:
                self.api.DisplayServicesSetBrightness.assert_called_once_with(8, 0.0)
                self.assertTrue(callable(signal.getsignal(signal.SIGTERM)))
                self.emit(7)  # Deliver SIGTERM from inside the ctypes HID callback.
                self.api.IOPMAssertionRelease.assert_not_called()  # The handler only sets the flag.
            self.assertLessEqual(self.clock.return_value, 1601)
            return 3

        self.api.CFRunLoopRunInMode.side_effect = tick
        with patch.object(tamper_lock, "HardwareSample") as sample, self.assertRaises(SystemExit) as exit_:
            sample.return_value.configure_mock(state=PhysicalIdleTests.open_on_ac, outdated=False, started=1599)
            sample.return_value.is_alive.return_value = False
            self.run_monitor()
        self.assertNotEqual(exit_.exception.code, 0)
        self.assertIs(signal.getsignal(signal.SIGTERM), original)
        self.api.DisplayServicesSetBrightness.assert_called_with(8, 0.625)
        self.api.IOPMAssertionRelease.assert_called_once_with(42)
        self.assertEqual(self.lid_commands(), [(12, 1)] * 3 + [(12, 0)])

    def observe(self, activity):
        def run_loop(*_args):
            activity()
            raise KeyboardInterrupt

        self.api.CFRunLoopRunInMode.side_effect = run_loop
        with self.assertRaises(KeyboardInterrupt):
            self.run_monitor()

    def emit(self, page, usage=None, relative=False, amount=1, *, result=0):
        self.api.IOHIDElementGetUsagePage.return_value = page
        self.api.IOHIDElementGetUsage.return_value = usage
        self.api.IOHIDElementIsRelative.return_value = relative
        self.api.IOHIDValueGetIntegerValue.return_value = amount
        callback = self.api.IOHIDManagerRegisterInputValueCallback.call_args.args[1]
        callback(None, result, None, 1)

    def emit_pointer(self, kind, *, pid=0, state=1, user_data=0, dx=0, dy=0):
        fields = {4: dx, 5: dy, 41: pid, 42: user_data, 45: state}
        self.api.CGEventGetIntegerValueField.side_effect = lambda _event, field: fields[field]
        args = self.api.CGEventTapCreate.call_args
        self.assertIsNotNone(args, "CGEventTapCreate was not called")
        args.args[4](None, kind, 1, None)

    def test_callbacks_stay_alive_during_the_run_loop(self):
        callbacks = {}

        def register_hid(_manager, callback, _context):
            callbacks["HID"] = weakref.ref(callback)

        def create_tap(_location, _placement, _options, _mask, callback, _context):
            callbacks["pointer"] = weakref.ref(callback)
            return 2

        def check_callbacks():
            gc.collect()
            self.assertEqual(callbacks.keys(), {"HID", "pointer"})
            for source, ref in callbacks.items():
                self.assertIsNotNone(ref(), f"{source} callback was collected")

        # Mock call histories would keep the callbacks alive on their own.
        self.api.IOHIDManagerRegisterInputValueCallback = register_hid
        self.api.CGEventTapCreate = create_tap
        self.observe(check_callbacks)

    def test_slow_sample_does_not_block_input_or_act_after_stop(self):
        entered, release = threading.Event(), threading.Event()
        worker = None

        def read():
            nonlocal worker
            worker = threading.current_thread()
            entered.set()
            release.wait(timeout=5)
            return PhysicalIdleTests.undocked

        def arm():
            self.clock.return_value = 1600
            return 3

        def input_while_reading():
            self.assertTrue(entered.wait(timeout=5))
            self.emit(7)
            self.lock.assert_called_once_with()
            self.clock.return_value = 2200  # Eligible again, but the former read still occupies the slot.
            return 3

        ticks = iter((arm, input_while_reading, lambda: 1))
        self.api.CFRunLoopRunInMode.side_effect = lambda *_: next(ticks)()
        try:
            with (
                patch.object(tamper_lock, "HardwareSample", wraps=tamper_lock.HardwareSample) as samples,
                patch.object(tamper_lock, "read_hardware_state", side_effect=read),
                self.assertLogs(level="WARNING"),
            ):
                self.run_monitor()
            samples.assert_called_once()
            self.api.IOHIDManagerClose.assert_called_once()
            self.assertTrue(worker.is_alive())  # Stop did not wait on the reader.
        finally:
            release.set()
            if worker is not None:
                worker.join(timeout=5)
        self.assertFalse(worker.is_alive())
        self.lock.assert_called_once_with()

    def test_no_input_monitoring_access_never_opens_manager(self):
        self.api.IOHIDCheckAccess.return_value = 1
        with self.assertLogs(level="WARNING") as log:
            self.run_monitor()
        self.assertEqual(len(log.output), 1)
        self.assertIn("Input Monitoring", log.output[0])
        self.api.IOHIDCheckAccess.assert_called_once_with(1)
        self.api.IOHIDManagerOpen.assert_not_called()
        self.api.IOHIDRequestAccess.assert_not_called()

    def test_failed_open_warns_once_and_does_not_monitor(self):
        self.api.IOHIDManagerOpen.return_value = -536870203  # Signed kIOReturnExclusiveAccess (0xE00002C5).
        with self.assertLogs(level="WARNING") as log:
            self.run_monitor()
        self.assertEqual(len(log.output), 1)
        self.assertIn("could not open physical HID devices (0xe00002c5)", log.output[0])
        self.lock.assert_not_called()
        self.api.CFRunLoopRunInMode.assert_not_called()

    def test_matches_only_physical_keyboards_and_mice_without_seizing(self):
        self.observe(lambda: None)
        api = self.api
        api.IOHIDManagerOpen.assert_called_once_with(api.IOHIDManagerCreate.return_value, 0)
        api.IOHIDManagerSetDeviceMatchingMultiple.assert_called_once_with(
            api.IOHIDManagerCreate.return_value, api.CFPropertyListCreateWithData.return_value,
        )
        matches = plistlib.loads(api.CFDataCreate.call_args.args[1])
        self.assertCountEqual(matches, [
            {"DeviceUsagePage": 1, "DeviceUsage": usage, "Transport": transport}
            for usage in (2, 6) for transport in (
                "USB", "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy", "FIFO", "SPI",
            )
        ])

    def test_incidental_input_does_not_reset_idle(self):
        def activity():
            self.clock.return_value = 1599
            for event in (
                (1, 0x30, False, 40), (1, 0x32, True, 40), (12, None, False, 1),
                (12, 0x01, True, 1), (0xFF00, None, False, 1), (1, 0x31, True, 0),
                (7, None, False, 0), (9, None, False, 0),
            ):
                self.emit(*event)
            self.emit(7, result=1)
            self.lock.assert_not_called()
            self.clock.return_value = 1600
            self.emit(7)

        self.observe(activity)
        self.lock.assert_called_once_with()

    def test_each_physical_press_motion_and_scroll_locks_at_threshold(self):
        for page, axis in ((7, None), (9, None), (1, 0x30), (1, 0x31), (1, 0x38), (12, 0x238)):
            with self.subTest(page=page, axis=axis):
                self.clock.return_value = 1000
                self.lock.reset_mock()
                self.api.IOHIDElementGetUsage.reset_mock()

                def resume():
                    self.clock.return_value = 1600
                    self.emit(page, axis, relative=axis is not None, amount=1 if axis is None else -1)

                self.observe(resume)
                self.lock.assert_called_once_with()
                if axis is None:
                    self.api.IOHIDElementGetUsage.assert_not_called()

    def test_each_physical_pointer_event_locks_at_threshold(self):
        for kind, dx, dy in ((1, 0, 0), (3, 0, 0), (5, -1, 0), (5, 0, 1), (6, 0, 0), (22, 0, 0), (29, 0, 0)):
            with self.subTest(kind=kind, dx=dx, dy=dy):
                self.clock.return_value = 1000
                self.lock.reset_mock()

                def resume():
                    self.clock.return_value = 1600
                    self.emit_pointer(kind, dx=dx, dy=dy)

                self.observe(resume)
                self.lock.assert_called_once_with()

    def test_trackpad_activity_prevents_false_lock_on_keyboard_input(self):
        def activity():
            self.clock.return_value = 1599
            self.emit_pointer(22)
            self.clock.return_value = 1600
            self.emit(7)

        self.observe(activity)
        self.lock.assert_not_called()

    def test_synthetic_events_and_zero_delta_moves_neither_lock_nor_reset_idle(self):
        def activity():
            for now in (1599, 1600):
                self.clock.return_value = now
                self.emit_pointer(1, pid=123)
                self.emit_pointer(22, state=0)
                self.emit_pointer(29, user_data=42)  # MindRoom desktop control stamps events.
                self.emit_pointer(5)
                self.lock.assert_not_called()
            self.emit(7)

        self.observe(activity)
        self.lock.assert_called_once_with()

    def test_disabled_notices_reenable_tap_without_counting_as_input(self):
        def activity():
            for now, kind in ((1599, 0xFFFFFFFE), (1600, 0xFFFFFFFF)):
                self.clock.return_value = now
                self.emit_pointer(kind)
                self.api.CGEventTapEnable.assert_called_once_with(2, True)
                self.api.CGEventTapEnable.reset_mock()
                self.lock.assert_not_called()
            self.emit(7)

        self.observe(activity)
        self.lock.assert_called_once_with()

    def test_failed_event_tap_warns_once_disables_hold_and_keyboard_still_locks(self):
        self.api.CGEventTapCreate.return_value = None
        mock_hold_apis(self.api)

        def completed_sample(started):
            sample = PhysicalIdleTests.manual_sample(started)
            sample.state = PhysicalIdleTests.open_on_ac
            sample.is_alive.return_value = False
            return sample

        def tick(*_args):
            self.clock.return_value = max(1599, self.clock.return_value + 1)
            if self.clock.return_value == 1602:
                self.emit(7)
                raise KeyboardInterrupt
            return 3

        self.api.CFRunLoopRunInMode.side_effect = tick
        with (
            patch("subprocess.check_output", return_value=b"") as pmset,
            patch.object(tamper_lock, "HardwareSample", side_effect=completed_sample) as samples,
            self.assertLogs(level="WARNING") as log,
            self.assertRaises(KeyboardInterrupt),
        ):
            self.run_monitor()
        self.assertEqual(len(log.output), 1)
        self.assertIn("event tap", log.output[0])
        self.api.IOPMAssertionCreateWithName.assert_not_called()
        self.api.DisplayServicesGetBrightness.assert_not_called()
        self.api.DisplayServicesSetBrightness.assert_not_called()
        self.assertEqual(self.lid_commands(), [(12, 0)])
        self.assertEqual(samples.call_args_list, [call(1600), call(1601)])
        pmset.assert_not_called()
        self.lock.assert_called_once_with()

    def test_partial_tap_is_cleaned_up_before_the_run_loop(self):
        self.api.CFMachPortCreateRunLoopSource.return_value = None

        def check_cleanup():
            cleanup = [
                entry for entry in self.api.method_calls if entry[0] in ("CFMachPortInvalidate", "CFRelease")
            ]
            self.assertEqual(cleanup, [call.CFMachPortInvalidate(2), call.CFRelease(2)])

        with self.assertLogs(level="WARNING"):
            self.observe(check_cleanup)

    def test_event_tap_is_listen_only_and_excludes_keyboards(self):
        self.observe(lambda: None)
        api = self.api
        api.CGEventTapCreate.assert_called_once()
        location, placement, options, mask, _, context = api.CGEventTapCreate.call_args.args
        self.assertEqual((location, placement, options, context), (0, 0, 1, None))
        self.assertEqual([kind for kind in range(64) if mask & (1 << kind)], [1, 3, 5, 6, 22, 29])
        api.CFMachPortCreateRunLoopSource.assert_called_once_with(None, 2, 0)
        api.CFRunLoopAddSource.assert_called_once_with(api.CFRunLoopGetCurrent.return_value, 3, self.mode)
        api.CFMachPortInvalidate.assert_called_once_with(2)
        api.CFRelease.assert_any_call(2)
        api.CFRelease.assert_any_call(3)


@unittest.skipUnless(
    sys.platform == "darwin" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted",
    "changes power settings, so only on a disposable GitHub Mac",
)
class RealAPITests(unittest.TestCase):
    def test_lid_control_and_hold(self):
        lid = tamper_lock.LidControl(
            *map(tamper_lock.ctypes.CDLL, (tamper_lock.IOKIT, tamper_lock.CORE_FOUNDATION)), dry_run=False,
        )
        print("closed", lid.closed(), "on AC", lid.on_ac(), "docked", lid.external_count())
        self.addCleanup(lid.set_awake, False)
        lid.set_awake(True)  # Raises if macOS refuses.
        hold = tamper_lock.DisplayHold(dry_run=False, lock=Mock())
        self.addCleanup(hold.release)
        hold.poll(1000, confirmed=True, dim_due=False)
        self.assertIn(b"Physical idle lock", subprocess.check_output(("/usr/bin/pmset", "-g", "assertions")))
        hold.release()
        self.assertFalse(hold.failed)
        self.assertNotIn(b"Physical idle lock", subprocess.check_output(("/usr/bin/pmset", "-g", "assertions")))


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
