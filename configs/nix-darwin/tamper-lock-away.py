"""Opt-in BetterDisplay handoff; display and dock probes stay off the HID loop."""

import ctypes as C
import json
import logging
import os
import subprocess
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path
from tempfile import NamedTemporaryFile
from threading import Lock

LOGGER = logging.getLogger(__name__)

APP = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
DELL = "DELL U4025QW"
VIRTUAL = "Headless"
IO_ERRORS = (OSError, subprocess.SubprocessError, RuntimeError, AttributeError, C.ArgumentError)


def require(condition, reason="away safety check failed"):
    if not condition:
        raise RuntimeError(reason)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def wait_for(probe):
    for _ in range(6):
        try:
            if result := probe():
                return result
        except IO_ERRORS:
            pass  # BetterDisplay and CoreGraphics may briefly disagree during a transition.
        time.sleep(0.2)
    raise RuntimeError("expected display state not observed")


def command(*args, permit=lambda: None):
    options = {"timeout": 2, "stderr": subprocess.DEVNULL, "stdin": subprocess.DEVNULL}
    subprocess.check_output(["/usr/bin/pgrep", "-qx", "-u", str(os.getuid()), "BetterDisplay"], **options)
    permit()
    return subprocess.check_output([APP, *args], **options)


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
    def __init__(self, binder):
        self.bind = binder

    def topology(self):
        bind = self.bind
        displays = connected_displays(command("get", "-objectType=display", "-connected", "-json"))
        cg = C.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        uint, ptr = C.c_uint32, C.POINTER(C.c_uint32)
        # A connected display record is not necessarily an active, usable desktop (e.g. mirroring).
        ids, count = (uint * 32)(), uint()
        require(bind(cg, "CGGetActiveDisplayList", C.c_int, uint, ptr, ptr)(len(ids), ids, C.byref(count)) == 0)
        require(count.value < len(ids) and set(ids[: count.value]) == set(displays.values()))
        main = bind(cg, "CGMainDisplayID", uint)()
        require(main in displays.values())
        asleep = bind(cg, "CGDisplayIsAsleep", C.c_uint32, uint)
        require(not any(asleep(display_id) for display_id in displays.values()), "display asleep")
        for feature in ("CGDisplayPixelsWide", "CGDisplayPixelsHigh"):
            size = bind(cg, feature, C.c_size_t, uint)
            require(all(size(display_id) > 0 for display_id in displays.values()))
        return displays, next(name for name, display_id in displays.items() if display_id == main)

    def connected(self, name):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        output = command("get", f"-objectType={kind}", f"-name={name}", "-connected").strip()
        require(output in (b"on", b"off"), f"cannot determine whether {name} is connected")
        return output == b"on"

    def independent(self):
        return command(
            "get", "-objectType=virtualScreen", f"-name={VIRTUAL}", "-associated", f"-targetName={DELL}",
        ).strip() == b"off"

    def set(self, name, feature, permit):
        kind = "virtualScreen" if name == VIRTUAL else "display"
        output = command("set", f"-objectType={kind}", f"-name={name}", feature, permit=permit)
        require(b"Failed." not in output, f"BetterDisplay did not confirm {name} {feature}")

    def acquire(self):
        bind = self.bind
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
        create = self.bind(self.cf, "CFStringCreateWithCString", ptr, ptr, C.c_char_p, C.c_uint32)
        value = create(None, text, 0x08000100)
        require(value)
        cleanup.callback(self.bind(self.cf, "CFRelease", None, ptr), value)
        return value

    def held(self):
        bind = self.bind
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
        require(self.bind(self.io, "IOPMAssertionRelease", C.c_int, C.c_uint32)(self.assertion) == 0)


