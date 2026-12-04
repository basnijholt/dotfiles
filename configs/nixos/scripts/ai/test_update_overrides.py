# /// script
# requires-python = ">=3.11"
# dependencies = [
#     "requests",
# ]
# ///

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

SCRIPT_PATH = Path(__file__).with_name("update-overrides.py")
SPEC = importlib.util.spec_from_file_location("update_overrides", SCRIPT_PATH)
assert SPEC and SPEC.loader
update_overrides = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = update_overrides
SPEC.loader.exec_module(update_overrides)

placeholder = update_overrides.placeholder
HASHES = [placeholder("fixture", i) for i in range(5)]
OLD_REV = "a" * 40
NEW_REV = "b" * 40
API_HEADERS = {"Authorization": "Bearer test-token"}
CONTENT = f"""
    packageOverrides = pkgs: {{
      ollama =
        let
          llamaCppSrc = pkgs.fetchFromGitHub {{
            tag = "b100";
            hash = "{HASHES[0]}";
          }};
        in
        rec {{
          version = "0.35.1";
          src = pkgs.fetchFromGitHub {{ hash = "{HASHES[1]}"; }};
          vendorHash = "{HASHES[2]}";
        }};

      llama-cpp = pkgs.llama-cpp.overrideAttrs (oldAttrs: rec {{
        version = "12549";
        src = pkgs.fetchFromGitHub {{
          rev = "{OLD_REV}";
          hash = "{HASHES[4]}";
        }};
      }});

      llama-swap =
        let
          version = "262";
        in
        pkgs.fetchurl {{ hash = "{HASHES[3]}"; }};
    }};
"""


@patch.dict("os.environ", clear=True)
@patch.object(update_overrides.subprocess, "run")
class GitHubHeadersTests(unittest.TestCase):
    def test_prefers_gh_token_over_github_token(self, run):
        with patch.dict("os.environ", GH_TOKEN="gh-token", GITHUB_TOKEN="github-token"):
            self.assertEqual(
                update_overrides.github_headers(), {"Authorization": "Bearer gh-token"}
            )
        run.assert_not_called()

    def test_uses_github_token_when_gh_token_is_empty(self, run):
        with patch.dict("os.environ", GH_TOKEN="", GITHUB_TOKEN="github-token"):
            self.assertEqual(
                update_overrides.github_headers(),
                {"Authorization": "Bearer github-token"},
            )
        run.assert_not_called()

    def test_uses_gh_cli_when_env_tokens_are_unset(self, run):
        run.return_value = subprocess.CompletedProcess([], 0, "cli-token\n", "")

        self.assertEqual(
            update_overrides.github_headers(), {"Authorization": "Bearer cli-token"}
        )
        run.assert_called_once_with(
            ["gh", "auth", "token", "--hostname", "github.com"],
            capture_output=True,
            text=True,
            check=False,
            env=None,
        )

    def test_ignores_env_tokens_when_gh_host_is_enterprise(self, run):
        run.return_value = subprocess.CompletedProcess([], 0, "stored-token\n", "")
        with patch.dict(
            "os.environ",
            GH_HOST="tenant.ghe.com",
            GH_TOKEN="tenant-secret",
            GITHUB_TOKEN="tenant-fallback",
        ):
            self.assertEqual(
                update_overrides.github_headers(),
                {"Authorization": "Bearer stored-token"},
            )
        run.assert_called_once()
        self.assertEqual(run.call_args.kwargs["env"], {"GH_HOST": "tenant.ghe.com"})

    def test_no_header_when_gh_is_missing(self, run):
        run.side_effect = FileNotFoundError
        self.assertEqual(update_overrides.github_headers(), {})

    def test_no_header_when_gh_fails_or_produces_no_token(self, run):
        for status, stdout in [(1, "ignored\n"), (0, "\n")]:
            with self.subTest(status=status):
                run.return_value = subprocess.CompletedProcess([], status, stdout, "")
                self.assertEqual(update_overrides.github_headers(), {})


