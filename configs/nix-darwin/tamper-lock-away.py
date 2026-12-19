"""Opt-in BetterDisplay handoff; all blocking probes run off the HID loop."""

import ctypes as C
import json
import logging
import os
import subprocess
import time
from contextlib import ExitStack
from pathlib import Path
from tempfile import NamedTemporaryFile
from threading import RLock

LOGGER = logging.getLogger(__name__)

APP = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
DELL = "DELL U4025QW"
VIRTUAL = "Headless"
# A single intent separates an owed lock from layout recovery or supervised recovery.
AFTER_LOCK = {"lock": None, "handoff": "deferred", "pending": "supervised"}
OWE_LOCK = {intent: owed for owed, intent in AFTER_LOCK.items()}
IO_ERRORS = (OSError, subprocess.SubprocessError, RuntimeError, AttributeError, C.ArgumentError)


class CLINotLaunched(RuntimeError):
    pass


def require(condition, reason="away safety check failed"):
    if not condition:
        raise RuntimeError(reason)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def wait_for(probe, on_error=lambda: None):
    for _ in range(6):
        try:
            if result := probe():
                return result
        except IO_ERRORS:
            on_error()  # BetterDisplay and CoreGraphics may briefly disagree during a transition.
        time.sleep(0.2)
    raise RuntimeError("expected console or display state not observed")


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
        raise CLINotLaunched("could not launch BetterDisplay CLI") from exc


def connected_displays(output):
    active = {}
    try:
        for row in json.loads(output)["results"]:
            require((row["operation"], row["feature"], row["status"]) == ("get", "connected", "succeeded"))
            require(type(row["value"]) is bool)
            if row["value"]:
                target = row["target"]
                name, display_id = target["name"], target["displayID"]
                require(isinstance(name, str) and type(display_id) is int and display_id > 0)
                require(name not in active and display_id not in active.values())
                active[name] = display_id
    except (KeyError, TypeError, ValueError) as exc:
        raise RuntimeError("unknown display topology") from exc
    return active


