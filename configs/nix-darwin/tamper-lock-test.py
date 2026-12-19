import importlib.util
import json
import plistlib
import signal
import subprocess
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from threading import Event
from typing import ClassVar
from unittest.mock import Mock, patch
from uuid import UUID

SPEC = importlib.util.spec_from_file_location("tamper_lock", Path(__file__).with_name("tamper-lock.py"))
assert SPEC and SPEC.loader
tamper_lock = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = tamper_lock
SPEC.loader.exec_module(tamper_lock)


def fake_hid(case):
    api = case.enterContext(patch.object(tamper_lock.ctypes, "CDLL")).return_value
    case.enterContext(patch.object(tamper_lock.ctypes.c_void_p, "in_dll"))
    api.IOHIDCheckAccess.return_value = api.IOHIDManagerOpen.return_value = 0
    api.CFRunLoopRunInMode.return_value = 1  # Prevent a hang if a failed open still enters the loop.
    return api


def emit_hid(api, page, usage=None, relative=False, amount=1, *, result=0):
    api.IOHIDElementGetUsagePage.return_value = page
    api.IOHIDElementGetUsage.return_value = usage
    api.IOHIDElementIsRelative.return_value = relative
    api.IOHIDValueGetIntegerValue.return_value = amount
    callback = api.IOHIDManagerRegisterInputValueCallback.call_args.args[1]
    callback(None, result, None, 1)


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

    def test_away_console_lock_requires_our_active_logged_in_session(self):
        console = {"kCGSSessionOnConsoleKey": 1, "kCGSSessionUserIDKey": 501, "kCGSSessionLoginDoneKey": True}
        with patch.object(tamper_lock.os, "getuid", return_value=501), patch.object(tamper_lock, "read_ioreg") as ioreg:
            for entries, expected in (
                ([console], False),
                ([dict(console, CGSSessionScreenIsLocked=True)], True),
                ([dict(console, kCGSSessionOnConsoleKey=False, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, kCGSSessionUserIDKey=502, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, kCGSSessionLoginDoneKey=False, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, CGSSessionScreenIsLocked="yes")], None),
                ([console, console], None),
                ([], None),
            ):
                ioreg.return_value = {"IOConsoleUsers": entries}
                self.assertIs(tamper_lock.read_active_console_lock(), expected)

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
            output.call_args.args[0],
            ["/usr/sbin/ioreg", "-r", "-k", "AppleClamshellState", "-d", "1", "-a"],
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

    def test_consumer_interface_is_part_of_the_away_snapshot_only(self):
        consumer = dict(self.keyboard, PrimaryUsagePage=12, PrimaryUsage=1)
        self.assertFalse(tamper_lock.is_external_input(consumer))
        state = {
            "AppleClamshellState": [{"AppleClamshellState": True}],
            "AppleSmartBattery": [{"ExternalConnected": True}],
            "DCPAVServiceProxy": [self.display],
            "IOHIDInterface": [consumer],
            "IOThunderboltSwitch": [],
        }
        with (
            patch.object(tamper_lock, "read_active_console_lock", return_value=False),
            patch.object(tamper_lock, "read_ioreg", side_effect=lambda *args, **kwargs: state[args[-1]]),
        ):
            self.assertEqual(tamper_lock.read_away_hardware().external_inputs, {consumer["IORegistryEntryID"]})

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
            "Transport": "Bluetooth Low Energy",
            "PrimaryUsagePage": 12,
            "PrimaryUsage": 1,
            "DeviceUsagePairs": [{"DeviceUsagePage": 1, "DeviceUsage": 6}],
            "IORegistryEntryID": 103,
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


