#!/usr/bin/env python3
"""Switch the PC between gaming and normal power and service settings."""

from __future__ import annotations

import os
import re
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path
from subprocess import DEVNULL, PIPE

GAMING_GPU_INDEX = 0
GAMING_GPU_POWER_LIMIT_W = 350  # RTX 3090 reference TDP; nvidia-undervolt.nix owns the normal limit.
ACTIVE_MARKER = Path("/run/gaming-mode.active")
AI_SERVICES = ("llama-swap.service", "ollama.service")
SYSTEMCTL = "/run/current-system/sw/bin/systemctl"
NVIDIA_SMI = "/run/current-system/sw/bin/nvidia-smi"
CPUFREQ_ROOT = Path("/sys/devices/system/cpu")
SUDO = "/run/wrappers/bin/sudo"
USAGE = "Usage: gaming-mode on|off|status"


def report_error(error: Exception) -> int:
    print(f"gaming-mode: {error}", file=sys.stderr)
    return 1


def best_effort(action: Callable[..., object], *args: object, **kwargs: object) -> int:
    try:
        action(*args, **kwargs)
    except (OSError, subprocess.CalledProcessError) as error:
        return report_error(error)
    return 0


def write_cpufreq(name: str, value: str) -> int:
    try:
        paths = sorted(CPUFREQ_ROOT.glob(f"cpu*/cpufreq/{name}"))
    except OSError as error:
        return report_error(error)
    rc = 0
    for path in paths:
        if os.access(path, os.W_OK):
            rc |= best_effort(path.write_text, f"{value}\n")
    return rc


def query(
    cmd: list[str], *, stdout: int = PIPE, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str] | None:
    try:
        return subprocess.run(cmd, stdout=stdout, stderr=DEVNULL, text=True, errors="replace", env=env)
    except OSError:
        return None


def systemctl(*args: str) -> None:
    subprocess.run([SYSTEMCTL, *args], check=True)


def turn_on() -> int:
    ACTIVE_MARKER.write_text("")
    systemctl("stop", *AI_SERVICES)
    if os.access(NVIDIA_SMI, os.X_OK):
        probe = query([NVIDIA_SMI, "--query-gpu=name", "--format=csv,noheader"], stdout=DEVNULL)
        if probe is not None and probe.returncode == 0:
            subprocess.run(
                [NVIDIA_SMI, "-i", str(GAMING_GPU_INDEX), f"--power-limit={GAMING_GPU_POWER_LIMIT_W}"],
                stdout=DEVNULL, check=True,
            )
    return write_cpufreq("scaling_governor", "performance")


def turn_off() -> int:
    rc = write_cpufreq("scaling_governor", "powersave")
    # amd-pstate-epp rejects EPP writes until the governor is powersave.
    rc |= write_cpufreq("energy_performance_preference", "balance_performance")
    rc |= best_effort(systemctl, "try-restart", "power-profiles-daemon.service")
    rc |= best_effort(systemctl, "restart", "nv-power-limit.service")
    rc |= best_effort(ACTIVE_MARKER.unlink, missing_ok=True)
    rc |= best_effort(systemctl, "start", *AI_SERVICES)
    return rc


def gpu_power() -> tuple[str, str | None]:
    result = query(
        [NVIDIA_SMI, "-i", str(GAMING_GPU_INDEX), "--query-gpu=power.limit", "--format=csv,noheader"],
        env={**os.environ, "LC_ALL": "C"},
    )
    power = result.stdout if result is not None and result.returncode == 0 else ""
    fields = power.partition("\n")[0].split()
    if not fields or not re.fullmatch(r"\d+(?:\.\d+)?", fields[0]):
        return "unavailable", None
    band = "high" if float(fields[0]) >= GAMING_GPU_POWER_LIMIT_W else "normal"
    return power.strip(), band


def cpufreq_values(name: str) -> list[str]:
    values = set()
    for path in CPUFREQ_ROOT.glob(f"cpu*/cpufreq/{name}"):
        try:
            values.update(line for line in path.read_text(errors="replace").splitlines() if line)
        except OSError:
            pass
    return sorted(values)


def status() -> int:
    states = []
    for service in AI_SERVICES:
        result = query([SYSTEMCTL, "is-active", service])
        state = result.stdout.strip() if result is not None else ""
        states.append(state)
        print(f"{service}: {state or 'unavailable'}")
    power, power_band = gpu_power()
    governors = cpufreq_values("scaling_governor")
    epps = cpufreq_values("energy_performance_preference")
    mode = "mixed"
    if all(state == "inactive" for state in states) and governors == ["performance"] and power_band == "high":
        if not epps or epps == ["performance"]:
            mode = "on"
    elif all(state == "active" for state in states) and governors == ["powersave"] and power_band == "normal":
        if "performance" not in epps:
            mode = "off"
    print(f"GPU {GAMING_GPU_INDEX} power limit: {power}")
    print(f"CPU governor: {','.join(governors) or 'unavailable'}")
    print(f"CPU EPP: {','.join(epps) or 'unavailable'}")
    print(f"gaming-mode: {mode}")
    return 0


def main(argv: list[str]) -> int:
    action = argv[0] if len(argv) == 1 else ""
    if action in ("-h", "--help"):
        print(USAGE)
        return 0
    if action == "status":
        return status()
    if action not in ("on", "off"):
        print(USAGE, file=sys.stderr)
        return 2
    try:
        if os.geteuid() != 0:
            os.execv(SUDO, [SUDO, "-n", os.path.realpath(__file__), action])
            return 0
        return turn_on() if action == "on" else turn_off()
    except subprocess.CalledProcessError as error:
        report_error(error)
        return error.returncode if error.returncode > 0 else 1
    except OSError as error:
        return report_error(error)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
