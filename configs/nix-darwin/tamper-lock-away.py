"""Opt-in BetterDisplay handoff; all blocking probes run off the HID loop."""

import ctypes as C
import json
import logging
import os
import subprocess
import time
from contextlib import ExitStack
from uuid import UUID

LOGGER = logging.getLogger(__name__)

APP = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
DELL = "DELL U4025QW"
VIRTUAL = "Headless"
IO_ERRORS = (OSError, subprocess.SubprocessError, RuntimeError, AttributeError, C.ArgumentError)
CONNECT_HEADLESS = VIRTUAL, True, "headless-on"
DISCONNECT_DELL = DELL, False, "dell-off"


class CommandNotStarted(RuntimeError):
    pass


class CommandRejected(RuntimeError):
    pass


def require(condition):
    if not condition:
        raise RuntimeError("away safety check failed")


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def read_boot_session():
    try:
        output = subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], stderr=subprocess.DEVNULL, timeout=1
        )
        return UUID(output.decode("ascii").strip())
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def wait_for_recovery(probe, *args):
    for _ in range(8):
        try:
            result = probe(*args)
            if result:
                return result
        except IO_ERRORS:
            pass  # BetterDisplay and CoreGraphics may temporarily disagree during a transition.
        time.sleep(0.25)
    raise RuntimeError("recovery state unconfirmed")


def bind(library, name, restype, *argtypes):
    fn = getattr(library, name)
    fn.restype, fn.argtypes = restype, argtypes
    return fn


def command(*args, permit=lambda: None):
    options = {"timeout": 2, "stderr": subprocess.DEVNULL, "stdin": subprocess.DEVNULL}
    subprocess.check_output(["/usr/bin/pgrep", "-qx", "-u", str(os.getuid()), "BetterDisplay"], **options)
    permit()
    try:
        return subprocess.check_output([APP, *args], **options)
    except (FileNotFoundError, PermissionError) as exc:
        raise CommandNotStarted("could not launch BetterDisplay CLI") from exc
    except subprocess.CalledProcessError as exc:
        if exc.returncode > 0:
            raise CommandRejected("BetterDisplay CLI rejected the command") from exc
        raise  # Signal termination and timeouts do not establish whether a write was accepted.


def connected_displays(output):
    try:
        flags = {}
        for row in json.loads(output)["results"]:
            feature, value, target = row["feature"], row["value"], row["target"]
            require(row["status"] == "succeeded" and row["operation"] == "get")
            require(feature in ("connected", "main") and type(value) is bool)
            key = target["name"], target["displayID"], target["UUID"]
            values = flags.setdefault(key, {})
            require(feature not in values)
            values[feature] = value
        active, mains = {}, []
        for (name, display_id, uuid), values in flags.items():
            if not values["connected"]:
                require(not values.get("main"))
                continue
            require(isinstance(name, str) and bool(uuid) and type(display_id) is int and display_id > 0)
            require(name not in active and display_id not in active.values())
            active[name] = display_id
            if values["main"]:
                mains.append(display_id)
        require(len(mains) == 1)
        return active, mains[0]
    except (KeyError, TypeError, ValueError) as exc:
        raise RuntimeError("unknown display topology") from exc


