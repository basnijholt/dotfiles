import importlib.util
import io
import re
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("gaming_mode", HERE / "gaming-mode.py")
gaming_mode = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gaming_mode)


class GamingModeTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.marker = root / "active"
        self.nvidia_smi = root / "nvidia-smi"
        self.enterContext(patch.multiple(
            gaming_mode, ACTIVE_MARKER=self.marker, CPUFREQ_ROOT=root, NVIDIA_SMI=str(self.nvidia_smi)
        ))
        self.run_command = self.enterContext(patch.object(
            subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "")
        ))
        self.uid = self.enterContext(patch.object(gaming_mode.os, "geteuid", return_value=0))

    def cpu_file(self, name, value, cpu="cpu0"):
        path = self.marker.parent / cpu / "cpufreq" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value)
        return path

    def invoke(self, *argv):
        with redirect_stdout(io.StringIO()) as stdout, redirect_stderr(io.StringIO()) as stderr:
            rc = gaming_mode.main(list(argv))
        return rc, stdout.getvalue(), stderr.getvalue()

    def commands(self):
        return [call.args[0] for call in self.run_command.call_args_list]

    def test_on_truncates_marker_stops_ai_and_sets_gpu_before_cpu(self):
        self.marker.write_text("stale")
        self.nvidia_smi.touch(mode=0o755)
        governor = self.cpu_file("scaling_governor", "powersave\n")

        def run(cmd, **kwargs):
            self.assertEqual(self.marker.read_text(), "")
            self.assertEqual(governor.read_text(), "powersave\n")
            return subprocess.CompletedProcess(cmd, 0)

        self.run_command.side_effect = run
        self.assertEqual(self.invoke("on"), (0, "", ""))
        self.assertEqual(self.commands(), [
            [gaming_mode.SYSTEMCTL, "stop", *gaming_mode.AI_SERVICES],
            [str(self.nvidia_smi), "--query-gpu=name", "--format=csv,noheader"],
            [str(self.nvidia_smi), "-i", "0", "--power-limit=350"],
        ])
        self.assertEqual(governor.read_text(), "performance\n")

    def test_on_skips_missing_gpu_and_continues_after_governor_write_error(self):
        second = self.cpu_file("scaling_governor", "powersave\n", "cpu1")
        first = self.cpu_file("scaling_governor", "powersave\n")
        write = Path.write_text

        def write_governor(path, value):
            if path == first:
                self.assertEqual(second.read_text(), "powersave\n")
                raise OSError("governor write failed")
            return write(path, value)

        with patch.object(Path, "write_text", write_governor):
            rc, _, error = self.invoke("on")
        self.assertEqual(rc, 1)
        self.assertIn("governor write failed", error)
        self.assertEqual(second.read_text(), "performance\n")
        self.assertEqual(self.commands(), [[gaming_mode.SYSTEMCTL, "stop", *gaming_mode.AI_SERVICES]])

    def test_on_stop_failure_is_fail_fast(self):
        governor = self.cpu_file("scaling_governor", "powersave\n")
        self.run_command.side_effect = subprocess.CalledProcessError(5, "systemctl stop")
        self.assertEqual(self.invoke("on")[0], 5)
        self.assertTrue(self.marker.exists())
        self.assertEqual(governor.read_text(), "powersave\n")
        self.run_command.assert_called_once()

    def test_off_resets_cpu_then_restarts_power_services_and_always_starts_ai(self):
        self.marker.touch()
        governor = self.cpu_file("scaling_governor", "performance\n")
        epp = self.cpu_file("energy_performance_preference", "performance\n")
        write = Path.write_text

        def write_cpufreq(path, value):
            if path == epp:
                self.assertEqual(governor.read_text(), "powersave\n")
            return write(path, value)

        def run(cmd, **kwargs):
            self.assertEqual(epp.read_text(), "balance_performance\n")
            self.assertEqual(self.marker.exists(), cmd[1] != "start")
            if cmd[1] == "try-restart":
                raise subprocess.CalledProcessError(1, cmd)
            return subprocess.CompletedProcess(cmd, 0)

        self.run_command.side_effect = run
        with patch.object(Path, "write_text", write_cpufreq):
            self.assertEqual(self.invoke("off")[0], 1)
        self.assertEqual(self.commands(), [
            [gaming_mode.SYSTEMCTL, "try-restart", "power-profiles-daemon.service"],
            [gaming_mode.SYSTEMCTL, "restart", "nv-power-limit.service"],
            [gaming_mode.SYSTEMCTL, "start", *gaming_mode.AI_SERVICES],
        ])
        self.assertFalse(self.marker.exists())

    def test_status_reports_mode_and_unavailable_inputs_without_sudo(self):
        self.uid.return_value = 1000
        governor = self.cpu_file("scaling_governor", "")
        epp = self.cpu_file("energy_performance_preference", "")

        def run(cmd, **kwargs):
            if cmd[0] == gaming_mode.SYSTEMCTL:
                self.assertEqual(cmd[1], "is-active")
                return subprocess.CompletedProcess(cmd, 3 if state == "inactive" else 0, state + "\n")
            self.assertEqual(cmd, [str(self.nvidia_smi), "-i", "0", "--query-gpu=power.limit", "--format=csv,noheader"])
            self.assertEqual(kwargs["env"]["LC_ALL"], "C")
            if power == "unavailable":
                raise FileNotFoundError(cmd[0])
            return subprocess.CompletedProcess(cmd, 0, f" {power} \n")

        self.run_command.side_effect = run
        with patch.object(gaming_mode.os, "execv") as execv:
            for state, power, gov, pref, mode in (
                ("inactive", "350.00", "performance", "performance", "on"),
                ("inactive", "350.00", "performance", "unavailable", "on"),
                ("active", "349.99", "powersave", "balance_performance", "off"),
                ("active", "325", "powersave", "performance", "mixed"),
                ("active", "unavailable", "unavailable", "unavailable", "mixed"),
            ):
                with self.subTest(mode=mode, governor=gov, epp=pref):
                    for path, value in ((governor, gov), (epp, pref)):
                        if value == "unavailable":
                            path.unlink(missing_ok=True)
                        else:
                            path.write_text(f"{value}\n\n{value}\n")
                    expected = (
                        f"llama-swap.service: {state}\nollama.service: {state}\nGPU 0 power limit: {power}\n"
                        f"CPU governor: {gov}\nCPU EPP: {pref}\ngaming-mode: {mode}\n"
                    )
                    self.assertEqual(self.invoke("status"), (0, expected, ""))
            execv.assert_not_called()

    def test_cli_usage_and_exact_sudo_command(self):
        usage = "Usage: gaming-mode on|off|status\n"
        for arg in ("-h", "--help"):
            self.assertEqual(self.invoke(arg), (0, usage, ""))
        for args in ((), ("invalid",), ("status", "extra"), ("--help", "extra")):
            self.assertEqual(self.invoke(*args), (2, "", usage))
        self.uid.return_value = 1000
        for action in ("on", "off"):
            with patch.object(gaming_mode.os, "execv") as execv:
                self.invoke(action)
                execv.assert_called_once_with(
                    gaming_mode.SUDO, [gaming_mode.SUDO, "-n", str(HERE / "gaming-mode.py"), action]
                )
        self.run_command.assert_not_called()
        self.assertFalse(self.marker.exists())


class GamingModeConfigTest(unittest.TestCase):
    def test_nix_and_python_agree_on_marker_and_ai_services(self):
        nix = (HERE / "gaming.nix").read_text()
        marker = re.escape(str(gaming_mode.ACTIVE_MARKER))
        services = r"\s+".join(f'"{re.escape(service)}"' for service in gaming_mode.AI_SERVICES)
        self.assertRegex(nix, rf'activeMarker = "{marker}";')
        self.assertRegex(nix, rf"aiServices = \[\s*{services}\s*\];")