class AwayTests(unittest.TestCase):
    dell = "DELL U4025QW"
    virtual = "Headless"

    def setUp(self):
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=0))
        self.marker = Path(self.enterContext(tempfile.TemporaryDirectory())) / "pending"
        self.boot = UUID(int=1)
        self.state = tamper_lock.HardwareState(
            screen_locked=False,
            lid_closed=True,
            ac_connected=True,
            external_displays=frozenset({1}),
            external_inputs=frozenset({2}),
            thunderbolt_docks=frozenset({3}),
        )
        self.locked = False
        self.displays = {self.dell: 5}
        self.main_display = self.dell
        self.assertion = False
        self.display = Mock()
        self.display.topology.side_effect = self.topology
        self.display.virtual_connected.side_effect = lambda: self.virtual in self.displays
        self.display.acquire.side_effect = lambda: setattr(self, "assertion", True)
        self.display.held.side_effect = lambda: self.assertion
        self.display.release.side_effect = lambda: setattr(self, "assertion", False)
        self.display.set_connected.side_effect = self.connect
        self.lock = Mock(side_effect=lambda: setattr(self, "locked", True))
        self.idle = self.new_guard()

    def topology(self):
        main = self.main_display if self.main_display in self.displays else next(iter(self.displays))
        return self.displays.copy(), main

    def new_guard(self):
        away = tamper_lock.load_away()
        return away["AwayIdle"](
            600,
            self.display,
            self.marker,
            hardware=lambda: self.state,
            console=lambda: self.locked,
            lock=self.lock,
            boot_session=lambda: self.boot,
        )

    def connect(self, name, on, permit):
        permit()
        self.assertTrue(self.marker.is_dir())
        if (name, on) in ((self.dell, True), (self.virtual, False)):
            self.assertIs(self.locked, True)
        if on:
            self.displays[name] = 5 if name == self.dell else 6
        else:
            del self.displays[name]

    def tick(self, when):
        self.clock.return_value = when
        self.idle.tick()

    def mutations(self):
        return [call.args[:2] for call in self.display.set_connected.call_args_list]

    def handoff(self):
        self.tick(585)
        self.tick(600)
        self.assertEqual(self.mutations(), [(self.virtual, True), (self.dell, False)])
        self.assertEqual(self.displays, {self.virtual: 6})
        self.assertTrue(self.assertion)
        self.assertTrue(self.marker.is_dir())
        self.lock.assert_not_called()

    def test_handoff_return_and_reset_after_authentication(self):
        self.tick(584)
        self.assertFalse(self.assertion)
        self.tick(585)
        self.assertTrue(self.assertion)
        self.tick(599)
        self.assertEqual(self.mutations(), [])
        self.tick(600)
        self.assertEqual(self.displays, {self.virtual: 6})
        self.tick(960)
        self.lock.assert_not_called()
        self.idle.input()
        self.lock.assert_called_once_with()
        self.tick(961)
        self.assertEqual(
            self.mutations(),
            [
                (self.virtual, True),
                (self.dell, False),
                (self.dell, True),
                (self.virtual, False),
            ],
        )
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.assertion)
        self.assertFalse(self.marker.exists())
        self.locked = False
        self.tick(1700)
        self.assertFalse(self.assertion)
        self.tick(2285)
        self.assertTrue(self.assertion)

    def test_activity_cancels_preflight_without_locking_or_mutating(self):
        self.tick(585)
        self.idle.input()
        self.tick(600)
        self.assertFalse(self.assertion)
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.mutations(), [])
        self.lock.assert_not_called()

    def test_deadline_probe_failure_locks_without_changing_displays(self):
        baseline = self.state
        for failure in ("hardware", "assertion", "topology", "slow probe"):
            with self.subTest(failure=failure):
                self.clock.return_value = 0
                self.state, self.locked = baseline, False
                self.idle = self.new_guard()
                self.display.topology.side_effect = self.topology
                self.display.reset_mock()
                self.lock.reset_mock()
                self.tick(585)
                self.assertTrue(self.assertion)
                if failure == "hardware":
                    self.state = replace(baseline, ac_connected=False)
                elif failure == "assertion":
                    self.assertion = False
                elif failure == "topology":
                    self.display.topology.side_effect = RuntimeError("fake probe failure")
                else:
                    def fail_at_deadline():
                        self.clock.return_value = 600
                        return None

                    self.idle.hardware = fail_at_deadline
                self.tick(599 if failure == "slow probe" else 600)
                self.lock.assert_called_once_with()
                self.assertFalse(self.assertion)
                self.assertFalse(self.marker.exists())
                self.assertEqual(self.mutations(), [])

    def test_consumer_control_through_hid_cancels_preflight_then_locks_on_armed_return(self):
        api = fake_hid(self)

        def drive(idle, *_args):
            self.tick(585)
            self.assertTrue(self.assertion)
            self.clock.return_value = 599
            emit_hid(api, 12, 0xE9)  # Volume up on a physical keyboard's consumer interface.
            self.tick(600)
            self.assertEqual(self.mutations(), [])
            self.assertFalse(self.assertion)
            self.lock.assert_not_called()

            self.tick(1184)
            self.tick(1199)
            self.assertEqual(self.displays, {self.virtual: 6})
            emit_hid(api, 12, 0xCD)  # Play/pause.
            self.lock.assert_called_once_with()
            self.tick(1200)
            self.assertFalse(self.marker.exists())

        with patch.object(tamper_lock, "drive_away", side_effect=drive) as loop:
            tamper_lock.run_physical_idle(self.idle, away=True)
        loop.assert_called_once()
        matches = plistlib.loads(api.CFDataCreate.call_args.args[1])
        self.assertIn({"DeviceUsagePage": 12, "DeviceUsage": 1, "Transport": "USB"}, matches)
        api.IOHIDElementGetUsage.assert_not_called()

    def test_input_during_virtual_connect_locks_before_command_returns(self):
        entered, proceed = Event(), Event()

        def connect(name, on, permit):
            self.connect(name, on, permit)
            if name == self.virtual and on:
                entered.set()
                self.assertTrue(proceed.wait(2))

        def run_loop(*_args):
            try:
                self.assertTrue(entered.wait(2))
                self.idle.input()
                self.lock.assert_called_once_with()
            finally:
                proceed.set()
            return 1  # Stop this fake run loop after the first value.

        self.display.set_connected.side_effect = connect
        self.tick(585)
        self.clock.return_value = 600
        with self.assertRaisesRegex(RuntimeError, "HID monitoring stopped"):
            tamper_lock.drive_away(self.idle, run_loop, None, lambda: True)
        self.assertEqual(self.mutations(), [(self.virtual, True), (self.virtual, False)])
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.marker.exists())

    def test_return_after_dell_disconnect_ack_waits_for_actual_transition(self):
        accepted = False

        def connect(name, on, permit):
            nonlocal accepted
            if (name, on) == (self.dell, False):
                permit()
                accepted = True  # Acknowledge before applying.
            else:
                self.connect(name, on, permit)

        def hardware():
            nonlocal accepted
            if accepted:
                accepted = False
                self.assertIn(self.dell, self.displays)
                self.idle.input()  # Return after the CLI reply but before the topology changes.
                self.lock.assert_called_once_with()
            return self.state

        def apply_disconnect(_delay):
            self.assertIn(self.virtual, self.displays)
            self.assertTrue(self.marker.is_dir())
            self.displays.pop(self.dell, None)

        self.display.set_connected.side_effect = connect
        self.idle.hardware = hardware
        self.tick(585)
        with patch.object(tamper_lock.time, "sleep", side_effect=apply_disconnect) as wait:
            self.tick(600)
        wait.assert_called()
        self.assertEqual(
            self.mutations(), [(self.virtual, True), (self.dell, False), (self.dell, True), (self.virtual, False)]
        )
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.marker.exists())

    def test_unknown_handoff_command_survives_restart_without_reversing_it_early(self):
        handoff = [(self.virtual, True), (self.dell, False)]
        for index, attempted in enumerate(handoff, 1):
            with self.subTest(attempted=attempted):
                self.clock.return_value = 0
                self.locked = False
                self.idle = self.new_guard()
                self.display.reset_mock()

                def connect(name, on, permit, attempted=attempted):
                    if (name, on) == attempted:
                        permit()
                        raise subprocess.TimeoutExpired("fake", 2)
                    self.connect(name, on, permit)

                self.display.set_connected.side_effect = connect
                self.tick(585)
                with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
                    self.tick(600)
                self.assertTrue(self.locked)
                self.assertFalse(self.assertion)
                self.idle = self.new_guard()
                with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
                    self.idle.restore()
                self.assertTrue(self.marker.is_dir())
                self.assertEqual(self.mutations(), handoff[:index])
                self.connect(*attempted, lambda: None)  # The timed-out request eventually applied.
                self.idle.restore()
                self.assertEqual(self.displays, {self.dell: 5})
                self.assertFalse(self.marker.exists())

    def test_ambiguous_pending_command_reconciles_only_after_a_verified_reboot(self):
        self.marker.mkdir()
        pending = self.marker / f"dell-off.{self.boot}"
        pending.mkdir()  # The process died after journaling, before dispatch.
        for boot in (self.boot, None):
            self.boot = boot
            with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
                self.new_guard().restore()
            self.assertTrue(pending.is_dir())
            self.assertEqual(self.mutations(), [])

        self.boot = UUID(int=2)
        self.new_guard().restore()
        self.assertTrue(self.locked)
        self.assertEqual(self.mutations(), [])
        self.assertFalse(self.marker.exists())

    def test_definitive_cli_failure_restores_without_locking_on_restart(self):
        away = tamper_lock.load_away()
        self.enterContext(patch.object(tamper_lock, "load_away", return_value=away))
        cli = away["DisplayControl"]()
        failures = (b"Failed.", subprocess.CalledProcessError(1, "fake"), FileNotFoundError("fake"))
        for index, failure in enumerate(failures):
            with self.subTest(failure=type(failure).__name__):
                self.marker = self.marker.with_name(f"pending-cli-{index}")
                self.clock.return_value = 0
                self.locked = False
                self.displays = {self.dell: 5}
                self.idle = self.new_guard()

                def topology():
                    if list(self.marker.glob("headless-on*")):
                        raise RuntimeError("layout is temporarily unobservable after rejection")
                    return self.topology()

                def reply(argv, *, failure=failure, **_kwargs):
                    if argv[0] == "/usr/bin/pgrep":
                        return b""
                    self.assertEqual(argv[1], "set")
                    self.assertTrue(list(self.marker.glob("headless-on*")))
                    if isinstance(failure, Exception):
                        raise failure
                    return failure

                self.display.set_connected.side_effect = cli.set_connected
                self.display.topology.side_effect = topology
                self.tick(585)
                with patch("subprocess.check_output", side_effect=reply), patch.object(tamper_lock.time, "sleep"):
                    self.tick(600)
                self.assertTrue(self.locked)
                self.assertFalse(self.assertion)
                self.assertFalse(self.marker.exists())
                self.locked = False
                self.lock.reset_mock()
                self.new_guard().restore()
                self.lock.assert_not_called()

    def test_unsubmitted_handoff_does_not_cause_repeated_recovery_locks(self):
        for entry, expected in (
            ("headless-on", [(self.virtual, True)]),
            ("dell-off", [(self.virtual, True), (self.dell, False), (self.virtual, False)]),
        ):
            with self.subTest(entry=entry):
                self.marker = self.marker.with_name(f"pending-{entry}")
                self.clock.return_value = 0
                self.locked = False
                self.idle = self.new_guard()
                self.display.reset_mock()

                def fsync(_fd, entry=entry):
                    if list(self.marker.glob(f"{entry}*")):
                        raise OSError("fake journal sync failure before CLI invocation")

                self.tick(585)
                with patch("os.fsync", side_effect=fsync), patch.object(tamper_lock.time, "sleep"):
                    self.tick(600)
                self.assertTrue(self.locked)
                self.assertFalse(self.assertion)
                self.assertEqual(self.displays, {self.dell: 5})
                self.assertEqual(self.mutations(), expected)
                self.assertFalse(self.marker.exists())

                self.locked = False  # The user authenticates before the agent is restarted.
                self.lock.reset_mock()
                self.new_guard().restore()
                self.lock.assert_not_called()

    def test_sigterm_during_handoff_locks_immediately_and_cancels_dell_disconnect(self):
        entered, proceed = Event(), Event()
        away = tamper_lock.load_away()
        away["DisplayControl"] = lambda: self.display
        away["AwayIdle"] = lambda *_args, **_kwargs: self.idle
        previous_handler = object()

        def connect(name, on, permit):
            self.connect(name, on, permit)
            if (name, on) == (self.virtual, True):
                entered.set()
                self.assertTrue(proceed.wait(2))

        def run_loop(*_args):
            try:
                self.assertTrue(entered.wait(2))
                signum, handler = register.call_args.args
                self.assertEqual(signum, signal.SIGTERM)
                handler(signum, None)
                self.lock.assert_called_once_with()
            finally:
                proceed.set()
            return 3  # The stop latch, not a run-loop error, ends monitoring.

        def monitor(idle, *, away):
            self.assertIs(idle, self.idle)
            self.assertTrue(away)
            self.tick(585)
            self.clock.return_value = 600
            tamper_lock.drive_away(idle, run_loop, None, lambda: True)

        self.display.set_connected.side_effect = connect
        with (
            patch.object(tamper_lock, "load_away", return_value=away),
            patch.object(tamper_lock, "run_physical_idle", side_effect=monitor),
            patch("signal.signal", return_value=previous_handler) as register,
            self.assertRaises(SystemExit),
        ):
            tamper_lock.run_auto_away(600)
        register.assert_called_with(signal.SIGTERM, previous_handler)
        self.assertTrue(self.idle.stopped)
        self.assertEqual(self.mutations(), [(self.virtual, True), (self.virtual, False)])
        self.assertFalse(self.assertion)
        self.assertFalse(self.marker.exists())

    def test_probe_change_locks_instead_of_rebaselining_after_dell_disconnect(self):
        def connect(name, on, permit):
            self.connect(name, on, permit)
            if name == self.dell and not on:
                self.state = replace(self.state, external_displays=frozenset())

        self.display.set_connected.side_effect = connect
        self.tick(585)
        self.tick(600)
        self.assertEqual(
            self.mutations(),
            [
                (self.virtual, True),
                (self.dell, False),
                (self.dell, True),
                (self.virtual, False),
            ],
        )
        self.assertTrue(self.locked)
        self.assertFalse(self.assertion)

    def test_away_fails_closed_on_symmetric_changes_and_loss_of_assurance(self):
        baseline = self.state
        for change in (
            {"external_inputs": frozenset()},
            {"external_inputs": frozenset({9})},
            {"thunderbolt_docks": frozenset({3, 9})},
            {"ac_connected": False},
            {"lid_closed": False},
            {"external_displays": None},
            {},  # lost assertion without a hardware change
        ):
            with self.subTest(fields=list(change)):
                self.state, self.locked = baseline, False
                self.clock.return_value = 0
                self.idle = self.new_guard()
                self.display.reset_mock()
                self.lock.reset_mock()
                self.handoff()
                self.state = replace(baseline, **change) if change else baseline
                self.assertion = bool(change)
                self.tick(601)
                self.assertTrue(self.locked)
                self.assertFalse(self.assertion)
                self.assertFalse(self.marker.exists())
                self.assertEqual(self.displays, {self.dell: 5})

    def test_recovery_does_not_restore_on_unconfirmed_lock_or_retire_virtual_without_dell(self):
        self.marker.mkdir()
        self.displays = {self.virtual: 6}
        self.lock.side_effect = None
        self.clock.return_value = 600
        for self.locked in (False, None):
            with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
                self.idle.restore()
            self.assertEqual(self.mutations(), [])
            self.assertTrue(self.marker.is_dir())

        self.lock.side_effect = lambda: setattr(self, "locked", True)
        self.display.set_connected.side_effect = lambda _name, _on, permit: permit()
        with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
            self.idle.restore()
        self.assertEqual(self.mutations(), [(self.dell, True)])
        self.assertTrue(self.marker.is_dir())
        self.display.set_connected.side_effect = self.connect
        self.new_guard().restore()
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.marker.exists())

    def test_undocking_can_wait_for_a_locked_console_after_authentication(self):
        self.handoff()
        self.state = replace(self.state, lid_closed=False, external_displays=frozenset())
        self.displays["Built-in"] = 7

        def absent(_name, _on, permit):
            permit()
            raise RuntimeError("Dell absent")

        self.display.set_connected.side_effect = absent
        with self.assertRaises(RuntimeError):
            self.tick(601)
        self.assertTrue(self.locked)
        self.assertTrue(self.marker.is_dir())
        self.assertFalse(self.assertion)

        self.locked = False
        self.lock.reset_mock()
        self.display.set_connected.reset_mock()
        for _ in range(2):
            self.assertFalse(self.new_guard().restore())
        self.lock.assert_not_called()
        self.display.set_connected.assert_not_called()
        self.assertTrue(self.marker.is_dir())

        restarted = self.new_guard()
        away = tamper_lock.load_away()
        away["AwayIdle"] = lambda *_args, **_kwargs: restarted
        api = fake_hid(self)

        def monitor(idle, *_args):
            self.assertTrue(self.marker.exists())
            self.assertFalse(self.locked)
            self.clock.return_value = 601 + 585
            idle.tick()
            self.assertFalse(self.assertion)
            self.lock.assert_not_called()
            self.display.set_connected.assert_not_called()
            self.clock.return_value = 601 + 600
            emit_hid(api, 7)
            self.lock.assert_called_once_with()
            self.locked = False
            idle.stop()

        with (
            patch.object(tamper_lock, "load_away", return_value=away),
            patch.object(tamper_lock, "drive_away", side_effect=monitor) as hid,
            patch.object(tamper_lock.time, "sleep", side_effect=AssertionError("HID must not wait for recovery")),
        ):
            tamper_lock.run_auto_away(600)
        hid.assert_called_once()
        self.assertTrue(self.marker.exists())
        self.lock.reset_mock()
        restarted = self.new_guard()

        def deny(_kind):
            self.assertTrue(self.marker.exists())
            self.lock.assert_not_called()
            return 1

        def redock(_delay):
            self.assertFalse(self.locked)
            self.lock.assert_not_called()
            self.display.set_connected.side_effect = self.connect
            self.locked = True  # The user redocks and locks normally.

        api.IOHIDCheckAccess.side_effect = deny
        with (
            patch.object(tamper_lock, "load_away", return_value=away),
            patch.object(tamper_lock.time, "sleep", side_effect=redock) as wait,
            self.assertLogs(level="WARNING"),
        ):
            tamper_lock.run_auto_away(600)
        wait.assert_called_once()
        self.lock.assert_called_once_with()
        self.assertEqual(self.displays, {self.dell: 5, "Built-in": 7})
        self.assertFalse(self.marker.exists())

    def test_failed_hotplug_open_trips_away_even_with_other_hid_devices(self):
        api = fake_hid(self)
        api.CFSetGetCount.return_value = 2
        self.handoff()

        def run_loop(*_args):
            callback = api.IOHIDManagerRegisterDeviceMatchingCallback.call_args.args[1]
            callback(None, 0, None, 1)
            self.lock.assert_not_called()
            callback(None, -536870203, None, 2)  # kIOReturnExclusiveAccess for a newly matched keyboard.
            self.lock.assert_called_once_with()
            return 3

        api.CFRunLoopRunInMode.side_effect = run_loop
        with patch.object(self.idle, "tick"), self.assertRaisesRegex(RuntimeError, "HID monitoring stopped"):
            tamper_lock.run_physical_idle(self.idle, away=True)
        self.assertTrue(self.idle.stopped)

    def test_lid_open_recovery_verifies_dell_is_main(self):
        self.handoff()
        self.state = replace(self.state, lid_closed=False)
        self.displays["Built-in"] = 7
        self.main_display = "Built-in"

        # An acknowledged main-display request is not enough to clear recovery intent.
        self.display.set_dell_main.side_effect = lambda permit: permit()
        with patch.object(tamper_lock.time, "sleep"), self.assertRaises(RuntimeError):
            self.tick(601)
        self.assertTrue(self.marker.is_dir())
        self.assertEqual(self.displays, {self.dell: 5, "Built-in": 7})

        def set_main(permit):
            permit()
            self.assertTrue(self.marker.is_dir())
            self.assertIn(self.dell, self.displays)
            self.main_display = self.dell

        self.display.set_dell_main.side_effect = set_main
        self.new_guard().restore()
        self.assertEqual(self.main_display, self.dell)
        self.assertEqual(self.display.set_dell_main.call_count, 2)
        self.assertFalse(self.marker.exists())

    def test_pending_intent_recovers_before_hid_permission_check(self):
        self.marker = self.marker.parent / "Library/Application Support/tamper-lock-pending"
        self.marker.mkdir(parents=True)
        self.displays = {self.virtual: 6}
        away = tamper_lock.load_away()
        away["DisplayControl"] = lambda: self.display

        def deny(_kind):
            self.assertFalse(self.marker.exists())
            self.assertEqual(self.displays, {self.dell: 5})
            return 1

        with (
            patch.object(tamper_lock, "load_away", return_value=away),
            patch.object(Path, "home", return_value=self.marker.parents[2]),
            patch.object(tamper_lock, "read_active_console_lock", side_effect=lambda: self.locked),
            patch.object(tamper_lock, "request_screen_lock", self.lock),
            patch.object(tamper_lock.ctypes, "CDLL") as cdll,
            self.assertLogs(level="WARNING") as logs,
        ):
            cdll.return_value.IOHIDCheckAccess.side_effect = deny
            tamper_lock.run_auto_away(600)
        cdll.return_value.IOHIDCheckAccess.assert_called_once_with(1)
        self.assertIn("Input Monitoring", logs.output[-1])

    def test_observation_modes_never_load_handoff_or_touch_intent(self):
        for flag in ("--once", "--dry-run"):
            with (
                patch.object(sys, "argv", ["tamper-lock.py", "--physical-idle-seconds", "600", "--auto-away", flag]),
                patch.object(tamper_lock, "load_away") as load,
                patch.object(tamper_lock, "read_screen_locked", return_value=False),
                patch.object(tamper_lock, "run_physical_idle") as monitor,
            ):
                tamper_lock.main()
            load.assert_not_called()
            if flag == "--dry-run":
                self.assertTrue(monitor.call_args.args[0].dry_run)
            else:
                monitor.assert_not_called()


