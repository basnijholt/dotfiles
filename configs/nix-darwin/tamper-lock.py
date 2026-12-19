"""Lock on headless hardware changes or, in physical-idle mode, on resumed input."""

import argparse
import ctypes
import logging
import os
import plistlib
import runpy
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import dataclass, field, replace
from pathlib import Path
from xml.parsers.expat import ExpatError

PHYSICAL_TRANSPORTS = ("USB", "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy", "FIFO", "SPI")
KEYBOARD_MOUSE_USAGES = ((1, 2), (1, 6))
AWAY_INPUT_USAGES = (*KEYBOARD_MOUSE_USAGES, (12, 1))  # Separate Consumer Control collections, e.g. media keys.

LOGGER = logging.getLogger(__name__)

ATTACHMENT_REASONS = {
    "external_displays": "external display attached",
    "external_inputs": "external keyboard or mouse attached",
    "thunderbolt_docks": "Thunderbolt dock attached",
}


@dataclass(frozen=True)
class HardwareState:
    screen_locked: bool | None
    lid_closed: bool | None
    ac_connected: bool | None
    external_displays: frozenset[int] | None = field(default=None, repr=False)
    external_inputs: frozenset[int] | None = field(default=None, repr=False)
    thunderbolt_docks: frozenset[int] | None = field(default=None, repr=False)
    pending_attachment: str | None = field(default=None, repr=False)
    pending_startup_attachment: str | None = field(default=None, repr=False)


def read_ioreg(*args, timeout=5):
    try:
        output = subprocess.check_output(
            ["/usr/sbin/ioreg", *args, "-d", "1", "-a"],
            stderr=subprocess.DEVNULL,
            timeout=timeout,
        )
        # A successful class query may emit no plist at all when the class has no instances.
        return [] if not output and "-c" in args else plistlib.loads(output)
    except (OSError, subprocess.SubprocessError, ValueError, ExpatError):
        return None


def parse_screen_locked(root) -> bool | None:
    users = root.get("IOConsoleUsers", []) if isinstance(root, dict) else None
    if not isinstance(users, list):
        return None
    for user in users:
        if isinstance(user, dict) and user.get("kCGSSessionOnConsoleKey"):
            return bool(user.get("CGSSessionScreenIsLocked", False))
    return True


def parse_first_bool(entries, key: str) -> bool | None:
    if isinstance(entries, list) and entries and isinstance(entries[0], dict):
        value = entries[0].get(key)
        if isinstance(value, bool):
            return value
    return None


def read_attachments(class_name: str, matches: Callable[[dict], bool | None], *, timeout=5) -> frozenset[int] | None:
    entries = read_ioreg("-r", "-c", class_name, timeout=timeout)
    if not isinstance(entries, list):
        return None
    attached = set()
    for entry in entries:
        if not isinstance(entry, dict):
            return None
        matched = matches(entry)
        if matched is None:
            return None
        if matched:
            entry_id = entry.get("IORegistryEntryID")
            if type(entry_id) is not int:
                return None
            attached.add(entry_id)
    return frozenset(attached)


def is_external_input(entry: dict) -> bool:
    if entry.get("Built-In") or entry.get("Transport") not in (
        "USB",
        "Bluetooth",
        "Bluetooth Low Energy",
        "BluetoothLowEnergy",
    ):
        return False
    return has_input_usage(entry)


def has_input_usage(entry: dict, usages=KEYBOARD_MOUSE_USAGES) -> bool:
    # Composite interfaces can list a matching collection in the usage pairs instead of the primary usage.
    if (entry.get("PrimaryUsagePage"), entry.get("PrimaryUsage")) in usages:
        return True
    pairs = entry.get("DeviceUsagePairs")
    return isinstance(pairs, list) and any(
        isinstance(pair, dict) and (pair.get("DeviceUsagePage"), pair.get("DeviceUsage")) in usages
        for pair in pairs
    )


def is_external_switch(entry: dict) -> bool:
    route = entry.get("Route String")
    return type(route) is int and route > 0  # Route zero is the host controller.


def read_active_console_lock() -> bool | None:
    root = read_ioreg("-n", "Root", timeout=1)
    users = root.get("IOConsoleUsers") if isinstance(root, dict) else None
    if not isinstance(users, list) or not all(isinstance(user, dict) for user in users):
        return None
    active = [user for user in users if user.get("kCGSSessionOnConsoleKey") in (True, 1)]
    if len(active) != 1:
        return None
    user = active[0]
    if user.get("kCGSSessionUserIDKey") != os.getuid() or user.get("kCGSSessionLoginDoneKey") not in (True, 1):
        return None
    # The lock flag can be absent in an otherwise positively identified unlocked session.
    locked = user.get("CGSSessionScreenIsLocked", False)
    return bool(locked) if type(locked) in (bool, int) and locked in (0, 1) else None


