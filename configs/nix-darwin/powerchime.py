"""Install the charging wake workaround without replacing user preferences."""

import plistlib
import subprocess
import sys
from xml.parsers.expat import ExpatError

DOMAIN = "com.apple.PowerChime"
KEY = "ChimeOnNoHardware"
ERRORS = (OSError, subprocess.SubprocessError, ValueError, ExpatError)


def run_defaults(*args):
    return subprocess.run(
        ["/usr/bin/defaults", *args], check=True, capture_output=True, timeout=5
    ).stdout


def warn(message):
    print(f"warning: PowerChime: {message}", file=sys.stderr)


def install(defaults):
    def export(*scope):
        prefs = plistlib.loads(defaults(*scope, "export", DOMAIN, "-"))
        if not isinstance(prefs, dict):
            raise ValueError("expected a preference dictionary")
        return prefs

    try:
        user = export()
        host = export("-currentHost")
    except ERRORS:
        warn("could not read both preference scopes; preferences left unchanged")
        return

    if (
        host.keys() & {KEY, "ChimeOnAllHardware"}
        or "ChimeOnAllHardware" in user
        or (KEY in user and user[KEY] is not True)
    ):
        warn("existing user or current-host charging-chime setting; preferences left unchanged")
        return
    if KEY in user:
        return

    try:
        defaults("write", DOMAIN, KEY, "-bool", "true")
        if export().get(KEY) is not True:
            raise ValueError("expected Boolean true after write")
    except ERRORS:
        warn(f"could not set or verify {KEY}; check the user preference manually")
    else:
        print(f"PowerChime: set and verified {KEY} as Boolean true; takes effect on its next launch")


if __name__ == "__main__":
    install(run_defaults)
