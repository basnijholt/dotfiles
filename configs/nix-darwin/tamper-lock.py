"""Lock a Mac on hardware changes or physical input.

Headless mode checks the hardware every second and locks on changes.
Physical idle mode locks on the next touch or hardware change after a set idle time.
On AC it prevents lid sleep and can hold off auto-lock while darkening the panels.
It also locks an unattended session on lid open or when unplugged with the lid closed.
"""

import argparse
import ctypes
import fcntl
import logging
import os
import plistlib
import signal
import subprocess
import sys
import time
from collections.abc import Callable, Iterator
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import dataclass, field, replace
from functools import reduce
from operator import xor
from pathlib import Path
from threading import Thread
from xml.parsers.expat import ExpatError

ATTACHMENT_LABELS = {
    "external_displays": "external display",
    "external_inputs": "external keyboard or mouse",
    "thunderbolt_docks": "Thunderbolt dock",
}
IOKIT = "/System/Library/Frameworks/IOKit.framework/IOKit"
CORE_FOUNDATION = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
CORE_GRAPHICS = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
# Serializes DDC transfers. Its size says what a dark external display is owed; zero is nothing.
DDC_LOCK = Path.home() / ".tamper-lock-ddc.lock"
WAKE_AND_LOCK, WAKE = 1, 2


@dataclass(frozen=True)
class HardwareState:
    # A fresh reading may have gaps; the remembered state carries forward the last known values.
    screen_locked: bool | None
    lid_closed: bool | None
    ac_connected: bool | None
    external_displays: frozenset[int] | None = field(default=None, repr=False)
    external_inputs: frozenset[int] | None = field(default=None, repr=False)
    thunderbolt_docks: frozenset[int] | None = field(default=None, repr=False)
    # An attachment or detachment reason waiting for a readable screen lock state.
    pending_attachment: str | None = field(default=None, repr=False)
    # A device already present on its class's first readable probe, deferred while the lid state is unknown.
    pending_startup_attachment: str | None = field(default=None, repr=False)


