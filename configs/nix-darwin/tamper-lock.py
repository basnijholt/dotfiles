"""Lock a headless Mac when someone opens the lid, unplugs power, or attaches a display."""

import argparse
import ctypes
import logging
import math
import plistlib
import subprocess
import time
from dataclasses import dataclass, replace
from xml.parsers.expat import ExpatError


@dataclass(frozen=True)
class HardwareState:
    screen_locked: bool | None
    lid_closed: bool | None
    ac_connected: bool | None
    external_displays: frozenset[int] | None


def read_ioreg(*args):
    try:
        return plistlib.loads(subprocess.check_output(
            ["/usr/sbin/ioreg", *args, "-d", "1", "-a"], stderr=subprocess.DEVNULL, timeout=5,
        ))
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


def parse_external_displays(entries) -> frozenset[int] | None:
    if not isinstance(entries, list):
        return None
    displays = []
    for entry in entries:
        if not isinstance(entry, dict):
            return None
        # Neither the built-in panel nor BetterDisplay's virtual displays have a hardware Transport.
        transport = entry.get("Transport")
        if not isinstance(transport, dict) or not transport:
            continue
        ends = (str(transport.get(end, "")).strip().casefold() for end in ("Upstream", "Downstream"))
        if any(end in ("internal", "embedded", "edp") for end in ends):
            continue
        entry_id = entry.get("IORegistryEntryID")
        if type(entry_id) is not int:
            return None
        displays.append(entry_id)
    return frozenset(displays)


def read_hardware_state() -> HardwareState:
    return HardwareState(
        screen_locked=parse_screen_locked(read_ioreg("-n", "Root")),
        lid_closed=parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState"), "AppleClamshellState"),
        ac_connected=parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery"), "ExternalConnected"),
        external_displays=parse_external_displays(read_ioreg("-r", "-k", "DisplayAttributes")),
    )


def evaluate_transition(prev: HardwareState | None, curr: HardwareState) -> tuple[HardwareState, str | None]:
    if prev is None:
        return curr, None
    state = replace(prev, **{key: value for key, value in vars(curr).items() if value is not None})
    # Remember hardware changes while locked, but don't act on them when the user unlocks.
    if curr.screen_locked is not False:
        return state, None
    if prev.lid_closed is True and curr.lid_closed is False:
        return state, "lid opened"
    if prev.ac_connected is True and curr.ac_connected is False:
        return state, "AC power disconnected"
    before, after = prev.external_displays, curr.external_displays
    if before is not None and after is not None and after - before:
        return state, "external display attached"
    return state, None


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
    parser.add_argument("--interval", type=float, default=1.0, help="seconds between polls (default: %(default)s)")
    parser.add_argument("--once", action="store_true", help="read and log state once")
    parser.add_argument("--dry-run", action="store_true", help="log state and triggers without locking")
    args = parser.parse_args()
    if not math.isfinite(args.interval) or args.interval <= 0:
        parser.error("--interval must be a positive finite number")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    prev = None
    while True:
        curr = read_hardware_state()
        prev, reason = evaluate_transition(prev, curr)
        if args.once or args.dry_run:
            logging.info("%s", curr)
        if reason:
            logging.info("%s: %s", "Would lock" if args.dry_run else "Locking", reason)
            if not args.dry_run:
                lock_screen()
        if args.once:
            return
        time.sleep(args.interval)


if __name__ == "__main__":
    main()
