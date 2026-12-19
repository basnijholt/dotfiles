"""Opt-in BetterDisplay handoff; all blocking probes run off the HID loop."""

import ctypes as C
import json
import logging
import os
import subprocess
import time
from contextlib import ExitStack

LOGGER = logging.getLogger(__name__)

APP = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
DELL = "DELL U4025QW"
VIRTUAL = "Headless"
IO_ERRORS = (OSError, subprocess.SubprocessError, RuntimeError, AttributeError, C.ArgumentError)


def require(condition):
    if not condition:
        raise RuntimeError("away safety check failed")


def bind(library, name, restype, *argtypes):
    fn = getattr(library, name)
    fn.restype, fn.argtypes = restype, argtypes
    return fn


def command(*args, permit=lambda: None):
    options = {"timeout": 2, "stderr": subprocess.DEVNULL, "stdin": subprocess.DEVNULL}
    subprocess.check_output(["/usr/bin/pgrep", "-qx", "-u", str(os.getuid()), "BetterDisplay"], **options)
    permit()
    return subprocess.check_output([APP, *args], **options)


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
        return displays

    def virtual_connected(self):
        result = command("get", "-objectType=virtualScreen", f"-name={VIRTUAL}", "-connected").strip()
        require(result in (b"on", b"off"))
        return result == b"on"

    def set_connected(self, name, on, permit):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        result = command(
            "set",
            f"-objectType={kind}",
            f"-name={name}",
            f"-connected={'on' if on else 'off'}",
            permit=permit,
        )
        require(b"Failed." not in result)  # A CLI failure need not be a nonzero exit status.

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

    def check(self):
        self.permit_handoff()
        # DCP, HID and Thunderbolt entries are physical probes, never replaced by a new sample mid-handoff.
        require(self.hardware() == self.baseline and self.display.held())
        self.permit_handoff()

    def wait_for(self, old, new):
        # A CLI reply may precede the actual display transition. Only the two known layouts are admissible.
        for _ in range(6):
            self.check()
            current = self.display.topology()
            if current.keys() == new.keys() and all(
                value is None or current[key] == value for key, value in new.items()
            ):
                self.check()
                return current
            require(current == old)
            time.sleep(0.2)
        raise RuntimeError("display transition did not settle")

    def handoff(self):
        normal = {DELL: self.dell}
        require(self.display.topology() == normal and not self.display.virtual_connected())
        self.check()
        self.marker.mkdir(mode=0o700)
        self.armed = True
        fd = os.open(self.marker.parent, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        self.check()
        self.display.set_connected(VIRTUAL, True, self.permit_handoff)
        both = self.wait_for(normal, {DELL: self.dell, VIRTUAL: None})
        require(self.display.virtual_connected())
        self.check()
        self.display.set_connected(DELL, False, self.permit_handoff)
        away = self.wait_for(both, {VIRTUAL: both[VIRTUAL]})
        self.headless = away[VIRTUAL]
        LOGGER.info("Guarding virtual desktop")

    def require_locked(self):
        require(self.console() is True)

    def restore(self):
        try:
            self.marker.stat()
        except FileNotFoundError:
            return
        # No display sleep fallback: only an affirmative own active-console lock permits restoration.
        self.lock()
        for _ in range(8):
            if self.console() is True:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("console lock unconfirmed")
        try:
            current = self.display.topology()
        except IO_ERRORS:
            current = {}
        if DELL not in current:
            self.display.set_connected(DELL, True, self.require_locked)
            current = self.display.topology()
        require(DELL in current)
        if self.display.virtual_connected():
            self.display.set_connected(VIRTUAL, False, self.require_locked)
        current = self.display.topology()
        require(DELL in current and VIRTUAL not in current and not self.display.virtual_connected())
        self.marker.rmdir()
        self.locked, self.armed, self.tripped = True, False, False
        LOGGER.info("Restored physical display after console lock")

    def cancel(self):
        self.baseline = None
        self.display.release()

    def finish(self):
        self.trip()
        try:
            self.cancel()
        finally:
            self.restore()

    def tick(self):
        try:
            if self.armed:
                self.check()
                require(self.display.topology() == {VIRTUAL: self.headless})
                self.permit_handoff()
                return

            locked = self.console()
            if locked is False and self.locked is True:
                self.last_input = time.monotonic()
            if locked is not None or self.locked is not True:
                self.locked = locked
            epoch = self.last_input
            remaining = self.seconds - (time.monotonic() - epoch)
            if self.baseline is not None:
                self.check()
                if remaining <= 0:
                    self.handoff()
            elif locked is False and self.attempt != epoch and 0 < remaining <= 15 and not self.stopped:
                self.attempt = epoch
                state = self.hardware()
                require(state is not None)
                normal = self.display.topology()
                require(normal.keys() == {DELL} and not self.display.virtual_connected())
                self.permit_handoff()
                require(self.hardware() == state and time.monotonic() - epoch < self.seconds)
                self.permit_handoff()
                self.display.acquire()
                self.baseline, self.dell = state, normal[DELL]
                self.check()
        except IO_ERRORS:
            if self.armed:
                self.finish()
            else:
                self.cancel()