class BetterDisplayTests(unittest.TestCase):
    @patch("subprocess.check_output")
    def test_boot_session_requires_a_kernel_uuid(self, output):
        read = tamper_lock.load_away()["read_boot_session"]
        boot = UUID(int=1)
        output.side_effect = [f"{boot}\n".encode(), b"unknown", subprocess.TimeoutExpired("fake", 1)]
        self.assertEqual(read(), boot)
        self.assertIsNone(read())
        self.assertIsNone(read())
        self.assertEqual(output.call_args.args[0], ["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"])

    def test_observed_structured_topology_rejects_failed_and_ambiguous_results(self):
        parse = tamper_lock.load_away()["connected_displays"]
        target = {"name": "DELL U4025QW", "displayID": 3, "UUID": "fake", "tagID": 1, "kind": "display"}
        connected = {"feature": "connected", "operation": "get", "status": "succeeded", "target": target, "value": True}
        main = dict(connected, feature="main")
        self.assertEqual(parse(json.dumps({"results": [connected, main]})), ({target["name"]: 3}, 3))
        for rows in ([connected], [connected, main, main], [connected, dict(main, status="failed")]):
            with self.assertRaises(RuntimeError):
                parse(json.dumps({"results": rows}))

    @patch("subprocess.check_output")
    def test_cli_distinguishes_virtual_definition_and_display_and_checks_running(self, output):
        away = tamper_lock.load_away()
        display = away["DisplayControl"]()
        output.side_effect = [b"", b"off", b"", b"Succeeded.", b"", b"Failed.", b"", b"Succeeded."]
        self.assertFalse(display.virtual_connected())
        display.set_connected("Headless", True, lambda: None)
        with self.assertRaises(RuntimeError):
            display.set_connected("DELL U4025QW", False, lambda: None)
        display.set_dell_main(lambda: None)
        running, app = output.call_args_list[::2], output.call_args_list[1::2]
        self.assertTrue(all(call.args[0][0] == "/usr/bin/pgrep" for call in running))
        self.assertEqual(
            [call.args[0] for call in app],
            [
                [away["APP"], "get", "-objectType=virtualScreen", "-name=Headless", "-connected"],
                [away["APP"], "set", "-objectType=virtualScreen", "-name=Headless", "-connected=on"],
                [away["APP"], "set", "-objectType=display", "-name=DELL U4025QW", "-connected=off"],
                [away["APP"], "set", "-objectType=display", "-name=DELL U4025QW", "-main=on"],
            ],
        )


