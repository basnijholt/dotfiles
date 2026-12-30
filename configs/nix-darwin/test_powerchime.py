import plistlib
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from runpy import run_path
from unittest.mock import Mock, call

install = run_path(str(Path(__file__).with_name("powerchime.py")))["install"]

DOMAIN = "com.apple.PowerChime"
KEY = "ChimeOnNoHardware"
USER = call("export", DOMAIN, "-")
HOST = call("-currentHost", "export", DOMAIN, "-")
WRITE = call("write", DOMAIN, KEY, "-bool", "true")


class PowerChimeTests(unittest.TestCase):
    def run_install(self, *responses):
        defaults = Mock(
            side_effect=[
                plistlib.dumps(value) if isinstance(value, (dict, list)) else value
                for value in responses
            ]
        )
        with redirect_stderr(StringIO()) as warnings, redirect_stdout(StringIO()):
            install(defaults)
        return defaults.call_args_list, warnings.getvalue()

    def test_absent_in_both_scopes_writes_only_one_key_and_reads_back(self):
        self.assertEqual(
            self.run_install({"Other": False}, {}, b"", {KEY: True}),
            ([USER, HOST, WRITE, USER], ""),
        )

    def test_already_true_is_a_no_op(self):
        self.assertEqual(self.run_install({KEY: True}, {}), ([USER, HOST], ""))

    def test_existing_alternatives_or_non_boolean_true_are_left_alone(self):
        for user, host in [
            ({KEY: False}, {}),
            ({KEY: 1}, {}),
            ({KEY: "true"}, {}),
            ({"ChimeOnAllHardware": False}, {}),
            ({KEY: True}, {"ChimeOnAllHardware": True}),
            ({}, {KEY: True}),
        ]:
            with self.subTest(user=user, host=host):
                calls, warnings = self.run_install(user, host)
                self.assertEqual(calls, [USER, HOST])
                self.assertIn("left unchanged", warnings)

    def test_unreadable_exports_are_not_treated_as_absence(self):
        for response in [
            b"",
            b"<?xml version='1.0'?><plist>",
            [],
            subprocess.CalledProcessError(1, "defaults"),
        ]:
            with self.subTest(response=response):
                calls, warnings = self.run_install({}, response)
                self.assertEqual(calls, [USER, HOST])
                self.assertIn("could not read", warnings)

    def test_write_and_readback_failures_warn(self):
        for responses, expected in [
            ((subprocess.CalledProcessError(1, "defaults"),), [USER, HOST, WRITE]),
            ((b"", {KEY: 1}), [USER, HOST, WRITE, USER]),
        ]:
            with self.subTest(responses=responses):
                calls, warnings = self.run_install({}, {}, *responses)
                self.assertEqual(calls, expected)
                self.assertIn("verify", warnings)
