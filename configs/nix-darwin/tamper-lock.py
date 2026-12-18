"""Lock on headless hardware changes or, in physical-idle mode, on resumed input."""

import argparse
import ctypes
import logging
import plistlib
import subprocess
import sys
import time
from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import dataclass, field, replace
from xml.parsers.expat import ExpatError

logger = logging.getLogger(__name__)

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


def read_ioreg(*args):
    try:
        output = subprocess.check_output(
            ["/usr/sbin/ioreg", *args, "-d", "1", "-a"], stderr=subprocess.DEVNULL, timeout=5,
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


def read_screen_locked() -> bool | None:
    return parse_screen_locked(read_ioreg("-n", "Root"))


def parse_first_bool(entries, key: str) -> bool | None:
    if isinstance(entries, list) and entries and isinstance(entries[0], dict):
        value = entries[0].get(key)
        if isinstance(value, bool):
            return value
    return None


def read_attachments(class_name: str, matches: Callable[[dict], bool]) -> frozenset[int] | None:
    entries = read_ioreg("-r", "-c", class_name)
    if not isinstance(entries, list):
        return None
    attached = set()
    for entry in entries:
        if not isinstance(entry, dict):
            return None
        if matches(entry):
            entry_id = entry.get("IORegistryEntryID")
            if type(entry_id) is not int:
                return None
            attached.add(entry_id)
    return frozenset(attached)


def is_external_input(entry: dict) -> bool:
    if entry.get("Built-In") or entry.get("Transport") not in ("USB", "Bluetooth", "Bluetooth Low Energy", "BluetoothLowEnergy"):
        return False
    # Generic Desktop usage 2 is a mouse and 6 is a keyboard; composite interfaces can list either in usage pairs.
    if entry.get("PrimaryUsagePage") == 1 and entry.get("PrimaryUsage") in (2, 6):
        return True
    pairs = entry.get("DeviceUsagePairs")
    return isinstance(pairs, list) and any(
        isinstance(pair, dict) and pair.get("DeviceUsagePage") == 1 and pair.get("DeviceUsage") in (2, 6)
        for pair in pairs
    )


def is_external_switch(entry: dict) -> bool:
    route = entry.get("Route String")
    return type(route) is int and route > 0  # Route zero is the host controller.


def read_hardware_state() -> HardwareState:
    return HardwareState(
        lid_closed=parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState"), "AppleClamshellState"),
        ac_connected=parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery"), "ExternalConnected"),
        external_displays=read_attachments("DCPAVServiceProxy", lambda entry: entry.get("Location") == "External"),
        external_inputs=read_attachments("IOHIDInterface", is_external_input),
        thunderbolt_docks=read_attachments("IOThunderboltSwitch", is_external_switch),
        screen_locked=read_screen_locked(),
    )


def evaluate_transition(prev: HardwareState | None, curr: HardwareState) -> tuple[HardwareState, str | None]:
    state = curr if prev is None else replace(
        prev, **{key: value for key, value in vars(curr).items() if value is not None},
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


def lock_screen() -> None:
    login = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    try:
        lock = ctypes.CDLL(login).SACLockScreenImmediate
        lock.argtypes = ()
        lock.restype = None
        lock()
    except (OSError, AttributeError, ctypes.ArgumentError) as exc:
        logger.warning("Screen lock unavailable (%s); putting the display to sleep", exc)
        try:
            subprocess.run(["/usr/bin/pmset", "displaysleepnow"], check=True, timeout=5)
        except (OSError, subprocess.SubprocessError) as exc:
            logger.error("Could not put the display to sleep: %s", exc)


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
            logger.info("%s: physical input resumed after idle", "Would lock" if self.dry_run else "Locking")
            if not self.dry_run:
                lock_screen()


def bind(library, name, restype, *argtypes):
    fn = getattr(library, name)
    fn.restype = restype
    fn.argtypes = argtypes
    return fn


def run_physical_idle(idle: PhysicalIdle) -> None:
    ptr, uint, index = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_long
    boolean, status = ctypes.c_ubyte, ctypes.c_int
    callback_type = ctypes.CFUNCTYPE(None, ptr, status, ptr, ptr)
    try:
        hid = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
        if bind(hid, "IOHIDCheckAccess", uint, uint)(1) != 0:  # kIOHIDRequestTypeListenEvent
            raise RuntimeError("Input Monitoring not allowed")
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
        logical_min = bind(hid, "IOHIDElementGetLogicalMin", index, ptr)
        logical_max = bind(hid, "IOHIDElementGetLogicalMax", index, ptr)
        conforms_to = bind(hid, "IOHIDDeviceConformsTo", boolean, ptr, uint, uint)
        integer = bind(hid, "IOHIDValueGetIntegerValue", index, ptr)

        @callback_type
        def on_value(_context, result, device, value):
            if result or not value:
                return
            element = element_of(value)
            page = page_of(element)
            # Check only for a nonzero press/motion; never fetch keyboard or button identities.
            if page in (1, 12) and relative(element):
                relevant = (page, usage_of(element)) in ((1, 0x30), (1, 0x31), (1, 0x38), (12, 0x238))
            elif page == 12:
                # IOKit exposes individual Consumer Control presses as binary elements, even in array reports.
                relevant = (
                    logical_min(element) == 0 and logical_max(element) == 1
                    and device and conforms_to(device, 1, 6)
                )
            else:
                relevant = page in (7, 9)
            if relevant and integer(value):
                idle.input()

        criteria = [
            {"DeviceUsagePage": 1, "DeviceUsage": usage, "Transport": transport}
            for usage in (2, 6)
            for transport in ("USB", "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy", "FIFO", "SPI")
        ]
        # Match Karabiner's forwarded hardware input, without accepting virtual devices generally.
        # The driver publishes fixed serial strings for these interfaces, independent of its version.
        criteria += [
            {
                "DeviceUsagePage": 1, "DeviceUsage": usage, "Manufacturer": "pqrs.org",
                "SerialNumber": f"pqrs.org:Karabiner-DriverKit-VirtualHID{kind}",
            }
            for usage, kind in ((2, "Pointing"), (6, "Keyboard"))
        ]
        matching = plistlib.dumps(criteria)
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
            schedule(manager, current_loop, mode)
            cleanup.callback(unschedule, manager, current_loop, mode)
            # A device seized by another process does not prevent input from other devices.
            exclusive_access = status(0xE00002C5).value  # kIOReturnExclusiveAccess
            if open_manager(manager, 0) not in (0, exclusive_access):  # Observe only; do not seize devices.
                raise RuntimeError("could not open HID manager")
            cleanup.callback(close, manager, 0)
            while True:
                idle.check_console()  # Notice native lock/unlock even without any input values.
                if run(mode, 1.0, False) != 3:  # kCFRunLoopRunTimedOut
                    raise RuntimeError("HID run loop stopped")
    except (OSError, AttributeError, ValueError, ctypes.ArgumentError, RuntimeError) as exc:
        logger.warning(
            "Physical idle monitoring unavailable (%s). Check Input Monitoring for %s "
            "in System Settings > Privacy & Security, then restart the LaunchAgent.", exc, sys.executable,
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="read and log state once without locking")
    parser.add_argument("--dry-run", action="store_true", help="log state and triggers without locking")
    parser.add_argument("--physical-idle-seconds", type=int, help="lock on physical input after this much idle time")
    args = parser.parse_args()
    observe_only = args.once or args.dry_run
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    if args.physical_idle_seconds is not None:
        if args.physical_idle_seconds <= 0:
            parser.error("--physical-idle-seconds must be positive")
        if args.once:
            logger.info("Physical idle mode: screen_locked=%s", read_screen_locked())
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
            logger.info("%s attachment_counts=%s", curr, counts)
        if reason:
            logger.info("%s: %s", "Would lock" if observe_only else "Locking", reason)
            if not observe_only:
                lock_screen()
        if args.once:
            return
        time.sleep(1)


if __name__ == "__main__":
    main()