class DisplayControl:
    assertion = 0

    def topology(self):
        displays = connected_displays(command("get", "-objectType=display", "-connected", "-json"))
        cg = C.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        uint, ptr = C.c_uint32, C.POINTER(C.c_uint32)
        # A connected display record is not necessarily an active, usable desktop (e.g. mirroring).
        ids, count = (uint * 32)(), uint()
        require(bind(cg, "CGGetActiveDisplayList", C.c_int, uint, ptr, ptr)(len(ids), ids, C.byref(count)) == 0)
        require(count.value < len(ids) and set(ids[: count.value]) == set(displays.values()))
        main = bind(cg, "CGMainDisplayID", uint)()
        require(main in displays.values())
        for feature in ("CGDisplayPixelsWide", "CGDisplayPixelsHigh"):
            size = bind(cg, feature, C.c_size_t, uint)
            require(all(size(display_id) > 0 for display_id in displays.values()))
        return displays, next(name for name, display_id in displays.items() if display_id == main)

    def connected(self, name):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        output = command("get", f"-objectType={kind}", f"-name={name}", "-connected").strip()
        require(output in (b"on", b"off"), f"cannot determine whether {name} is connected")
        return output == b"on"

    def set(self, name, feature, permit):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        output = command("set", f"-objectType={kind}", f"-name={name}", feature, permit=permit)
        require(b"Failed." not in output, f"BetterDisplay did not confirm {name} {feature}")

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
    def __init__(self, seconds, display, marker, *, hardware, console, lock):
        self.seconds, self.display, self.marker = seconds, display, marker
        self.hardware, self.console, self.lock = hardware, console, lock
        # The trip path checks ownership without waiting on the display worker.
        self.gate = RLock()
        self.last_input = time.monotonic()
        self.protect = self.tripped = self.requested = self.stopped = False
        self.attempt = self.notice = None
        self.was_locked = False

    def input(self):
        with self.gate:
            now = time.monotonic()
            if self.protect and now - self.last_input >= self.seconds:
                self.trip()
            self.last_input = now

    def trip(self):
        with self.gate:
            if not self.tripped:
                self.tripped, self.protect = True, False
                self.retry_lock()

    def retry_lock(self):
        with self.gate:
            if self.tripped and not self.requested:
                try:
                    if self.console() is not None:
                        self.lock()
                        self.requested = True  # A native return is not yet a lock confirmation.
                except IO_ERRORS:
                    LOGGER.warning("Immediate automatic-away lock request failed")

    def stop(self):
        with self.gate:
            self.stopped = True
            if self.protect and time.monotonic() - self.last_input >= self.seconds:
                self.trip()

    def record(self, intent):
        # Replace one file atomically, flushing both the contents and the directory entry before dispatch.
        if intent is None:
            self.marker.unlink()
        else:
            with NamedTemporaryFile(dir=self.marker.parent, delete=False) as tmp:
                try:
                    tmp.write(intent.encode("ascii"))
                    tmp.flush()
                    os.fsync(tmp.fileno())
                    os.replace(tmp.name, self.marker)
                finally:
                    Path(tmp.name).unlink(missing_ok=True)
        sync_directory(self.marker.parent)

    def change(self, name, feature, observed, *, permit, check=None):
        intent, pending = ("handoff", "pending") if check else ("deferred", "supervised")

        def prepare():
            permit()
            self.record(pending)
            try:
                permit()
            except IO_ERRORS:  # Never dispatched.
                self.record(intent)
                raise

        try:
            self.display.set(name, feature, prepare)
        except CLINotLaunched:
            self.record(intent)
            raise

        def probe():
            if check:
                try:
                    check()
                except IO_ERRORS:
                    self.trip()  # Still observe any write already dispatched before attempting recovery.
            return observed()

        result = wait_for(probe, self.trip if check else lambda: None)
        self.record(intent)  # A successful CLI reply alone doesn't prove the transition.
        return result

    def guard(self, epoch):
        # One worker keeps the baseline and layouts local for the entire handoff.
        deadline = epoch + self.seconds

        def permit():
            require(not self.stopped and not self.tripped and self.last_input == epoch, "handoff cancelled")

        def check():
            permit()
            require(self.hardware() == baseline and self.display.held(), "dock, console or assertion changed")
            permit()

        try:
            baseline = self.hardware()
            normal, main = self.display.topology()
            require(baseline is not None and normal.keys() == {DELL} and main == DELL)
            require(not self.display.connected(VIRTUAL) and time.monotonic() < deadline)
            permit()
            self.display.acquire()
            while (remaining := deadline - time.monotonic()) > 0:
                check()
                time.sleep(min(1, remaining))
            check()
            require(self.display.topology() == (normal, DELL) and not self.display.connected(VIRTUAL))
            self.record("handoff")

            def both():
                active, _ = self.display.topology()
                if active == normal:
                    return None
                require(active.keys() == {DELL, VIRTUAL} and active[DELL] == normal[DELL])
                return active if self.display.connected(VIRTUAL) else None

            displays = self.change(VIRTUAL, "-connected=on", both, check=check, permit=permit)
            only_virtual = ({VIRTUAL: displays[VIRTUAL]}, VIRTUAL)

            def virtual_only():
                layout = self.display.topology()
                if layout == only_virtual:
                    return True
                require(layout[0] == displays)
                return False

            def can_disconnect():
                require(self.display.topology()[0] == displays, "virtual desktop no longer usable")
                permit()

            check()
            self.change(DELL, "-connected=off", virtual_only, check=check, permit=can_disconnect)
            LOGGER.info("Guarding virtual desktop")
            while True:
                check()
                require(self.display.topology() == only_virtual)
                time.sleep(1)
        except IO_ERRORS as exc:
            with self.gate:
                if self.last_input == epoch and time.monotonic() >= deadline:
                    self.trip()
            LOGGER.debug("Automatic-away preflight or handoff ended: %s", exc)
        finally:
            self.display.release()

    def require_locked(self):
        require(self.console() is True, "own active console lock not confirmed")

    def read_intent(self):
        try:
            return self.marker.read_text(encoding="ascii")
        except FileNotFoundError:
            return None
        except (UnicodeError, IsADirectoryError):
            return "unknown"

    def lock_owed(self):
        return self.read_intent() in AFTER_LOCK

    def restore(self, *, requested=False):
        intent = self.read_intent()
        if intent is None:
            return True
        try:
            confirmed = False
            if intent in AFTER_LOCK:
                with self.gate:
                    self.protect = False
                if self.console() is None:
                    return False  # Keep the obligation when our active session is unknown.
                if not requested:
                    self.lock()
                wait_for(lambda: self.console() is True)
                confirmed = self.was_locked = True
                intent = AFTER_LOCK[intent]
                self.record(intent)
                if intent is None:
                    return True  # Lock-only obligation; never touch displays.
            require(intent == "deferred", "supervised recovery required; see the nix-darwin README")
            if not confirmed and self.console() is not True:
                return False  # Do not force a recovery lock on an authenticated user.
            with self.gate:
                self.protect = False
                self.was_locked = True

            def before_write():
                nonlocal confirmed
                self.require_locked()
                if not confirmed:
                    # A later positive flag may only be the saver grace; request an immediate lock again.
                    self.lock()
                    wait_for(lambda: self.console() is True)
                    confirmed = True

            def usable_dell():
                return DELL in self.display.topology()[0]

            def virtual_off():
                return VIRTUAL not in self.display.topology()[0] and not self.display.connected(VIRTUAL)

            def locked_dell():
                require(usable_dell(), "Dell not usable")
                before_write()

            if not self.display.connected(DELL):
                self.change(DELL, "-connected=on", usable_dell, permit=before_write)
            if not virtual_off():
                self.change(VIRTUAL, "-connected=off", virtual_off, permit=locked_dell)
            if self.display.topology()[1] != DELL:
                self.change(DELL, "-main=on", lambda: self.display.topology()[1] == DELL, permit=locked_dell)
            require(self.display.topology()[1] == DELL and virtual_off())
            self.record(None)
            LOGGER.info("Restored physical display after console lock")
            return True
        except IO_ERRORS as exc:
            message = str(exc)
            if self.notice != message:
                LOGGER.warning("Automatic-away recovery: %s", message)
                self.notice = message
            return False

    def finish(self):
        with self.gate:
            self.protect = False
            tripped = self.tripped
        if tripped:
            intent = self.read_intent()
            if intent in OWE_LOCK:
                self.record(OWE_LOCK[intent])
        with self.gate:
            requested = self.requested
            self.tripped = self.requested = False  # The worker owns the durable obligation now.
        self.restore(requested=requested)
        with self.gate:
            self.last_input = time.monotonic()
            self.was_locked = True  # Authentication need not deliver any observed HID value.

    def tick(self):
        if not self.stopped and not self.tripped:
            can_handoff = self.restore()
            locked = self.console()
            with self.gate:
                if locked is False and self.was_locked:
                    self.last_input = time.monotonic()
                if locked is not None:
                    self.was_locked = locked
                self.protect = locked is False and not self.stopped and not self.tripped
                epoch = self.last_input
            remaining = self.seconds - (time.monotonic() - epoch)
            if can_handoff and self.protect and self.attempt != epoch and 0 < remaining <= 15:
                self.attempt = epoch
                self.guard(epoch)
        if self.tripped:
            self.finish()