def read_ioreg(*args, timeout=5):
    try:
        output = subprocess.check_output(
            ["/usr/sbin/ioreg", *args, "-d", "1", "-a"], stderr=subprocess.DEVNULL, timeout=timeout,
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


def read_attachments(class_name: str, matches: Callable[[dict], bool], *, timeout=5) -> frozenset[int] | None:
    entries = read_ioreg("-r", "-c", class_name, timeout=timeout)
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


kHIDPage_GenericDesktop = 0x01
kHIDUsage_GD_Mouse = 0x02
kHIDUsage_GD_Keyboard = 0x06
MOUSE_KEYBOARD_USAGES = (kHIDUsage_GD_Mouse, kHIDUsage_GD_Keyboard)


def is_external_input(entry: dict) -> bool:
    if entry.get("Built-In") or entry.get("Transport") not in ("USB", "Bluetooth", "Bluetooth Low Energy", "BluetoothLowEnergy"):
        return False
    if (
        entry.get("PrimaryUsagePage") == kHIDPage_GenericDesktop
        and entry.get("PrimaryUsage") in MOUSE_KEYBOARD_USAGES
    ):
        return True
    # Composite interfaces can advertise the device type in their usage pairs instead.
    pairs = entry.get("DeviceUsagePairs")
    return isinstance(pairs, list) and any(
        isinstance(pair, dict)
        and pair.get("DeviceUsagePage") == kHIDPage_GenericDesktop
        and pair.get("DeviceUsage") in MOUSE_KEYBOARD_USAGES
        for pair in pairs
    )


def is_external_switch(entry: dict) -> bool:
    route = entry.get("Route String")
    return type(route) is int and route > 0  # Route zero is the host controller.


def external_display_ids(*, timeout=5) -> frozenset[int] | None:
    return read_attachments("DCPAVServiceProxy", lambda entry: entry.get("Location") == "External", timeout=timeout)


def read_hardware_state() -> HardwareState:
    return HardwareState(
        lid_closed=parse_first_bool(read_ioreg("-r", "-k", "AppleClamshellState"), "AppleClamshellState"),
        ac_connected=parse_first_bool(read_ioreg("-r", "-c", "AppleSmartBattery"), "ExternalConnected"),
        external_displays=external_display_ids(),
        external_inputs=read_attachments("IOHIDInterface", is_external_input),
        thunderbolt_docks=read_attachments("IOThunderboltSwitch", is_external_switch),
        screen_locked=read_screen_locked(),
    )


def evaluate_transition(
    prev: HardwareState | None, curr: HardwareState, *, startup_attachments: bool = True,
) -> tuple[HardwareState, str | None]:
    state = curr if prev is None else replace(
        prev, **{key: value for key, value in vars(curr).items() if value is not None},
    )
    attachment_reason = state.pending_attachment
    startup_reason = state.pending_startup_attachment if startup_attachments else None
    detachment_reason = None
    for key, label in ATTACHMENT_LABELS.items():
        before = getattr(prev, key, None)
        after = getattr(curr, key)
        if after is None:
            continue
        if before is None:
            if startup_attachments and after:
                startup_reason = startup_reason or f"{label} attached"
        elif after - before:
            attachment_reason = attachment_reason or f"{label} attached"
        elif before - after:
            detachment_reason = detachment_reason or f"{label} detached"
    # Prefer additions to detachments in the same sample.
    attachment_reason = attachment_reason or detachment_reason
    # First observations need a closed lid; later changes do not.
    if state.lid_closed is True:
        attachment_reason = attachment_reason or startup_reason
    if state.lid_closed is not None or curr.screen_locked is True or attachment_reason is not None:
        startup_reason = None
    # Remember changes across an unknown console state until we can decide whether to lock.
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


def run_headless(*, once: bool, dry_run: bool) -> None:
    observe_only = once or dry_run
    prev = worker = restore = None
    warned = False

    def backlight(closed):
        nonlocal restore, warned
        if closed and restore is None:
            restore = 0.5  # A previous guard may have dimmed the panel.
        try:
            if panels := online_displays(ctypes.CDLL(CORE_GRAPHICS), builtin=True, checked=True):
                panel, level = panels[0], ctypes.c_float()
                get, put = brightness_api()
                DisplayHold.checked_call(get, panel, ctypes.byref(level))
                if closed == bool(level.value):  # Dim only if lit; restore only if dark.
                    restore = level.value or restore
                    DisplayHold.checked_call(put, panel, 0.0 if closed else restore)
                if not closed:
                    restore = None
        except HOLD_API_ERRORS as exc:
            if not warned:
                logging.warning("Built-in backlight control unavailable: %s", exc)
                warned = True

    while True:
        curr = read_hardware_state()
        opening = prev is not None and prev.lid_closed is True and curr.lid_closed is False
        prev, reason = evaluate_transition(prev, curr)
        if opening and curr.screen_locked is None:
            reason = "lid opened"  # Request the lock even if we can't verify the console state.
        if observe_only:
            counts = {}
            for key in ATTACHMENT_LABELS:
                devices = getattr(curr, key)
                counts[key] = None if devices is None else len(devices)
            logging.info("%s attachment_counts=%s", curr, counts)
        if reason:
            logging.info("%s: %s", "Would lock" if observe_only else "Locking", reason)
            if not observe_only:
                lock_screen()
        if once:
            return
        adjust = curr.external_displays == frozenset() if curr.lid_closed else restore is not None
        if not observe_only and curr.lid_closed is not None and adjust and (worker is None or not worker.is_alive()):
            # Do not wait for display calls in the lock loop.
            worker = Thread(target=backlight, args=(curr.lid_closed,), daemon=True)
            worker.start()
        time.sleep(1)


class HardwareSample(Thread):
    """One read-only sample; the HID loop owns the baseline and all lock decisions."""

    def __init__(self, started: float) -> None:
        super().__init__(daemon=True)
        self.started = started
        self.outdated = False  # Only the loop thread invalidates samples.
        self.state: HardwareState | None = None

    def run(self) -> None:
        self.state = read_hardware_state()


kIOPMAssertionTypePreventUserIdleDisplaySleep = b"PreventUserIdleDisplaySleep"
kIOPMAssertionLevelOn = 255
kCFStringEncodingUTF8 = 0x08000100
HOLD_API_ERRORS = (OSError, AttributeError, ctypes.ArgumentError, RuntimeError, ValueError)


def video_wake_lock() -> bool | None:
    """Report whether an app has a Video Wake Lock, or None if the check fails."""
    try:
        # Keep a stuck check short enough for the running hardware sample to stay usable.
        output = subprocess.check_output(
            ["/usr/bin/pmset", "-g", "assertions"], stderr=subprocess.DEVNULL, timeout=0.5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return b'named: "Video Wake Lock"' in output


def create_cf_string(cf, text: bytes):
    ptr = ctypes.c_void_p
    ref = bind(cf, "CFStringCreateWithCString", ptr, ptr, ctypes.c_char_p, ctypes.c_uint32)(None, text, kCFStringEncodingUTF8)
    if not ref:
        raise RuntimeError(f"could not create string {text!r}")
    return ref


def ddc_panel(op: str, entry: int) -> bool:
    # Based on the MIT-licensed Dell DDC probe.
    ptr, uint, status = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int
    iokit = ctypes.CDLL(IOKIT)
    match = bind(iokit, "IORegistryEntryIDMatching", ptr, ctypes.c_uint64)(entry)
    service = bind(iokit, "IOServiceGetMatchingService", uint, uint, ptr)(0, match) if match else 0
    av = bind(iokit, "IOAVServiceCreateWithService", ptr, ptr, uint)(None, service) if service else None
    if not av:
        return False
    write = bind(iokit, "IOAVServiceWriteI2C", status, ptr, uint, uint, ptr, uint)
    read = bind(iokit, "IOAVServiceReadI2C", status, ptr, uint, uint, ptr, uint)

    def send(*payload):
        frame = bytes((0x80 | len(payload), *payload))
        return write(av, 0x37, 0x51, frame + bytes([reduce(xor, frame, 0x6E ^ 0x51)]), len(frame) + 1)

    def get(code):
        reply = (ctypes.c_ubyte * 11)()
        while True:
            status = send(0x01, code)
            time.sleep(0.05)
            if (not status and not read(av, 0x37, 0x51, reply, len(reply)) and not reduce(xor, reply, 0x50)
                    and bytes(reply[:5]) == bytes((0x6E, 0x88, 2, 0, code))):
                return reply[8] << 8 | reply[9]
            if op == "wake":
                return None  # Retry the wake write as well as the read.

    power = 4 if op == "standby" else 1
    while op == "wake" or get(0x60) & 0xFF == 0x19:
        if op != "probe":
            send(0x03, 0xD6, 0, power)
            time.sleep(0.5)
        if get(0xD6) == power:
            return True
        if op != "standby":  # A lost standby write would leave the screen lit and unlocked, so retry until the alarm.
            break
    return False


def ddc_transfer(op: str, fd: int) -> bool:
    signal.alarm(20 if op == "wake" else 5)
    if op != "wake":
        ids = external_display_ids(timeout=2)
        return bool(ids and len(ids) == 1 and ddc_panel(op, next(iter(ids))))
    fcntl.flock(fd, fcntl.LOCK_EX)
    if not os.fstat(fd).st_size:
        return True
    while (ids := external_display_ids(timeout=2)) != frozenset():
        if ids and all([ddc_panel(op, entry) for entry in ids]):  # Do not skip later panels after a failure.
            os.ftruncate(fd, 0)
            return True
        time.sleep(0.45)
    return False


def launch_ddc(op: str) -> subprocess.Popen | None:
    with DDC_LOCK.open("a") as bus:
        fd = bus.fileno()
        # Reserve the bus before spawning so a shutdown wake can never overtake standby.
        if op != "wake":
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return None  # Try again on a later poll.
            if op == "standby":
                os.ftruncate(fd, WAKE_AND_LOCK)
        return subprocess.Popen(
            [sys.executable, "-I", "-B", "-S", __file__, "--ddc", op, str(fd)],
            pass_fds=(fd,), stderr=subprocess.DEVNULL, start_new_session=op == "wake",
        )


def online_displays(cg, *, builtin: bool, checked: bool = False) -> list[int]:
    uint = ctypes.c_uint32
    online = bind(cg, "CGGetOnlineDisplayList", ctypes.c_int, uint, ctypes.POINTER(uint), ctypes.POINTER(uint))
    is_builtin = bind(cg, "CGDisplayIsBuiltin", uint, uint)
    displays, count = (uint * 3)(), uint()
    status = online(len(displays), displays, ctypes.byref(count))
    if not status:
        return [entry for entry in displays[:count.value] if bool(is_builtin(entry)) == builtin]
    if checked:
        raise RuntimeError(f"CGGetOnlineDisplayList failed ({status:#x})")
    return []


def brightness_api():
    display = ctypes.CDLL("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices")
    uint, status, level = ctypes.c_uint32, ctypes.c_int, ctypes.c_float
    return (
        bind(display, "DisplayServicesGetBrightness", status, uint, ctypes.POINTER(level)),
        bind(display, "DisplayServicesSetBrightness", status, uint, level),
    )


class DisplayHold:
    """Keep the idle session usable by agents without lighting the panels."""

    def __init__(self, *, dry_run: bool, lock: Callable[[], None]) -> None:
        self.dry_run = dry_run
        self.lock = lock
        self.last_confirmation: float | None = None
        self.failed = self.brightness_checked = False
        self.cleanup = ExitStack()
        self.ddc_job: tuple[str, subprocess.Popen] | None = None
        self.probed: bool | None = None
        self.dimmed: float | None = None

    @staticmethod
    def checked_call(fn, *args) -> None:
        result = fn(*args)
        if result:
            raise RuntimeError(f"{fn.__name__} failed ({result:#x})")

    def acquire(self) -> None:
        ptr, uint, status = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int
        iokit, cf, self.cg = (ctypes.CDLL(path) for path in (IOKIT, CORE_FOUNDATION, CORE_GRAPHICS))
        self.get_brightness, self.set_brightness = brightness_api()
        release_string = bind(cf, "CFRelease", None, ptr)
        create = bind(iokit, "IOPMAssertionCreateWithName", status, ptr, uint, ptr, ctypes.POINTER(uint))
        release = bind(iokit, "IOPMAssertionRelease", status, uint)
        with ExitStack() as strings:
            refs = []
            for text in (kIOPMAssertionTypePreventUserIdleDisplaySleep, b"Physical idle lock"):
                refs.append(create_cf_string(cf, text))
                strings.callback(release_string, refs[-1])
            assertion_type, name = refs
            assertion = uint()
            self.checked_call(create, assertion_type, kIOPMAssertionLevelOn, name, ctypes.byref(assertion))
            self.cleanup.callback(self.checked_call, release, assertion.value)

    def dim(self, *, restore: bool = False) -> None:
        display_id = next(iter(online_displays(self.cg, builtin=True)), None)
        if display_id is None:
            return
        if restore:
            self.checked_call(self.set_brightness, display_id, self.dimmed)
            self.dimmed = None
        else:
            brightness = ctypes.c_float()
            self.checked_call(self.get_brightness, display_id, ctypes.byref(brightness))
            if brightness.value:
                self.dimmed = brightness.value
                self.checked_call(self.set_brightness, display_id, 0.0)

    def poll(self, now: float, *, confirmed: bool, dim_due: bool, closed: bool = False) -> None:
        try:
            if self.last_confirmation is None:
                self.release()
                if not confirmed or self.failed:
                    return
                if not self.dry_run:
                    self.acquire()
                logging.info("%s auto-lock", "Would hold off" if self.dry_run else "Holding off")
            if confirmed:
                self.last_confirmation = now
            if now - self.last_confirmation > 10:
                self.release()
            elif dim_due and not self.dry_run:
                if not self.brightness_checked:
                    if (self.probed and not confirmed) or ((not closed or self.probed) and video_wake_lock() is not False):
                        return
                    if self.probed and not self.start_ddc("standby"):
                        return
                    self.brightness_checked = True
                if self.dimmed is None and not (closed and self.probed):
                    self.dim()  # Repeat, because the built-in panel can be missing from one display list.
        except HOLD_API_ERRORS as exc:
            self.release(error=exc)

    def lock_if_owed(self) -> int:
        """Lock unless the session has locked since the external display went dark; zero means that display is awake."""
        owed = DDC_LOCK.stat().st_size
        if owed == WAKE_AND_LOCK:
            self.lock()
        return owed

    def release(self, *, error: Exception | None = None) -> None:
        if self.probed and self.brightness_checked:
            with suppress(OSError):
                self.lock_if_owed()  # Before the built-in panel lights up.
        if self.dimmed is not None:
            with suppress(*HOLD_API_ERRORS):  # The built-in panel can disappear during a lid transition.
                self.dim(restore=True)
        try:
            self.cleanup.close()
        except HOLD_API_ERRORS as exc:
            error = error or exc
        if error is not None:
            logging.warning("Auto-lock hold unavailable: %s", error)
            self.failed = True
        if self.last_confirmation is not None:
            logging.info("%s auto-lock hold", "Would end" if self.dry_run else "Ending")
        self.last_confirmation, self.brightness_checked = None, False

    def start_ddc(self, op: str) -> bool:
        if self.dry_run or self.ddc_job is not None or (child := launch_ddc(op)) is None:
            return False
        self.ddc_job = op, child
        return True

    def poll_ddc(self, external: int | None, *, single: bool = False) -> None:
        if self.dry_run:
            return
        if self.ddc_job is not None:
            op, child = self.ddc_job
            result = child.poll()
            if result is None:
                return
            self.ddc_job = None
            if result and op != "wake":  # A wake can fail on every poll while no display answers.
                logging.warning("External display %s failed (exit status %d)", op, result)
            if (op == "probe" and self.probed is False) or (op == "standby" and result and self.probed):
                self.release()
                self.probed = not result
        with suppress(OSError):
            if external != 0 and not (self.probed and self.brightness_checked) and self.lock_if_owed():
                self.start_ddc("wake")
        with suppress(OSError):
            if single and self.probed is None and not self.failed and self.start_ddc("probe"):
                self.probed = False

    def stop(self) -> None:
        self.ddc_job = self.probed = None  # A second wake waits for the first and then finds nothing to do.
        self.poll_ddc(None)
        self.release()


kPMSetClamshellSleepState = 12
kIOPSTimeRemainingUnlimited = -2.0


class LidControl:
    """Read lid, power, and displays directly, and prevent lid sleep. Process exit frees the handles."""

    def __init__(self, iokit, cf, *, dry_run: bool) -> None:
        ptr, uint, status = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int
        self.dry_run = dry_run
        self.awake: bool | None = None  # What we last set, or None if unknown.
        get_service = bind(iokit, "IOServiceGetMatchingService", uint, uint, ptr)
        matching = bind(iokit, "IOServiceMatching", ptr, ctypes.c_char_p)(b"IOPMrootDomain")
        service = get_service(0, matching) if matching else 0
        if not service:
            raise RuntimeError("could not find IOPMrootDomain")
        key = create_cf_string(cf, b"AppleClamshellState")
        read = bind(iokit, "IORegistryEntryCreateCFProperty", ptr, uint, ptr, ptr, uint)
        boolean = bind(cf, "CFBooleanGetValue", ctypes.c_ubyte, ptr)

        def closed() -> bool | None:
            value = read(service, key, None, 0)  # CFBoolean constants need no release.
            return bool(boolean(value)) if value else None

        self.closed = closed
        self.power_estimate = bind(iokit, "IOPSGetTimeRemainingEstimate", ctypes.c_double)
        self.cg = ctypes.CDLL(CORE_GRAPHICS)
        if not dry_run:
            self.connect = uint()
            task = uint.in_dll(ctypes.CDLL(None), "mach_task_self_")
            self.call = bind(iokit, "IOConnectCallScalarMethod", status, uint, uint, ptr, uint, ptr, ptr)
            open_service = bind(iokit, "IOServiceOpen", status, uint, uint, uint, ctypes.POINTER(uint))
            DisplayHold.checked_call(open_service, service, task, 0, ctypes.byref(self.connect))

    def on_ac(self) -> bool:
        return self.power_estimate() == kIOPSTimeRemainingUnlimited

    def external_count(self) -> int:
        return len(online_displays(self.cg, builtin=False))

    def set_awake(self, awake: bool) -> None:
        if self.dry_run:
            if awake != self.awake:
                logging.info("Would %s lid sleep", "prevent" if awake else "allow")
        else:
            self.awake = None  # Unknown if the call fails.
            value = (ctypes.c_uint64 * 1)(int(awake))
            DisplayHold.checked_call(self.call, self.connect, kPMSetClamshellSleepState, value, 1, None, None)
        self.awake = awake


class PhysicalIdle:
    def __init__(self, seconds: int, *, dry_run: bool) -> None:
        self.seconds = seconds
        self.dry_run = dry_run
        self.last_input = time.monotonic()
        self.was_locked = False
        self.hardware: HardwareState | None = None
        self.sample: HardwareSample | None = None
        self.hold = DisplayHold(
            dry_run=dry_run, lock=lambda: self.lock_for_hardware(time.monotonic(), "waking the external display"),
        )
        self.lid: LidControl | None = None
        self.closed_unattended = False  # Last readable check was closed on AC, unlocked, and without an external display.

    def allow_lid_sleep(self, lid: LidControl, reason: str, *, closed: bool | None) -> bool:
        """Lock a closed session first: the Mac sleeps next, and can reopen without a password for five minutes."""
        locking = lid.awake is not False and closed is not False and not self.was_locked
        if locking:
            self.lock_for_hardware(time.monotonic(), reason)
        if closed is not False or self.hold.probed:
            self.hold.release()  # No later poll is guaranteed before the Mac sleeps.
        self.hold.probed = None  # Also discards a probe that is still running.
        if lid.awake is not False:
            lid.set_awake(False)
        return locking

    def stop_lid(self, error: Exception | None = None) -> None:
        lid, self.lid = self.lid, None
        try:
            if lid is not None:
                self.check_console()
                # When docked on AC, macOS itself needs this setting to stay on.
                if not (lid.on_ac() and lid.external_count()):
                    self.allow_lid_sleep(lid, "lid sleep control stopping", closed=lid.closed())
        except HOLD_API_ERRORS as exc:
            error = error or exc
        self.closed_unattended = False
        if error is not None:
            logging.warning("Lid sleep control unavailable: %s", error)

    def note_lock(self) -> None:
        """Do not lock again on lid open or before the wake: the user may authenticate before the next check."""
        self.closed_unattended = False
        with suppress(OSError):
            if not self.dry_run and DDC_LOCK.stat().st_size == WAKE_AND_LOCK:
                os.truncate(DDC_LOCK, WAKE)

    def check_console(self) -> bool | None:
        locked = read_screen_locked()
        if locked is None:
            return None
        if locked:
            self.note_lock()
        was_locked, self.was_locked = self.was_locked, locked
        if was_locked and not locked:
            # Authentication (including Touch ID) may not deliver a HID value.
            self.last_input = time.monotonic()
        return not (was_locked or locked)

    def input(self) -> None:
        now = time.monotonic()
        elapsed = now - self.last_input
        self.last_input = now  # Consume the idle interval before checking or locking.
        self.invalidate_hardware()
        if elapsed >= self.seconds and self.check_console():
            self.request_lock("physical input resumed after idle")

    def invalidate_hardware(self, *, keep_baseline: bool = False) -> None:
        if self.sample is not None:
            self.sample.outdated = True
        if not keep_baseline:
            self.hardware = None

    def poll_hardware(self, *, allow_hold: bool) -> None:
        unlocked = self.check_console()  # Keep noticing native lock/unlock without HID input.
        now = time.monotonic()
        external = closed = None
        elapsed = now - self.last_input
        try:
            if self.lid:
                external, closed = self.lid.external_count(), self.lid.closed()
                if self.poll_lid(self.lid, now, closed=closed, docked=bool(external)):
                    self.hold.poll_ddc(external)
                    return
        except HOLD_API_ERRORS as exc:
            self.stop_lid(exc)
            external = closed = None
        sample_after = self.seconds / 2 if allow_hold else self.seconds  # The hold must start before macOS locks.
        eligible = unlocked is True and elapsed >= sample_after
        if not eligible:
            # An unreadable console pauses polling and retires the sweep, but is not a lock.
            self.invalidate_hardware(keep_baseline=unlocked is None)
        curr = self.take_usable_sample(now)
        displays = getattr(curr, "external_displays", None)
        changed = displays is not None and getattr(self.hardware, "external_displays", None) not in (None, displays)
        stop = curr is not None and self.apply_sample(curr, now, elapsed)
        # Start the next hardware read before the playback check, which blocks this loop.
        if eligible and not stop and self.sample is None:
            self.sample = HardwareSample(now)
            self.sample.start()
        if stop or changed or self.was_locked or external != 1 or elapsed < sample_after:
            if self.hold.probed:
                if external not in (None, 1) and not stop and unlocked and elapsed >= self.seconds:
                    self.lock_for_hardware(now, "external display attached" if external else "external display detached")
                self.hold.release()
            self.hold.probed = None
        single = bool(eligible and not stop and allow_hold and external == 1 and self.lid.awake is not False
                      and displays and len(displays) == 1 and curr.ac_connected)
        self.hold.poll_ddc(external, single=single)
        # Keep the undocked restore on the next poll, behind the lock screen.
        if allow_hold and not stop and (not closed or external) and not self.closed_unattended:
            if elapsed < self.seconds / 2 or self.was_locked:
                self.hold.release()
            else:
                undocked = curr and curr.ac_connected and curr.lid_closed is False and displays == frozenset()
                confirmed = (single and self.hold.probed) or (not closed and undocked)
                self.hold.poll(now, confirmed=bool(confirmed), dim_due=elapsed >= self.seconds, closed=closed is True)

    def poll_lid(self, lid: LidControl, now: float, *, closed: bool | None, docked: bool) -> bool:
        """Follow the lid and power, and return True if this poll locked the session."""
        unlocked = not self.was_locked  # Keeps the last known state if the console is unreadable.
        opening = closed is False and self.closed_unattended
        if opening:
            self.lock_for_hardware(now, "lid opened")
        if not lid.on_ac():
            self.closed_unattended = False
            if closed is False and self.hold.probed and unlocked and now - self.last_input >= self.seconds:
                self.lock_for_hardware(now, "AC power disconnected")
                opening = True
            return self.allow_lid_sleep(lid, "AC power disconnected", closed=closed) or opening
        if closed is not None:
            self.closed_unattended = closed and unlocked and not docked
        if self.closed_unattended and not self.hold.probed:
            self.hold.poll(now, confirmed=closed is True, dim_due=True, closed=True)
        elif closed and not self.hold.probed:
            self.hold.release()
        lid.set_awake(True)  # Repeat every poll, because powerd shares this setting and clears it on wake.
        return opening

    def take_usable_sample(self, now: float) -> HardwareState | None:
        if self.sample is None or self.sample.is_alive():
            return None
        sample, self.sample = self.sample, None
        curr = sample.state
        if curr is None or curr.screen_locked is None:
            return None
        # A real lock observation breaks continuity even if the sweep ran long.
        if curr.screen_locked is True:
            return curr
        if sample.outdated or now - sample.started > 2.0:
            return None
        return curr

    def apply_sample(self, curr: HardwareState, now: float, elapsed: float) -> bool:
        """Update the lock baseline and return True if this poll should stop."""
        if curr.screen_locked is True:
            self.was_locked = True
            self.note_lock()
            self.invalidate_hardware()
            return True
        self.hardware, reason = evaluate_transition(self.hardware, curr, startup_attachments=False)
        if reason and elapsed >= self.seconds:
            self.lock_for_hardware(now, reason)
            return True
        return False

    def lock_for_hardware(self, now: float, reason: str) -> None:
        self.last_input = now  # Consume this interval before any returning input.
        self.invalidate_hardware()
        self.request_lock(reason)

    def request_lock(self, reason: str) -> None:
        logging.info("%s: %s", "Would lock" if self.dry_run else "Locking", reason)
        if not self.dry_run:
            lock_screen()
        self.note_lock()


def bind(library, name, restype, *argtypes):
    fn = getattr(library, name)
    fn.restype = restype
    fn.argtypes = argtypes
    return fn


kHIDPage_KeyboardOrKeypad = 0x07
kHIDPage_Button = 0x09
kHIDPage_Consumer = 0x0C
kHIDUsage_GD_X = 0x30
kHIDUsage_GD_Y = 0x31
kHIDUsage_GD_Wheel = 0x38
kHIDUsage_Csmr_ACPan = 0x238
kIOHIDOptionsTypeNone = 0  # Observe only; do not seize devices.
HID_PRESS_PAGES = (kHIDPage_KeyboardOrKeypad, kHIDPage_Button)
HID_MOTION_USAGES = {
    kHIDPage_GenericDesktop: (kHIDUsage_GD_X, kHIDUsage_GD_Y, kHIDUsage_GD_Wheel),
    kHIDPage_Consumer: (kHIDUsage_Csmr_ACPan,),
}


@contextmanager
def watch_hid_input(hid, cf, current_loop, mode, on_input: Callable[[], None]) -> Iterator[None]:
    """Report presses, relative motion, and scrolling from physical keyboards and mice."""
    ptr, uint, index = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_long
    boolean, status = ctypes.c_ubyte, ctypes.c_int
    callback_type = ctypes.CFUNCTYPE(None, ptr, status, ptr, ptr)
    data_create = bind(cf, "CFDataCreate", ptr, ptr, ctypes.c_char_p, index)
    plist_create = bind(cf, "CFPropertyListCreateWithData", ptr, ptr, ptr, ctypes.c_ulong, ptr, ptr)
    release = bind(cf, "CFRelease", None, ptr)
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
            return
        element = element_of(value)
        page = page_of(element)
        # Recognize presses without reading individual key or button IDs.
        relevant = page in HID_PRESS_PAGES or (
            page in HID_MOTION_USAGES and relative(element) and usage_of(element) in HID_MOTION_USAGES[page]
        )
        if relevant and integer(value):
            on_input()

    # Match physical mouse/keyboard collections only, not device-arrival events.
    matching = plistlib.dumps([
        {"DeviceUsagePage": kHIDPage_GenericDesktop, "DeviceUsage": usage, "Transport": transport}
        for usage in MOUSE_KEYBOARD_USAGES
        for transport in ("USB", "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy", "FIFO", "SPI")
    ])
    with ExitStack() as cleanup:
        data = data_create(None, matching, len(matching))
        if not data:
            raise RuntimeError("could not create HID matching data")
        cleanup.callback(release, data)
        matches = plist_create(None, data, 0, None, None)
        if not matches:
            raise RuntimeError("could not parse HID matches")
        cleanup.callback(release, matches)
        manager = create(None, kIOHIDOptionsTypeNone)
        if not manager:
            raise RuntimeError("could not create HID manager")
        cleanup.callback(release, manager)
        match(manager, matches)
        register(manager, on_value, None)
        schedule(manager, current_loop, mode)
        cleanup.callback(unschedule, manager, current_loop, mode)
        open_result = open_manager(manager, kIOHIDOptionsTypeNone)
        if open_result:
            raise RuntimeError(f"could not open physical HID devices ({uint(open_result).value:#010x})")
        cleanup.callback(close, manager, kIOHIDOptionsTypeNone)
        yield  # The suspended generator owns on_value until the manager is torn down.


kCGEventTapDisabledByTimeout = 0xFFFFFFFE
kCGEventTapDisabledByUserInput = 0xFFFFFFFF
kCGEventSourceUnixProcessID = 41
kCGEventSourceUserData = 42
kCGEventSourceStateID = 45
kCGEventSourceStateHIDSystemState = 1
kCGMouseEventDeltaX = 4
kCGMouseEventDeltaY = 5
kCGEventLeftMouseDown = 1
kCGEventRightMouseDown = 3
kCGEventMouseMoved = 5
kCGEventLeftMouseDragged = 6
kCGEventScrollWheel = 22
NSEventTypeGesture = 29  # No public CGEventType name for gestures.
kCGHIDEventTap = 0  # Works without root.
kCGHeadInsertEventTap = 0
kCGEventTapOptionListenOnly = 1
# The tap listens only for pointer events, never key events.
POINTER_EVENTS = (
    kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventMouseMoved,
    kCGEventLeftMouseDragged, kCGEventScrollWheel, NSEventTypeGesture,
)


@contextmanager
def watch_pointer_events(cf, current_loop, mode, on_input: Callable[[], None]) -> Iterator[None]:
    """Report physical pointer events because the built-in trackpad sends no input to the HID manager."""
    ptr, uint, index = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_long
    cg = ctypes.CDLL(CORE_GRAPHICS)
    callback_type = ctypes.CFUNCTYPE(ptr, ptr, uint, ptr, ptr)
    create_tap = bind(cg, "CGEventTapCreate", ptr, uint, uint, uint, ctypes.c_uint64, callback_type, ptr)
    event_field = bind(cg, "CGEventGetIntegerValueField", ctypes.c_int64, ptr, uint)
    enable = bind(cg, "CGEventTapEnable", None, ptr, ctypes.c_bool)
    invalidate = bind(cf, "CFMachPortInvalidate", None, ptr)
    release = bind(cf, "CFRelease", None, ptr)

    @callback_type
    def on_pointer(_proxy, kind, event, _context):
        if kind in (kCGEventTapDisabledByTimeout, kCGEventTapDisabledByUserInput):
            enable(tap, True)
            return event
        # Synthetic events carry the poster's PID, its user data, or a non-hardware state.
        physical = (
            event_field(event, kCGEventSourceUnixProcessID) == event_field(event, kCGEventSourceUserData) == 0
            and event_field(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState
        )
        # Skip moves without a delta.
        if physical and (
            kind != kCGEventMouseMoved or event_field(event, kCGMouseEventDeltaX) or event_field(event, kCGMouseEventDeltaY)
        ):
            on_input()
        return event

    mask = sum(1 << kind for kind in POINTER_EVENTS)
    with ExitStack() as cleanup:
        tap = create_tap(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, mask, on_pointer, None)
        if not tap:
            raise RuntimeError("could not create tap")
        cleanup.callback(release, tap)
        cleanup.callback(invalidate, tap)
        create_source = bind(cf, "CFMachPortCreateRunLoopSource", ptr, ptr, ptr, index)
        source = create_source(None, tap, 0)
        if not source:
            raise RuntimeError("could not create run loop source")
        cleanup.callback(release, source)
        bind(cf, "CFRunLoopAddSource", None, ptr, ptr, ptr)(current_loop, source, mode)
        yield  # The run loop may call on_pointer until the tap is invalidated.


kIOHIDRequestTypeListenEvent = 1
kIOHIDAccessTypeGranted = 0
kCFRunLoopRunTimedOut = 3


def run_physical_idle(idle: PhysicalIdle) -> None:
    ptr, uint = ctypes.c_void_p, ctypes.c_uint32
    stopping = False

    def stop(_signum, _frame):
        # Raising inside a ctypes input callback could lose the shutdown request.
        nonlocal stopping
        stopping = True

    try:
        with ExitStack() as cleanup:
            previous_handler = signal.signal(signal.SIGTERM, stop)
            cleanup.callback(signal.signal, signal.SIGTERM, previous_handler)
            hid = ctypes.CDLL(IOKIT)
            cf = ctypes.CDLL(CORE_FOUNDATION)
            # Start before input monitoring, so that every exit clears a setting left behind by a killed guard.
            try:
                idle.lid = LidControl(hid, cf, dry_run=idle.dry_run)
            except HOLD_API_ERRORS as exc:
                idle.stop_lid(exc)
            cleanup.callback(idle.stop_lid)
            cleanup.callback(idle.hold.stop)
            check_access = bind(hid, "IOHIDCheckAccess", uint, uint)
            if check_access(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted:
                raise RuntimeError(
                    f"Input Monitoring not allowed for {sys.executable}. Check System Settings > Privacy & Security, "
                    "then restart the LaunchAgent."
                )
            current_loop = bind(cf, "CFRunLoopGetCurrent", ptr)()
            mode = ptr.in_dll(cf, "kCFRunLoopDefaultMode")
            run = bind(cf, "CFRunLoopRunInMode", ctypes.c_int, ptr, ctypes.c_double, ctypes.c_ubyte)
            cleanup.enter_context(watch_hid_input(hid, cf, current_loop, mode, idle.input))
            allow_hold = True
            try:
                cleanup.enter_context(watch_pointer_events(cf, current_loop, mode, idle.input))
            except (OSError, AttributeError, ctypes.ArgumentError, RuntimeError) as exc:
                allow_hold = False  # Without the built-in trackpad, leave macOS auto-lock in charge.
                logging.warning("Physical pointer event tap unavailable (%s); leaving lid sleep and auto-lock to macOS", exc)
                idle.stop_lid()

            cleanup.callback(idle.invalidate_hardware)  # No join: pending reads cannot act on their own.
            while not stopping:
                idle.poll_hardware(allow_hold=allow_hold)
                if run(mode, 1.0, False) != kCFRunLoopRunTimedOut:
                    raise RuntimeError("HID run loop stopped")
    except (OSError, AttributeError, ValueError, ctypes.ArgumentError, RuntimeError) as exc:
        logging.warning("Physical idle monitoring unavailable: %s", exc)
    if stopping:
        raise SystemExit(1)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Lock on headless hardware changes or on input or hardware changes after physical idle.",
    )
    parser.add_argument("--once", action="store_true", help="read and log state once without locking")
    parser.add_argument("--dry-run", action="store_true", help="log triggers without changing lid sleep, display, or lock state")
    parser.add_argument(
        "--physical-idle-seconds", type=int, help="lock on physical input or hardware changes after this much idle time",
    )
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    if args.physical_idle_seconds is not None:
        if args.physical_idle_seconds <= 0:
            parser.error("--physical-idle-seconds must be positive")
        if args.once:
            logging.info("Physical idle mode: screen_locked=%s", read_screen_locked())
        else:
            run_physical_idle(PhysicalIdle(args.physical_idle_seconds, dry_run=args.dry_run))
        return

    run_headless(once=args.once, dry_run=args.dry_run)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--ddc" and sys.argv[2] in ("probe", "wake", "standby"):
        try:
            sys.exit(not ddc_transfer(sys.argv[2], int(sys.argv[3])))
        except HOLD_API_ERRORS:
            sys.exit(1)
    main()