def read_hardware_state() -> HardwareState:
    return HardwareState(
        lid_closed=parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState"), "AppleClamshellState"),
        ac_connected=parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery"), "ExternalConnected"),
        external_displays=read_attachments("DCPAVServiceProxy", lambda entry: entry.get("Location") == "External"),
        external_inputs=read_attachments("IOHIDInterface", is_external_input),
        thunderbolt_docks=read_attachments("IOThunderboltSwitch", is_external_switch),
        screen_locked=read_screen_locked(),
    )


def read_away_hardware() -> HardwareState | None:
    def display(entry):
        location = entry.get("Location")
        return location == "External" if location in ("External", "Embedded", "Internal") else None

    def input_device(entry):
        transport = entry.get("Transport")
        if transport in PHYSICAL_TRANSPORTS and not (
            type(entry.get("PrimaryUsagePage")) is int
            and type(entry.get("PrimaryUsage")) is int
            or isinstance(entry.get("DeviceUsagePairs"), list)
        ):
            return None
        if not has_input_usage(entry, AWAY_INPUT_USAGES):
            return False
        return transport in PHYSICAL_TRANSPORTS if isinstance(transport, str) else None

    if read_active_console_lock() is not False:
        return None
    if parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState", timeout=1), "AppleClamshellState") is not True:
        return None
    if parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery", timeout=1), "ExternalConnected") is not True:
        return None
    displays = read_attachments("DCPAVServiceProxy", display, timeout=1)
    if not displays:
        return None
    inputs = read_attachments("IOHIDInterface", input_device, timeout=1)
    if inputs is None:
        return None
    docks = read_attachments(
        "IOThunderboltSwitch",
        lambda e: is_external_switch(e) if type(e.get("Route String")) is int else None,
        timeout=1,
    )
    if docks is None:
        return None
    return HardwareState(False, True, True, displays, inputs, docks)


def evaluate_transition(prev: HardwareState | None, curr: HardwareState) -> tuple[HardwareState, str | None]:
    state = (
        curr
        if prev is None
        else replace(
            prev,
            **{key: value for key, value in vars(curr).items() if value is not None},
        )
    )
    attachment_reason = state.pending_attachment
    startup_reason = state.pending_startup_attachment
    for key, reason in ATTACHMENT_REASONS.items():
        before = getattr(prev, key, None)
        after = getattr(curr, key)
        if not after:
            continue
        if before is None:
            startup_reason = startup_reason or reason
        elif after - before:
            attachment_reason = attachment_reason or reason
    # First observations need a closed lid; later additions do not.
    if state.lid_closed is True:
        attachment_reason = attachment_reason or startup_reason
    if state.lid_closed is not None or curr.screen_locked is True or attachment_reason is not None:
        startup_reason = None
    # Remember additions across an unknown console state until we can decide whether to lock.
    state = replace(
        state,
        pending_attachment=attachment_reason if curr.screen_locked is None else None,
        pending_startup_attachment=startup_reason,
    )
    # Remember hardware changes while locked, but don't act on them when the user unlocks.
    if curr.screen_locked is not False:
        return state, None
    if prev is not None:
        if prev.lid_closed is True and curr.lid_closed is False:
            return state, "lid opened"
        if prev.ac_connected is True and curr.ac_connected is False:
            return state, "AC power disconnected"
    return state, attachment_reason


def request_screen_lock() -> None:
    login = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    bind(ctypes.CDLL(login), "SACLockScreenImmediate", None)()


def lock_screen() -> None:
    try:
        request_screen_lock()
    except (OSError, AttributeError, ctypes.ArgumentError) as exc:
        LOGGER.warning("Screen lock unavailable (%s); putting the display to sleep", exc)
        try:
            subprocess.run(["/usr/bin/pmset", "displaysleepnow"], check=True, timeout=5)
        except (OSError, subprocess.SubprocessError) as exc:
            LOGGER.error("Could not put the display to sleep: %s", exc)


def read_screen_locked() -> bool | None:
    return parse_screen_locked(read_ioreg("-n", "Root"))


class PhysicalIdle:
    def __init__(self, seconds: int, *, dry_run: bool) -> None:
        self.seconds = seconds
        self.dry_run = dry_run
        self.last_input = time.monotonic()
        self.was_locked = False

    def check_console(self) -> bool:
        locked = read_screen_locked()
        if locked is None:
            return False
        was_locked, self.was_locked = self.was_locked, locked
        if was_locked and not locked:
            # Authentication (including Touch ID) may not deliver a HID value.
            self.last_input = time.monotonic()
        return not (was_locked or locked)

    def input(self) -> None:
        now = time.monotonic()
        elapsed = now - self.last_input
        self.last_input = now  # Consume the idle interval before checking or locking.
        if elapsed >= self.seconds and self.check_console():
            LOGGER.info("%s: physical input resumed after idle", "Would lock" if self.dry_run else "Locking")
            if not self.dry_run:
                lock_screen()