class DisplayControl:
    assertion = 0

    def topology(self):
        displays, main = connected_displays(command("get", "-objectType=display", "-connected", "-main", "-json"))
        cg = C.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        uint, ptr = C.c_uint32, C.POINTER(C.c_uint32)
        # A connected display record is not necessarily an active, usable desktop (e.g. mirroring).
        ids, count = (uint * 32)(), uint()
        require(bind(cg, "CGGetActiveDisplayList", C.c_int, uint, ptr, ptr)(len(ids), ids, C.byref(count)) == 0)
        require(count.value < len(ids) and set(ids[: count.value]) == set(displays.values()))
        require(bind(cg, "CGMainDisplayID", uint)() == main)
        for feature in ("CGDisplayPixelsWide", "CGDisplayPixelsHigh"):
            size = bind(cg, feature, C.c_size_t, uint)
            require(all(size(display_id) > 0 for display_id in displays.values()))
        return displays, next(name for name, display_id in displays.items() if display_id == main)

    def virtual_connected(self):
        result = command("get", "-objectType=virtualScreen", f"-name={VIRTUAL}", "-connected").strip()
        require(result in (b"on", b"off"))
        return result == b"on"

    def set_connected(self, name, on, permit):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        self.set_feature(kind, name, f"-connected={'on' if on else 'off'}", permit)

    def set_dell_main(self, permit):
        self.set_feature("display", DELL, "-main=on", permit)

    def set_feature(self, kind, name, feature, permit):
        result = command("set", f"-objectType={kind}", f"-name={name}", feature, permit=permit)
        if result.strip() == b"Failed.":
            raise CommandRejected("BetterDisplay CLI rejected the write")
        require(b"Failed." not in result)  # A mixed reply does not establish whether the write applied.

    def acquire(self):
        self.io = C.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
        self.cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        ptr, uint = C.c_void_p, C.c_uint32
        create = bind(self.io, "IOPMAssertionCreateWithName", C.c_int, ptr, uint, ptr, C.POINTER(uint))
        assertion = uint()
        with ExitStack() as cleanup:
            kind = self.string(b"PreventUserIdleDisplaySleep", cleanup)
            name = self.string(b"tamper-lock display handoff", cleanup)
            require(create(kind, 255, name, C.byref(assertion)) == 0 and assertion.value)
            self.assertion = assertion.value

    def string(self, text, cleanup):
        ptr = C.c_void_p
        value = bind(self.cf, "CFStringCreateWithCString", ptr, ptr, C.c_char_p, C.c_uint32)(None, text, 0x08000100)
        require(value)
        cleanup.callback(bind(self.cf, "CFRelease", None, ptr), value)
        return value

    def held(self):
        ptr, uint = C.c_void_p, C.c_uint32
        with ExitStack() as cleanup:
            properties = bind(self.io, "IOPMAssertionCopyProperties", ptr, uint)(self.assertion)
            if not properties:
                return False
            cleanup.callback(bind(self.cf, "CFRelease", None, ptr), properties)
            key = self.string(b"AssertLevel", cleanup)
            number = bind(self.cf, "CFDictionaryGetValue", ptr, ptr, ptr)(properties, key)
            level = C.c_int()
            read = bind(self.cf, "CFNumberGetValue", C.c_bool, ptr, C.c_long, ptr)
            return number and read(number, 9, C.byref(level)) and level.value == 255  # kCFNumberIntType

    def release(self):
        if self.assertion:
            require(bind(self.io, "IOPMAssertionRelease", C.c_int, C.c_uint32)(self.assertion) == 0)
            self.assertion = 0


