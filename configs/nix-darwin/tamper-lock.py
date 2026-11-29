"""Lock a headless Mac when the lid opens or AC power is disconnected."""

import argparse
import ctypes
import logging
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


def read_hardware_state() -> HardwareState:
    return HardwareState(
        screen_locked=parse_screen_locked(read_ioreg("-n", "Root")),
        lid_closed=parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState"), "AppleClamshellState"),
        ac_connected=parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery"), "ExternalConnected"),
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
    parser.add_argument("--once", action="store_true", help="read and log state once")
    parser.add_argument("--dry-run", action="store_true", help="log state and triggers without locking")
    args = parser.parse_args()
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
        time.sleep(1)


if __name__ == "__main__":
    main()
