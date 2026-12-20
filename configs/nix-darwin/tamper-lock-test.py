import importlib.util
import plistlib
import subprocess
import sys
import threading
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


class HIDTests(unittest.TestCase):
    docked = tamper_lock.HardwareState(False, True, True, external_displays=frozenset({101}))
    undocked = replace(docked, external_displays=frozenset())

    def setUp(self):
        self.api = self.enterContext(patch.object(tamper_lock.ctypes, "CDLL")).return_value
        self.enterContext(patch.object(tamper_lock.ctypes.c_void_p, "in_dll"))
        self.console = self.enterContext(patch.object(tamper_lock, "read_screen_locked", return_value=False))
        self.enterContext(patch.object(tamper_lock, "read_hardware_state", side_effect=AssertionError("unstubbed probe")))
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=1000))
        self.lock = self.enterContext(patch.object(tamper_lock, "lock_screen"))
        self.api.IOHIDCheckAccess.return_value = self.api.IOHIDManagerOpen.return_value = 0
        self.api.CFRunLoopRunInMode.return_value = 1  # Prevent a hang if a failed open still enters the loop.

    def run_monitor(self):
        tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=False))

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

    def hardware_flow(self, flow, read, *, dry_run=False):
        workers = []
        start = threading.Thread.start

        def track(worker):
            workers.append(worker)
            start(worker)

        steps = flow(workers)
        self.api.CFRunLoopRunInMode.side_effect = lambda *_: next(steps, 1)
        with (
            patch.object(threading.Thread, "start", track),
            patch.object(tamper_lock, "read_hardware_state", side_effect=read),
        ):
            tamper_lock.run_physical_idle(tamper_lock.PhysicalIdle(600, dry_run=dry_run))
        return workers

    def finish_sample(self, workers, count):
        self.assertEqual(len(workers), count)
        workers[-1].join(timeout=5)
        self.assertFalse(workers[-1].is_alive())

    def test_hardware_return_requires_fresh_unlocked_idle(self):
        def flow(workers):
            for now in (1599, 1600):
                self.assertFalse(workers)
                self.clock.return_value = now
                yield 3
            for count, now in ((1, 1601), (2, 1602), (3, 1605)):
                self.finish_sample(workers, count)
                self.lock.assert_not_called()  # Already docked, including when the lid probe recovers.
                self.clock.return_value = now
                yield 3
            self.finish_sample(workers, 4)  # The delayed detachment did not trigger a lock.
            for locked, now in ((None, 1606), (True, 1700), (False, 2000), (False, 2599), (False, 2600)):
                self.assertEqual(len(workers), 4)
                self.lock.assert_not_called()
                self.console.return_value, self.clock.return_value = locked, now
                yield 3
            for count in (5, 6, 7):
                self.finish_sample(workers, count)
                self.lock.assert_not_called()  # Fresh baseline; an unreadable display probe is not removal.
                self.clock.return_value += 1
                yield 3
            self.emit(7)

        for dry_run in (False, True):
            with self.subTest(dry_run=dry_run):
                self.clock.return_value = 1000
                self.lock.reset_mock()
                before, after = (self.undocked, self.docked) if dry_run else (self.docked, self.undocked)
                samples = iter((
                    replace(self.docked, lid_closed=None), self.docked, self.undocked, self.undocked,
                    before, replace(before, external_displays=None), after,
                ))
                with self.assertLogs(level="INFO") as log:
                    self.hardware_flow(flow, lambda: next(samples), dry_run=dry_run)
                action = "Would lock: external display attached" if dry_run else "Locking: external display detached"
                self.assertEqual([record.getMessage() for record in log.records if record.levelname == "INFO"], [action])
                self.assertEqual(self.lock.call_count, int(not dry_run))

    def test_slow_sample_does_not_block_input_or_act_after_stop(self):
        gate = threading.Event()
        samples = iter((self.docked, self.undocked, self.docked, self.undocked))

        def read():
            sample = next(samples)
            if sample == self.undocked:
                gate.wait(timeout=5)
            return sample

        def flow(workers):
            self.clock.return_value = 1600
            yield 3
            self.finish_sample(workers, 1)
            self.clock.return_value = 1601
            yield 3
            self.emit(7)
            self.lock.assert_called_once_with()
            self.clock.return_value = 2201
            yield 3
            gate.set()
            self.finish_sample(workers, 2)
            gate.clear()
            self.clock.return_value = 2202
            yield 3
            self.finish_sample(workers, 3)
            self.clock.return_value = 2203
            yield 3

        try:
            with self.assertLogs(level="WARNING"):
                workers = self.hardware_flow(flow, read)
            self.api.IOHIDManagerClose.assert_called_once()
            self.assertEqual(len(workers), 4)
            self.assertTrue(workers[-1].is_alive())  # Stop did not wait on the reader.
        finally:
            gate.set()
        self.finish_sample(workers, 4)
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
        self.console.assert_not_called()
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