def bind(library, name, restype, *argtypes):
    fn = getattr(library, name)
    fn.restype = restype
    fn.argtypes = argtypes
    return fn


def drive_away(idle, run, mode, healthy) -> None:
    # Never queue more than one scan, and keep driving CFRunLoop while the scan is blocked in I/O.
    with ThreadPoolExecutor(max_workers=1) as worker:
        scan = None
        try:
            while not idle.stopped and healthy():
                if scan is None or scan.done():
                    if scan is not None:
                        scan.result()
                    scan = worker.submit(idle.tick)
                if run(mode, 1.0, False) != 3:  # kCFRunLoopRunTimedOut
                    break
            raise RuntimeError("HID monitoring stopped")
        finally:
            idle.stop()


def run_physical_idle(idle: PhysicalIdle, *, away=False) -> None:
    ptr, uint, index = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_long
    boolean, status = ctypes.c_ubyte, ctypes.c_int
    callback_type = ctypes.CFUNCTYPE(None, ptr, status, ptr, ptr)
    try:
        hid = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
        check_access = bind(hid, "IOHIDCheckAccess", uint, uint)
        if check_access(1) != 0:  # kIOHIDRequestTypeListenEvent
            raise RuntimeError(
                f"Input Monitoring not allowed for {sys.executable}. Check System Settings > Privacy & Security, "
                "then restart the LaunchAgent."
            )
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        data_create = bind(cf, "CFDataCreate", ptr, ptr, ctypes.c_char_p, index)
        plist_create = bind(cf, "CFPropertyListCreateWithData", ptr, ptr, ptr, ctypes.c_ulong, ptr, ptr)
        release = bind(cf, "CFRelease", None, ptr)
        current_loop = bind(cf, "CFRunLoopGetCurrent", ptr)()
        mode = ptr.in_dll(cf, "kCFRunLoopDefaultMode")
        run = bind(cf, "CFRunLoopRunInMode", status, ptr, ctypes.c_double, boolean)
        create = bind(hid, "IOHIDManagerCreate", ptr, ptr, uint)
        match = bind(hid, "IOHIDManagerSetDeviceMatchingMultiple", None, ptr, ptr)
        register = bind(hid, "IOHIDManagerRegisterInputValueCallback", None, ptr, callback_type, ptr)
        schedule = bind(hid, "IOHIDManagerScheduleWithRunLoop", None, ptr, ptr, ptr)
        unschedule = bind(hid, "IOHIDManagerUnscheduleFromRunLoop", None, ptr, ptr, ptr)
        open_manager = bind(hid, "IOHIDManagerOpen", status, ptr, uint)
        close = bind(hid, "IOHIDManagerClose", status, ptr, uint)
        element_of = bind(hid, "IOHIDValueGetElement", ptr, ptr)
        page_of = bind(hid, "IOHIDElementGetUsagePage", uint, ptr)
        usage_of = bind(hid, "IOHIDElementGetUsage", uint, ptr)
        relative = bind(hid, "IOHIDElementIsRelative", boolean, ptr)
        integer = bind(hid, "IOHIDValueGetIntegerValue", index, ptr)

        @callback_type
        def on_value(_context, result, _sender, value):
            if result or not value:
                if away:
                    idle.stop()
                return
            element = element_of(value)
            if not element:
                if away:
                    idle.stop()
                return
            page = page_of(element)
            # Consumer controls count only for away mode; no key or button IDs are read.
            relevant = page in (7, 9) or (away and page == 12) or (
                page in (1, 12)
                and relative(element)
                and (page, usage_of(element)) in ((1, 0x30), (1, 0x31), (1, 0x38), (12, 0x238))
            )
            if relevant and integer(value):
                idle.input()

        # Match physical controls only, not device-arrival events.
        matching = plistlib.dumps(
            [
                {"DeviceUsagePage": page, "DeviceUsage": usage, "Transport": transport}
                for page, usage in (AWAY_INPUT_USAGES if away else KEYBOARD_MOUSE_USAGES)
                for transport in PHYSICAL_TRANSPORTS
            ]
        )
        with ExitStack() as cleanup:
            data = data_create(None, matching, len(matching))
            if not data:
                raise RuntimeError("could not create HID matching data")
            cleanup.callback(release, data)
            matches = plist_create(None, data, 0, None, None)
            if not matches:
                raise RuntimeError("could not parse HID matches")
            cleanup.callback(release, matches)
            manager = create(None, 0)
            if not manager:
                raise RuntimeError("could not create HID manager")
            cleanup.callback(release, manager)
            match(manager, matches)
            register(manager, on_value, None)  # Keep the callback alive through the run loop.
            if away:

                @callback_type
                def on_device(_context, result, _sender, device):
                    # A hotplugged device can fail to open while other matches are still usable.
                    if result or not device:
                        idle.stop()

                bind(hid, "IOHIDManagerRegisterDeviceMatchingCallback", None, ptr, callback_type, ptr)(
                    manager, on_device, None
                )
            schedule(manager, current_loop, mode)
            cleanup.callback(unschedule, manager, current_loop, mode)
            open_result = open_manager(manager, 0)  # Observe only; do not seize devices.
            if open_result:
                raise RuntimeError(f"could not open physical HID devices ({uint(open_result).value:#010x})")
            cleanup.callback(close, manager, 0)
            if away:
                devices = bind(hid, "IOHIDManagerCopyDevices", ptr, ptr)
                count = bind(cf, "CFSetGetCount", index, ptr)

                def healthy():
                    connected = devices(manager) if check_access(1) == 0 else None
                    if not connected:
                        return False
                    try:
                        return count(connected) > 0
                    finally:
                        release(connected)

                drive_away(idle, run, mode, healthy)
                return
            while True:
                idle.check_console()  # Notice native lock/unlock even without any input values.
                if run(mode, 1.0, False) != 3:  # kCFRunLoopRunTimedOut
                    raise RuntimeError("HID run loop stopped")
    except (OSError, AttributeError, ValueError, ctypes.ArgumentError, RuntimeError) as exc:
        if away and idle.stopped:
            raise
        LOGGER.warning("Physical idle monitoring unavailable: %s", exc)


