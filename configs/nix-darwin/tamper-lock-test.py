import importlib.util
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path
from threading import Event
from typing import ClassVar
from unittest.mock import Mock, patch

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
        # Real IOConsoleUsers keys: LoginDone has one S after CG, unlike OnConsole and UserID.
        console = {"kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": 501, "kCGSessionLoginDoneKey": True}
        with patch.object(tamper_lock.os, "getuid", return_value=501), patch("subprocess.check_output") as ioreg:
            for entries, expected in (
                ([console], False),
                ([dict(console, CGSSessionScreenIsLocked=True)], True),
                ([dict(console, kCGSSessionOnConsoleKey=False, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, kCGSSessionUserIDKey=502, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, kCGSessionLoginDoneKey=False, CGSSessionScreenIsLocked=True)], None),
                ([dict(console, kCGSessionLoginDoneKey=False, kCGSSessionLoginDoneKey=True)], None),
                ([dict(console, CGSSessionScreenIsLocked="yes")], None),
                ([console, console], None),
                ([], None),
            ):
                with self.subTest(entries=entries):
                    ioreg.return_value = plistlib.dumps({"IOConsoleUsers": entries})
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
    dell, virtual = "DELL U4025QW", "Headless"

    def setUp(self):
        self.away = tamper_lock.load_away()
        self.clock = self.enterContext(patch.object(tamper_lock.time, "monotonic", return_value=0))
        self.on_pause = lambda _now: None
        self.enterContext(patch.object(tamper_lock.time, "sleep", side_effect=self.pause))
        self.marker = Path(self.enterContext(tempfile.TemporaryDirectory())) / "pending"
        self.displays, self.main = {self.dell: 5}, self.dell
        self.assertion, self.locked, self.docked = False, False, True
        self.hardware = frozenset({101, 102, 103})
        self.display = Mock()
        self.display.topology.side_effect = self.topology
        self.display.connected.side_effect = self.connected
        self.display.acquire.side_effect = lambda: setattr(self, "assertion", True)
        self.display.held.side_effect = lambda: self.assertion
        self.display.release.side_effect = lambda: setattr(self, "assertion", False)
        self.display.set.side_effect = self.set_display
        self.lock = Mock(side_effect=lambda: setattr(self, "locked", True))
        self.idle = self.new_guard()

    def topology(self):
        main = self.main if self.main in self.displays else next(iter(self.displays))
        return self.displays.copy(), main

    def connected(self, name):
        if name == self.dell and not self.docked:
            raise RuntimeError("Dell unavailable")
        return name in self.displays

    def new_guard(self):
        return self.away["AwayIdle"](
            600, self.display, self.marker, hardware=lambda: self.hardware,
            console=lambda: self.locked, lock=self.lock,
        )

    def set_display(self, name, feature, permit):
        permit()
        forward = (name, feature) in ((self.virtual, "-connected=on"), (self.dell, "-connected=off"))
        self.assertEqual(self.marker.read_text(), "pending" if forward else "supervised")
        if not forward:
            self.assertIs(self.locked, True)
        if (name, feature) == (self.dell, "-connected=off"):
            self.assertIn(self.virtual, self.displays)
        if (name, feature) == (self.virtual, "-connected=off"):
            self.assertIn(self.dell, self.displays)
        if feature == "-main=on":
            self.main = name
        elif feature == "-connected=on":
            self.displays[name] = 5 if name == self.dell else 6
        else:
            del self.displays[name]

    def tick(self, when):
        self.clock.return_value = when
        self.idle.tick()

    def writes(self):
        return [call.args[:2] for call in self.display.set.call_args_list]

    def pause(self, seconds):
        self.clock.return_value += seconds
        self.assertLess(self.clock.return_value, 2400, "guard did not leave its polling loop")
        self.on_pause(self.clock.return_value)

    def test_deadline_return_and_fresh_idle_after_authentication(self):
        def observe(now):
            self.assertTrue(self.assertion)
            if now <= 600:
                self.assertEqual(self.writes(), [])
            if now == 960:
                self.assertEqual(self.displays, {self.virtual: 6})
                self.lock.assert_not_called()
                self.idle.input()
                self.lock.assert_called_once_with()

        self.tick(584)
        self.assertFalse(self.assertion)
        self.on_pause = observe
        self.tick(585)
        self.assertEqual(self.writes(), [
            (self.virtual, "-connected=on"), (self.dell, "-connected=off"),
            (self.dell, "-connected=on"), (self.virtual, "-connected=off"),
        ])
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.assertion)
        self.assertFalse(self.marker.exists())
        self.locked = False  # Touch ID need not emit any observed HID value.
        self.tick(1700)
        self.tick(2284)
        self.assertFalse(self.assertion)

        def cancel(_now):
            self.assertTrue(self.assertion)
            self.idle.input()

        self.on_pause = cancel
        self.tick(2285)
        self.assertEqual(self.display.acquire.call_count, 2)
        self.lock.assert_called_once_with()

    def test_hid_callback_cancels_preflight_then_locks_on_return(self):
        api = fake_hid(self)

        def observe(now):
            if now == 599:
                emit_hid(api, 12, 0xE9)  # Volume up on a physical keyboard's consumer interface.
            elif now == 1200:
                self.assertEqual(self.displays, {self.virtual: 6})
                emit_hid(api, 12, 0xCD)
                self.lock.assert_called_once_with()

        def drive(_idle, *_args):
            self.on_pause = observe
            self.tick(585)
            self.assertFalse(self.assertion)
            self.assertEqual(self.writes(), [])
            self.lock.assert_not_called()
            self.tick(1184)

        with patch.object(tamper_lock, "drive_hid", side_effect=drive):
            tamper_lock.run_physical_idle(self.idle, worker=Mock())
        self.assertIn({"DeviceUsagePage": 12, "DeviceUsage": 1, "Transport": "USB"},
                      plistlib.loads(api.CFDataCreate.call_args.args[1]))

    def test_return_locks_during_cli_io_and_skips_dell_disconnect(self):
        entered, proceed = Event(), Event()

        def set_display(name, feature, permit):
            if (name, feature) == (self.virtual, "-connected=on"):
                permit()
                self.assertEqual(self.marker.read_text(), "pending")
                entered.set()
                self.assertTrue(proceed.wait(2))
                return  # Acknowledge before the requested display change is visible.
            self.set_display(name, feature, permit)

        def apply(now):
            if now > 600:
                self.assertEqual(self.writes(), [(self.virtual, "-connected=on")])
                self.assertEqual(self.marker.read_text(), "pending")
                self.displays[self.virtual] = 6

        input_delivered = False

        def run(*_args):
            nonlocal input_delivered
            if not input_delivered:
                self.assertTrue(entered.wait(2))
                self.locked = None
                self.idle.input()
                self.lock.assert_not_called()
                self.locked = False
                input_delivered = True
                return 3  # The next loop pass must retry without another HID event.
            try:
                self.lock.assert_called_once_with()
            finally:
                proceed.set()
            return 1

        self.display.set.side_effect = set_display
        self.on_pause = apply
        self.clock.return_value = 585
        with ThreadPoolExecutor(max_workers=1) as worker:
            with self.assertRaisesRegex(RuntimeError, "HID monitoring stopped"):
                tamper_lock.drive_hid(self.idle, run, None, worker, lambda: True)
        self.assertEqual(self.writes(), [(self.virtual, "-connected=on"), (self.virtual, "-connected=off")])
        self.assertFalse(self.marker.exists())

    def test_dock_removal_defers_handoff_but_keeps_the_ordinary_idle_lock(self):
        def undock(now):
            if now == 601:
                self.assertEqual(self.displays, {self.virtual: 6})
                self.hardware -= {101}
                self.docked = False
                self.displays["Built-in"] = 7
                self.main = "Built-in"

        self.on_pause = undock
        self.tick(585)
        self.lock.assert_called_once_with()
        self.assertFalse(self.assertion)
        self.assertEqual(self.marker.read_text(), "deferred")
        self.assertEqual(len(self.writes()), 2)

        self.locked = False
        self.tick(700)
        with patch.object(self.idle, "guard") as guard:
            self.tick(1285)
        guard.assert_not_called()
        self.lock.assert_called_once_with()
        self.tick(1300)
        self.idle.input()
        self.idle.input()
        self.assertEqual(self.lock.call_count, 2)  # Only the first input after a fresh 600 seconds.
        self.tick(1301)
        self.locked = False
        self.tick(1302)
        self.idle.input()
        self.idle = self.new_guard()
        self.idle.finish()
        self.assertEqual(self.lock.call_count, 2)
        self.assertEqual(len(self.writes()), 2)

        self.lock.reset_mock()
        self.locked = True  # The native saver can report locked during the password grace.
        self.tick(1303)
        self.tick(1304)
        self.lock.assert_not_called()  # No usable Dell yet; no recovery request spam.

        self.docked = True
        confirmed = self.lock.side_effect
        self.lock.side_effect = OSError("native immediate lock unavailable")
        self.tick(1305)
        self.assertEqual(self.displays, {self.virtual: 6, "Built-in": 7})
        self.assertEqual(self.marker.read_text(), "deferred")
        self.lock.side_effect = confirmed
        self.tick(1306)
        self.assertEqual(self.displays, {self.dell: 5, "Built-in": 7})
        self.assertEqual(self.main, self.dell)
        self.assertFalse(self.marker.exists())

    def test_failed_deadline_lock_survives_restart_without_hid_or_display_writes(self):
        self.marker = self.marker.parent / "Library/Application Support/tamper-lock-pending"
        self.marker.parent.mkdir(parents=True)
        self.idle = self.new_guard()

        def fail(now):
            if now == 600:
                self.hardware = None

        self.on_pause = fail
        confirmed = self.lock.side_effect
        self.lock.side_effect = OSError("native immediate lock unavailable")
        self.tick(585)
        self.assertTrue(self.idle.lock_owed())
        self.assertFalse(self.assertion)
        self.assertEqual(self.writes(), [])

        self.lock.reset_mock(side_effect=True)
        self.lock.side_effect = confirmed
        self.locked = None
        self.away["DisplayControl"] = lambda: self.display
        with (
            patch.object(tamper_lock, "load_away", return_value=self.away),
            patch.object(Path, "home", return_value=self.marker.parents[2]),
            patch.object(tamper_lock, "read_active_console_lock", side_effect=lambda **_: self.locked),
            patch.object(tamper_lock, "request_screen_lock", self.lock),
            patch.object(tamper_lock.ctypes, "CDLL") as cdll,
            self.assertLogs(level="WARNING"),
        ):
            cdll.return_value.IOHIDCheckAccess.return_value = 1
            with self.assertRaises(SystemExit):
                tamper_lock.run_auto_away(600)
            self.lock.assert_not_called()  # No native request against an unidentified console.
            self.locked = False
            tamper_lock.run_auto_away(600)
        self.assertIs(self.locked, True)
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.writes(), [])

    def test_saver_flag_does_not_discharge_an_interrupted_handoff(self):
        self.marker.write_text("handoff")
        self.displays = {self.virtual: 6}
        self.locked = True  # Same bit as genuine lock, but can still be in the 300-second grace.
        confirmed = self.lock.side_effect
        self.lock.side_effect = OSError("native immediate lock unavailable")
        self.idle.finish()
        self.assertTrue(self.idle.lock_owed())
        self.assertEqual(self.writes(), [])

        self.lock.side_effect = lambda: setattr(self, "locked", False)
        self.new_guard().finish()  # A successful return with no subsequent positive flag is not enough either.
        self.assertTrue(self.idle.lock_owed())
        self.assertEqual(self.writes(), [])

        self.lock.side_effect = confirmed
        self.new_guard().finish()
        self.assertEqual(self.displays, {self.dell: 5})
        self.assertFalse(self.marker.exists())

    def test_return_does_not_issue_a_native_request_to_an_unknown_console(self):
        self.tick(0)  # Arm the ordinary idle guard on our known active console.
        self.clock.return_value = 600
        self.locked = None
        self.idle.input()
        self.idle.tick()
        self.lock.assert_not_called()
        self.assertTrue(self.idle.lock_owed())
        self.assertEqual(self.writes(), [])

    def test_nonzero_after_dispatch_is_supervised_even_if_write_applied(self):
        cli = self.away["DisplayControl"]()

        def reply(argv, **_kwargs):
            if argv[0] == "/usr/bin/pgrep":
                return b""
            self.assertEqual(self.marker.read_text(), "pending")
            self.displays[self.virtual] = 6  # Simulate an actual side effect before a nonzero exit.
            raise subprocess.CalledProcessError(1, argv)

        self.display.set.side_effect = cli.set
        with patch("subprocess.check_output", side_effect=reply):
            self.tick(585)
            self.lock.assert_called_once_with()
            self.locked = False
            self.new_guard().finish()
        self.assertEqual(self.marker.read_text(), "supervised")
        self.assertEqual(self.writes(), [(self.virtual, "-connected=on")])
        self.lock.assert_called_once_with()

    def test_unobserved_write_still_requires_lock_but_is_never_replayed(self):
        self.marker.write_text("pending")
        self.locked = None  # Aqua has not presented our own active console yet.
        self.idle.finish()
        self.lock.assert_not_called()
        self.assertEqual(self.marker.read_text(), "pending")

        self.locked = False
        self.tick(601)
        self.lock.assert_called_once_with()
        self.assertEqual(self.marker.read_text(), "supervised")
        self.locked = False  # Authentication after a confirmed lock does not renew the obligation.
        self.tick(602)
        self.new_guard().finish()
        self.lock.assert_called_once_with()
        self.assertEqual(self.writes(), [])

    def test_unconfirmed_lock_retries_but_headless_stays_on_until_dell_is_usable(self):
        self.marker.write_text("handoff")
        self.displays = {self.virtual: 6}
        confirmed = self.lock.side_effect
        self.lock.side_effect = None  # The native request returns without a positively locked console.
        self.idle.finish()
        self.lock.assert_called_once_with()
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.marker.read_text(), "handoff")

        self.lock.side_effect = confirmed
        self.display.set.side_effect = lambda _name, _feature, permit: permit()
        self.tick(601)
        self.assertEqual(self.lock.call_count, 2)
        self.assertEqual(self.writes(), [(self.dell, "-connected=on")])
        self.assertEqual(self.marker.read_text(), "supervised")
        self.assertEqual(self.displays, {self.virtual: 6})

    def test_restart_restores_before_hid_permission_check(self):
        self.marker = self.marker.parent / "Library/Application Support/tamper-lock-pending"
        self.marker.parent.mkdir(parents=True)
        self.marker.write_text("handoff")
        self.displays = {self.virtual: 6}
        self.away["DisplayControl"] = lambda: self.display

        def deny(_kind):
            self.lock.assert_called_once_with()
            self.assertFalse(self.marker.exists())
            self.assertEqual(self.displays, {self.dell: 5})
            return 1

        with (
            patch.object(tamper_lock, "load_away", return_value=self.away),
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

    def test_denied_hid_retries_only_while_a_console_lock_is_owed(self):
        self.marker = self.marker.parent / "Library/Application Support/tamper-lock-pending"
        self.marker.parent.mkdir(parents=True)
        self.marker.write_text("handoff")
        self.away["DisplayControl"] = lambda: self.display
        self.displays = {self.virtual: 6}
        self.docked, self.locked = False, None

        def ioreg(_argv, **_kwargs):
            users = []
            if self.locked is not None:
                console = {
                    "kCGSSessionOnConsoleKey": True,
                    "kCGSSessionUserIDKey": tamper_lock.os.getuid(),
                    "kCGSessionLoginDoneKey": True,
                }
                if self.locked:
                    console["CGSSessionScreenIsLocked"] = True
                users.append(console)
            return plistlib.dumps({"IOConsoleUsers": users})

        with (
            patch.object(tamper_lock, "load_away", return_value=self.away),
            patch.object(Path, "home", return_value=self.marker.parents[2]),
            patch.object(tamper_lock, "request_screen_lock", self.lock),
            patch.object(tamper_lock.ctypes, "CDLL") as cdll,
            patch("subprocess.check_output", side_effect=ioreg),
            self.assertLogs(level="WARNING"),
        ):
            check_access = cdll.return_value.IOHIDCheckAccess
            check_access.return_value = 1
            with self.assertRaises(SystemExit) as exit_:
                tamper_lock.run_auto_away(600)
            self.assertEqual(exit_.exception.code, 1)
            self.assertEqual(self.marker.read_text(), "handoff")
            self.lock.assert_not_called()
            check_access.assert_called_once_with(1)

            # Simulate launchd restarting once our own console is active, still without HID access.
            self.locked = False
            tamper_lock.run_auto_away(600)
            self.lock.assert_called_once_with()
            self.assertEqual(self.marker.read_text(), "deferred")
            self.assertEqual(self.writes(), [])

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
    @patch.object(tamper_lock.ctypes, "CDLL")
    def test_cli_layout_must_match_a_usable_coregraphics_desktop(self, cdll, output):
        display = tamper_lock.load_away()["DisplayControl"]()
        target = {"name": "Headless", "displayID": 3, "UUID": "fake", "tagID": 1, "kind": "display"}
        row = {"feature": "connected", "operation": "get", "status": "succeeded", "target": target, "value": True}
        output.return_value = json.dumps({"results": [row]}).encode()

        def active(_length, ids, count):
            ids[0], count._obj.value = 3, 1
            return 0

        cg = cdll.return_value
        cg.CGGetActiveDisplayList.side_effect = active
        cg.CGMainDisplayID.return_value = 3
        cg.CGDisplayPixelsWide.return_value = cg.CGDisplayPixelsHigh.return_value = 1000
        self.assertEqual(display.topology(), ({"Headless": 3}, "Headless"))
        cg.CGDisplayPixelsWide.return_value = 0
        with self.assertRaises(RuntimeError):
            display.topology()
        output.return_value = json.dumps({"results": [row, row]}).encode()
        with self.assertRaises(RuntimeError):
            display.topology()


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