class AwayIdle:
    def __init__(self, seconds, display, marker, *, hardware, console, lock, boot_session=read_boot_session):
        self.seconds, self.display, self.marker = seconds, display, marker
        self.hardware, self.console, self.lock = hardware, console, lock
        self.boot_session = boot_session
        self.last_input, self.attempt = time.monotonic(), None
        self.locked = self.baseline = self.dell = self.headless = None
        self.armed = self.tripped = self.stopped = False

    def input(self):
        previous, self.last_input = self.last_input, time.monotonic()
        if self.armed:
            self.trip()
        elif not self.stopped and self.last_input - previous >= self.seconds and self.locked is False:
            self.request_lock()

    def request_lock(self):
        try:
            self.lock()
        except IO_ERRORS:
            LOGGER.warning("Immediate automatic-away lock request failed")

    def trip(self):
        if self.armed and not self.tripped:
            self.tripped = True
            LOGGER.info("Locking: guarded display handoff ended")
            self.request_lock()

    def stop(self):
        self.stopped = True
        self.trip()

    def permit_handoff(self):
        require(not self.tripped and not self.stopped and self.last_input == self.attempt)

    def deadline_reached(self):
        return (
            self.baseline is not None
            and not self.stopped
            and self.last_input == self.attempt
            and time.monotonic() - self.attempt >= self.seconds
        )

    def check(self):
        self.permit_handoff()
        # DCP, HID and Thunderbolt entries are physical probes, never replaced by a new sample mid-handoff.
        require(self.hardware() == self.baseline and self.display.held())
        self.permit_handoff()

    def wait_for(self, old, new):
        # A CLI reply may precede the actual display transition. Only the two known layouts are admissible.
        for _ in range(6):
            self.check()
            current, _ = self.display.topology()
            if current.keys() == new.keys() and all(
                value is None or current[key] == value for key, value in new.items()
            ):
                self.check()
                return current
            require(current == old)
            time.sleep(0.2)
        raise RuntimeError("display transition did not settle")

    def settle_change(self, pending):
        pending.rmdir()
        sync_directory(self.marker)  # Make removal durable before any inverse command.

    def change_display(self, change, old, new):
        name, on, entry = change
        boot = self.boot_session()
        require(boot is not None)
        # Encode the boot session in the entry name so it is recorded atomically, before dispatch.
        pending = self.marker / f"{entry}.{boot}"

        def prepare():
            # Journal just before dispatch, after checking that BetterDisplay is running.
            self.permit_handoff()
            pending.mkdir(mode=0o700)
            try:
                sync_directory(self.marker)
                self.permit_handoff()
            except (OSError, RuntimeError):
                # The CLI cannot be invoked until prepare returns successfully.
                self.settle_change(pending)
                raise

        try:
            self.display.set_connected(name, on, prepare)
        except (CommandNotStarted, CommandRejected):
            self.trip()
            self.settle_change(pending)  # Neither case has an outstanding write, independent of the layout.
            raise
        current = self.wait_for(old, new)
        if name == VIRTUAL:
            require(self.display.virtual_connected())
        self.settle_change(pending)
        return current

    def handoff(self):
        normal = {DELL: self.dell}
        require(self.display.topology() == (normal, DELL) and not self.display.virtual_connected())
        self.check()
        self.marker.mkdir(mode=0o700)
        sync_directory(self.marker.parent)
        self.check()
        both = self.change_display(CONNECT_HEADLESS, normal, {DELL: self.dell, VIRTUAL: None})
        self.check()
        away = self.change_display(DISCONNECT_DELL, both, {VIRTUAL: both[VIRTUAL]})
        self.headless = away[VIRTUAL]
        LOGGER.info("Guarding virtual desktop")

    def require_locked(self):
        require(self.console() is True)

    def change_visible(self, name, on):
        active, _ = self.display.topology()
        return (name in active) == on and (name != VIRTUAL or self.display.virtual_connected() == on)

    def physical_main(self):
        active, main = self.display.topology()
        if DELL in active and VIRTUAL not in active and not self.display.virtual_connected():
            return main
        return None

    def restore(self) -> bool:
        try:
            self.marker.stat()
        except FileNotFoundError:
            return True
        confirmed = self.marker / "lock-confirmed"
        # A durable receipt prevents launchd from relocking an authenticated user on every failed retry.
        if confirmed.is_dir() and self.console() is not True:
            return False
        # No display sleep fallback: only an affirmative own active-console lock permits restoration.
        self.lock()
        wait_for_recovery(lambda: self.console() is True)
        confirmed.mkdir(mode=0o700, exist_ok=True)
        sync_directory(self.marker)
        changes = {entry: (name, on) for name, on, entry in (CONNECT_HEADLESS, DISCONNECT_DELL)}
        for pending in self.marker.iterdir():
            if pending == confirmed:
                continue
            entry, _, saved_boot = pending.name.partition(".")
            require(entry in changes)
            try:
                recorded = UUID(saved_boot)
            except ValueError:
                recorded = None
            current_boot = self.boot_session() if recorded is not None else None
            if current_boot is None or current_boot == recorded:
                # An agent restart alone does not rule out a delayed write.
                wait_for_recovery(self.change_visible, *changes[entry])
            self.settle_change(pending)
        try:
            current, _ = self.display.topology()
        except IO_ERRORS:
            current = {}
        if DELL not in current:
            self.display.set_connected(DELL, True, self.require_locked)
            wait_for_recovery(self.change_visible, DELL, True)
        if self.display.virtual_connected():
            self.display.set_connected(VIRTUAL, False, self.require_locked)
        if wait_for_recovery(self.physical_main) != DELL:
            # Opening the lid can keep the built-in panel main after Headless is retired.
            self.display.set_dell_main(self.require_locked)
            wait_for_recovery(lambda: self.physical_main() == DELL)
        confirmed.rmdir()
        self.marker.rmdir()
        self.locked = True
        LOGGER.info("Restored physical display after console lock")
        return True

    def cancel(self):
        self.baseline = None
        self.display.release()

    def finish(self):
        self.trip()
        try:
            self.cancel()
        finally:
            if self.restore() and self.armed:
                self.locked, self.armed, self.tripped = True, False, False

    def tick(self):
        can_preflight = not self.armed and self.baseline is None and self.restore()
        try:
            if self.armed:
                self.check()
                require(self.display.topology() == ({VIRTUAL: self.headless}, VIRTUAL))
                self.permit_handoff()
                return

            if self.baseline is not None:
                self.armed = self.deadline_reached()  # Protect the deadline before making any more probes.
                self.check()
                if self.armed:
                    self.handoff()
                return

            locked = self.console()
            if locked is False and self.locked is True:
                self.last_input = time.monotonic()
            if locked is not None or self.locked is not True:
                self.locked = locked
            epoch = self.last_input
            remaining = self.seconds - (time.monotonic() - epoch)
            if can_preflight and locked is False and self.attempt != epoch and 0 < remaining <= 15 and not self.stopped:
                self.attempt = epoch
                state = self.hardware()
                require(state is not None)
                normal, main = self.display.topology()
                require(normal.keys() == {DELL} and main == DELL and not self.display.virtual_connected())
                self.permit_handoff()
                require(self.hardware() == state and time.monotonic() - epoch < self.seconds)
                self.permit_handoff()
                self.display.acquire()
                self.baseline, self.dell = state, normal[DELL]
                self.check()
        except IO_ERRORS:
            if self.armed or self.deadline_reached():  # A probe begun before the deadline can fail after it.
                self.armed = True
                self.finish()
            else:
                self.cancel()