def load_away():
    # The LaunchAgent uses -I -S and never imports from the working directory.
    return runpy.run_path(str(Path(__file__).with_name("tamper-lock-away.py")))


def run_auto_away(seconds: int) -> None:
    away = load_away()
    idle = away["AwayIdle"](
        seconds,
        away["DisplayControl"](),
        Path.home() / "Library/Application Support/tamper-lock-pending",
        hardware=read_away_hardware,
        console=read_active_console_lock,
        lock=request_screen_lock,
    )

    def terminate(_signum, _frame):
        # Cancel forward changes and request a lock before waiting for any worker I/O.
        idle.stop()

    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        idle.restore()  # Try recovery first, independently of Input Monitoring.
        try:
            if not idle.stopped:
                run_physical_idle(idle, away=True)
            # If HID monitoring was unavailable, still retry deferred recovery once the console locks.
            while not idle.stopped and not idle.restore():
                time.sleep(5)
        finally:
            idle.finish()
    except away["IO_ERRORS"] + (ValueError,):
        LOGGER.warning("Automatic-away monitoring or recovery failed; launchd will retry")
        raise SystemExit(1) from None
    finally:
        signal.signal(signal.SIGTERM, previous)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="read and log state once without locking")
    parser.add_argument("--dry-run", action="store_true", help="log state and triggers without locking")
    parser.add_argument("--physical-idle-seconds", type=int, help="lock on physical input after this much idle time")
    parser.add_argument("--auto-away", action="store_true", help="enable the guarded docked-M5 display handoff")
    args = parser.parse_args()
    if args.auto_away and args.physical_idle_seconds is None:
        parser.error("--auto-away requires --physical-idle-seconds")
    observe_only = args.once or args.dry_run
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    if args.physical_idle_seconds is not None:
        if args.physical_idle_seconds <= 0:
            parser.error("--physical-idle-seconds must be positive")
        if args.once:
            LOGGER.info("Physical idle mode: screen_locked=%s", read_screen_locked())
        elif args.auto_away and not observe_only:
            run_auto_away(args.physical_idle_seconds)
        else:
            run_physical_idle(PhysicalIdle(args.physical_idle_seconds, dry_run=args.dry_run))
        return

    prev = None
    while True:
        curr = read_hardware_state()
        prev, reason = evaluate_transition(prev, curr)
        if observe_only:
            counts = {}
            for key in ATTACHMENT_REASONS:
                devices = getattr(curr, key)
                counts[key] = None if devices is None else len(devices)
            LOGGER.info("%s attachment_counts=%s", curr, counts)
        if reason:
            LOGGER.info("%s: %s", "Would lock" if observe_only else "Locking", reason)
            if not observe_only:
                lock_screen()
        if args.once:
            return
        time.sleep(1)


if __name__ == "__main__":
    main()
