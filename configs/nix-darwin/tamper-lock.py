"""Lock a headless Mac on lid open, AC disconnect, or a new physical attachment."""

import argparse
import ctypes
import logging
import plistlib
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from xml.parsers.expat import ExpatError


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
        screen_locked=parse_screen_locked(read_ioreg("-n", "Root")),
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
        logging.warning("Screen lock unavailable (%s); putting the display to sleep", exc)
        try:
            subprocess.run(["/usr/bin/pmset", "displaysleepnow"], check=True, timeout=5)
        except (OSError, subprocess.SubprocessError) as exc:
            logging.error("Could not put the display to sleep: %s", exc)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="read and log state once without locking")
    parser.add_argument("--dry-run", action="store_true", help="log state and triggers without locking")
    args = parser.parse_args()
    observe_only = args.once or args.dry_run
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    prev = None
    while True:
        curr = read_hardware_state()
        prev, reason = evaluate_transition(prev, curr)
        if observe_only:
            counts = {}
            for key in ATTACHMENT_REASONS:
                devices = getattr(curr, key)
                counts[key] = None if devices is None else len(devices)
            logging.info("%s attachment_counts=%s", curr, counts)
        if reason:
            logging.info("%s: %s", "Would lock" if observe_only else "Locking", reason)
            if not observe_only:
                lock_screen()
        if args.once:
            return
        time.sleep(1)


if __name__ == "__main__":
    main()
