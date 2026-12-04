# /// script
# dependencies = ["PyYAML"]
# ///

import importlib.util
import io
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import yaml

SPEC = importlib.util.spec_from_file_location(
    "download_models", Path(__file__).with_name("download-models.py")
)
assert SPEC and SPEC.loader
download_models = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(download_models)


class DownloadModelsTests(unittest.TestCase):
    def test_dispatches_downloads_using_the_configured_model_and_projector(self):
        model_url = "https://example.invalid/model.gguf"
        projector_url = "https://example.invalid/projector.gguf"
        models = {
            "vision": {"cmd": "llama-server --hf-repo example/vision --hf-file first.gguf"},
            "text": {"cmd": "llama-server -hf example/text:Q8_0 --no-mmproj"},
            "text-alias": {"cmd": "llama-server --no-mmproj-auto --hf-repo example/text"},
            "explicit": {"cmd": f"llama-server --model-url {model_url} --mmproj-url {projector_url}"},
            "local": {"cmd": "llama-server --model local.gguf --no-mmproj"},
        }
        with TemporaryDirectory() as directory:
            config = Path(directory) / "llama-swap.yaml"
            config.write_text(yaml.safe_dump({"models": models}, sort_keys=False))
            with (
                patch.object(download_models, "CONFIG_YAML_PATH", str(config)),
                patch.object(download_models.subprocess, "run") as run,
                redirect_stdout(io.StringIO()),
            ):
                download_models.main()
        self.assertEqual(
            [call.args[0] for call in run.call_args_list],
            [
                ["llama", "download", "--hf-repo", "example/vision", "--hf-file", "first.gguf"],
                ["llama", "download", "-hf", "example/text:Q8_0", "--no-mmproj"],
                ["llama", "download", "--no-mmproj-auto", "--hf-repo", "example/text"],
                [
                    "llama-cli", "--model-url", model_url, "--mmproj-url", projector_url,
                    "--single-turn", "-p", "System check", "-n", "1", "--no-display-prompt",
                ],
            ],
        )


if __name__ == "__main__":
    unittest.main()