class AwayIdle:
    """The HID driver owns lock requests; the worker never waits for the driver."""

    def __init__(self, seconds, display, marker, *, hardware, console, lock, worker):
        self.seconds, self.display, self.marker = seconds, display, marker
        self.hardware, self.console, self.lock, self.worker = hardware, console, lock, worker
        self.last_input = time.monotonic()
        self.attempt = self.returned = self.scan = None
        self.stopped = self.failed = self.was_locked = self.requested = False
        # Serialize obligation updates, never a CLI call or console probe.
        self.gate = Lock()
        try:
            intent = marker.read_text(encoding="ascii")
        except FileNotFoundError:
            intent = None
        except (UnicodeError, IsADirectoryError):
            intent = "supervised"
        if intent in ("pending", "handoff"):  # An older guard could owe a lock with either value.
            intent = "display"
        elif intent is not None and intent not in ("lock", "display"):
            intent = "supervised"
        self.intent = intent
        # A live display guard owes a lock on interruption, not while it is healthy.
        self.lock_due = intent in ("lock", "display")
        if intent and not self.lock_due:
            LOGGER.warning("Automatic-away layout needs supervised recovery; see the nix-darwin README")

    def record(self, intent):
        if intent is None:
            self.marker.unlink(missing_ok=True)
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
        self.intent = intent

    def retry_lock(self, *, return_epoch=None):
        locked = None
        try:
            locked = self.console()
            if not self.lock_due or locked is None:
                return locked
            if not (self.requested and locked):
                self.lock()
                self.requested = True
                if return_epoch is not None and locked is False:
                    self.returned = return_epoch  # Only an unlocked-to-locked observation can authorize restoration.
                locked = None  # Do not retain the previous observation if the follow-up probe fails.
                locked = self.console()
            if locked is True:
                self.lock_due = self.requested = False
                self.was_locked = True
                with self.gate:
                    self.record(None if self.intent in (None, "lock") else "supervised")
        except IO_ERRORS as exc:
            LOGGER.warning("Automatic-away lock or obligation update failed: %s", exc)
            if not self.lock_due:  # A confirmed lock whose durable update failed must not authorize writes.
                self.failed = self.stopped = True
        finally:
            if locked is None:  # Re-establish proof rather than carry a request across console loss.
                self.requested = False
                self.returned = None
        return locked

    def trip(self, *, return_epoch=None):
        self.last_input = time.monotonic()
        if not self.lock_due:
            self.lock_due = True
            try:
                with self.gate:
                    if self.intent != "display":
                        self.record("lock" if self.intent is None else "display")
            except OSError as exc:
                self.failed = self.stopped = True
                LOGGER.warning("Cannot persist automatic-away lock obligation: %s", exc)
        self.retry_lock(return_epoch=return_epoch)

    def input(self):
        now, epoch = time.monotonic(), self.last_input
        self.last_input = now
        if now - epoch >= self.seconds and (not self.was_locked or self.intent == "display"):
            self.trip(return_epoch=epoch)

    def check_console(self):
        locked = self.retry_lock()
        if self.intent == "display" and not self.lock_due and locked is not False:
            self.trip()  # Do not wait for a blocked display worker to observe loss of the console.
        if not self.lock_due and locked is not None:
            if self.was_locked and not locked:
                self.returned = None
                self.last_input = time.monotonic()  # Authentication may not deliver a HID value.
            self.was_locked = locked

        if self.scan is not None and self.scan.done():
            scan, self.scan = self.scan, None
            try:
                layout = scan.result()
                if layout and not self.stopped:
                    normal_return = self.returned == self.attempt
                    if normal_return and self.lock_due and locked is False:
                        self.scan = scan  # Keep the verified result while the same console's lock is pending.
                        return
                    if normal_return and locked is True and self.intent == "supervised":
                        self.scan = self.worker.submit(self.restore, *layout)
                    else:
                        LOGGER.warning("Automatic-away layout needs supervised recovery: no uninterrupted locked return")
            except IO_ERRORS as exc:
                if self.at_deadline():
                    self.trip()
                if self.intent in ("display", "supervised"):
                    LOGGER.warning("Automatic-away layout needs supervised recovery: %s", exc)
                else:
                    LOGGER.info("Automatic-away preflight ended: %s", exc)
        if self.stopped or locked is not False or self.intent is not None or self.lock_due or self.scan is not None:
            return
        epoch = self.last_input
        if self.attempt != epoch and 0 < epoch + self.seconds - time.monotonic() <= 15:
            self.attempt = epoch
            self.scan = self.worker.submit(self.guard, epoch)

    def stop(self):
        self.stopped = True

    def at_deadline(self):
        return self.last_input == self.attempt and time.monotonic() >= self.last_input + self.seconds

    def shutdown(self):
        self.stop()
        if self.intent == "display" or (self.scan is not None and self.at_deadline()):
            self.trip()
        elif self.lock_due:
            self.retry_lock()

    @contextmanager
    def asserted(self):
        self.display.acquire()
        try:
            yield
        finally:
            try:
                self.display.release()
            except IO_ERRORS:
                self.failed = self.stopped = True  # Exit to drop any process-owned assertion.
                raise

    def guard(self, epoch):
        display = self.display
        deadline = epoch + self.seconds
        baseline = self.hardware()
        normal, main = display.topology()
        require(self.console() is False and baseline is not None and normal.keys() == {DELL} and main == DELL,
                "Dell not sole usable display on own unlocked console")
        require(not display.connected(VIRTUAL) and display.independent(), "Headless must be off and unassociated")

        def live():
            return not self.stopped and self.last_input == epoch

        def guarded(layout=lambda: True):
            if not live():
                return False
            safe = self.hardware() == baseline and display.held() and layout() and self.console() is False
            if not live():
                return False  # The HID driver may just have locked the console.
            require(safe, "dock, console, layout or assertion changed")
            return True

        def start_write():
            require(guarded(lambda: display.topology() == (normal, DELL) and not display.connected(VIRTUAL)
                            and display.independent()), "handoff cancelled")
            with self.gate:
                require(live() and self.intent is None, "handoff cancelled")
                self.record("display")  # A crash from this point leaves a lock, never authority to replay.
            require(live(), "handoff cancelled")

        def both():
            active, _ = display.topology()
            return active if active.keys() == {DELL, VIRTUAL} and active[DELL] == normal[DELL] else None

        require(live() and time.monotonic() < deadline, "preflight ran out of idle time")
        with self.asserted():
            while (remaining := deadline - time.monotonic()) > 0 and guarded():
                time.sleep(min(1, remaining))
            require(guarded(), "handoff cancelled")
            display.set(VIRTUAL, "-connected=on", start_write)
            extended = wait_for(both)
            only_virtual = ({VIRTUAL: extended[VIRTUAL]}, VIRTUAL)

            def disconnect_dell():
                require(guarded(lambda: display.independent() and both() == extended and display.connected(VIRTUAL)),
                        "handoff cancelled")

            require(guarded(), "handoff cancelled")
            display.set(DELL, "-connected=off", disconnect_dell)
            wait_for(lambda: display.topology() == only_virtual)
            require(guarded(), "handoff cancelled before virtual layout confirmed")
            LOGGER.info("Guarding virtual desktop")
            while guarded(lambda: display.topology() == only_virtual):
                time.sleep(1)
            return baseline, only_virtual

    def restore(self, baseline, only_virtual):
        display = self.display

        def locked(layout):
            require(self.hardware() == baseline and display.held() and layout() and self.console() is True,
                    "locked dock, layout or assertion not confirmed")
            require(not self.stopped and self.returned == self.attempt, "restoration interrupted")

        def both():
            active, _ = display.topology()
            return active.keys() == {DELL, VIRTUAL} and active[VIRTUAL] == only_virtual[0][VIRTUAL]

        def sole_dell():
            active, main = display.topology()
            return active.keys() == {DELL} and main == DELL and not display.connected(VIRTUAL)

        def virtual_only():
            return display.independent() and not display.connected(DELL) and display.topology() == only_virtual

        with self.asserted():
            display.set(DELL, "-connected=on", lambda: locked(virtual_only))
            wait_for(both)
            display.set(VIRTUAL, "-connected=off", lambda: locked(both))
            wait_for(sole_dell)
            locked(sole_dell)
        with self.gate:
            require(not self.stopped and self.returned == self.attempt and not self.lock_due, "restoration interrupted")
            self.record(None)
        LOGGER.info("Restored physical display after console lock")