@patch.object(update_overrides, "github_headers", return_value=API_HEADERS)
@patch.object(update_overrides.requests, "get")
class GitHubRequestsTests(unittest.TestCase):
    def test_picks_highest_numeric_version_with_prefix(self, get, _):
        tags = ["v0.40.0-rc3", "v0.9.0", "v0.35.1", "b11430"]
        get.return_value = Mock(json=lambda: [{"tag_name": tag} for tag in tags])

        self.assertEqual(update_overrides.latest_release("o/r", "v"), "0.35.1")
        get.assert_called_once_with(
            "https://api.github.com/repos/o/r/releases", headers=API_HEADERS
        )

    def test_reads_build_number_from_last_page(self, get, _):
        last = "https://api.github.com/repositories/1/commits?per_page=1&page=12622"
        get.return_value = Mock(
            json=lambda: [{"sha": NEW_REV}], links={"last": {"url": last}}
        )

        self.assertEqual(update_overrides.latest_commit("o/r"), ("12622", NEW_REV))
        get.assert_called_once_with(
            "https://api.github.com/repos/o/r/commits",
            params={"per_page": 1},
            headers=API_HEADERS,
        )

    def test_retries_authenticated_401_once_without_headers(self, get, _):
        url = "https://api.github.com/repos/o/r/commits"
        params = {"per_page": 1}
        rejected = Mock(status_code=401)
        success = Mock(status_code=200)
        get.side_effect = [rejected, success]

        self.assertIs(update_overrides.github_get(url, params=params), success)
        self.assertEqual(
            get.call_args_list,
            [call(url, params=params, headers=API_HEADERS), call(url, params=params)],
        )
        rejected.raise_for_status.assert_not_called()
        success.raise_for_status.assert_called_once_with()

    def test_does_not_retry_unauthenticated_401(self, get, headers):
        error = update_overrides.requests.HTTPError
        headers.return_value = {}
        get.return_value = Mock(status_code=401)
        get.return_value.raise_for_status.side_effect = error

        with self.assertRaises(error):
            update_overrides.latest_release("o/r", "v")
        get.assert_called_once_with(
            "https://api.github.com/repos/o/r/releases", headers={}
        )

    def test_raw_github_content_is_unauthenticated(self, get, headers):
        get.return_value = Mock(text="b200\n")

        self.assertEqual(update_overrides.ollama_llama_cpp_tag("0.36.0"), "b200")
        get.assert_called_once_with(
            "https://raw.githubusercontent.com/ollama/ollama/v0.36.0/LLAMA_CPP_VERSION"
        )
        headers.assert_not_called()


class BumpTests(unittest.TestCase):
    @patch.object(update_overrides, "ollama_llama_cpp_tag", return_value="b200")
    @patch.object(update_overrides, "latest_release", return_value="0.36.0")
    def test_bumps_version_pin_and_only_this_packages_hashes(self, *_):
        updated = update_overrides.bump(CONTENT, "ollama")

        expected = CONTENT.replace("0.35.1", "0.36.0").replace("b100", "b200")
        for i in range(3):
            expected = expected.replace(HASHES[i], placeholder("ollama", i))
        self.assertEqual(updated, expected)

    @patch.object(update_overrides, "latest_commit", return_value=("12622", NEW_REV))
    def test_pins_master_package_to_newest_commit(self, _):
        updated = update_overrides.bump(CONTENT, "llama-cpp")

        expected = CONTENT.replace('"12549"', '"12622"').replace(OLD_REV, NEW_REV)
        self.assertEqual(
            updated, expected.replace(HASHES[4], placeholder("llama-cpp", 0))
        )

    @patch.object(update_overrides, "latest_commit", return_value=("12549", NEW_REV))
    def test_leaves_current_master_pin_alone(self, _):
        self.assertEqual(update_overrides.bump(CONTENT, "llama-cpp"), CONTENT)

    @patch.object(update_overrides, "latest_release", return_value="262")
    def test_leaves_up_to_date_package_alone(self, _):
        self.assertEqual(update_overrides.bump(CONTENT, "llama-swap"), CONTENT)


class ResolveHashesTests(unittest.TestCase):
    @patch.object(update_overrides, "hash_mismatch")
    def test_resolves_only_remaining_placeholders(self, hash_mismatch):
        content = CONTENT.replace(HASHES[1], placeholder("ollama", 1)).replace(
            HASHES[2], placeholder("ollama", 2)
        )
        hash_mismatch.side_effect = [
            (placeholder("ollama", 2), "sha256-vendor"),
            (placeholder("ollama", 1), "sha256-src"),
        ]

        with tempfile.TemporaryDirectory() as tmpdir:
            file = Path(tmpdir) / "overrides.nix"
            with patch.object(update_overrides, "FILE", file):
                updated = update_overrides.resolve_hashes(content, "ollama")
            self.assertEqual(file.read_text(), updated)

        expected = CONTENT.replace(HASHES[1], "sha256-src")
        self.assertEqual(updated, expected.replace(HASHES[2], "sha256-vendor"))


class HashMismatchTests(unittest.TestCase):
    @patch.object(update_overrides.subprocess, "run")
    def test_parses_nix_hash_mismatch(self, run):
        stderr = (
            "error: hash mismatch in fixed-output derivation '/nix/store/x.drv':\n"
            "         specified: sha256-old=\n"
            "            got:    sha256-new=\n"
        )
        run.return_value = subprocess.CompletedProcess([], 1, "", stderr)

        self.assertEqual(
            update_overrides.hash_mismatch("ollama"), ("sha256-old=", "sha256-new=")
        )


if __name__ == "__main__":
    unittest.main()