class HIDTests(unittest.TestCase):
    def setUp(self):
        self.api = fake_hid(self)
        self.enterContext(patch.object(tamper_lock, "read_screen_locked", return_value=False))
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=1000))
        self.lock = self.enterContext(patch.object(tamper_lock, "lock_screen"))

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
        emit_hid(self.api, page, usage, relative, amount, result=result)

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
        self.api.CFRunLoopRunInMode.assert_not_called()

    def test_matches_only_physical_keyboards_and_mice_without_seizing(self):
        self.observe(lambda: None)
        api = self.api
        api.IOHIDManagerOpen.assert_called_once_with(api.IOHIDManagerCreate.return_value, 0)
        api.IOHIDManagerSetDeviceMatchingMultiple.assert_called_once_with(
            api.IOHIDManagerCreate.return_value,
            api.CFPropertyListCreateWithData.return_value,
        )
        api.IOHIDManagerRegisterDeviceMatchingCallback.assert_not_called()
        matches = plistlib.loads(api.CFDataCreate.call_args.args[1])
        self.assertCountEqual(
            matches,
            [
                {"DeviceUsagePage": 1, "DeviceUsage": usage, "Transport": transport}
                for usage in (2, 6)
                for transport in (
                    "USB",
                    "Bluetooth",
                    "BluetoothLowEnergy",
                    "Bluetooth Low Energy",
                    "FIFO",
                    "SPI",
                )
            ],
        )

    def test_incidental_input_does_not_reset_idle(self):
        def activity():
            self.clock.return_value = 1599
            for event in (
                (1, 0x30, False, 40),
                (1, 0x32, True, 40),
                (12, None, False, 1),
                (12, 0x01, True, 1),
                (0xFF00, None, False, 1),
                (1, 0x31, True, 0),
                (7, None, False, 0),
                (9, None, False, 0),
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

                def resume(page=page, axis=axis):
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
