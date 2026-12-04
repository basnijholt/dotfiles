#!/usr/bin/env -S uv run --script
# /// script
# dependencies = [
#   "PyYAML",
# ]
# ///
import os
import shlex
import subprocess
import sys

import yaml

CONFIG_YAML_PATH = "/etc/llama-swap/config.yaml"
MODEL_SOURCE_ARGS = {"-hf", "--hf-repo", "--model-url"}
DOWNLOAD_VALUE_ARGS = MODEL_SOURCE_ARGS | {"--hf-file", "--mmproj-url"}


def parse_args_from_cmd(cmd_str):
    """Extract model and projector download arguments from a llama-server command."""
    args = iter(shlex.split(cmd_str))
    relevant_args = []
    for arg in args:
        if arg in DOWNLOAD_VALUE_ARGS:
            value = next(args, None)
            if value is not None:
                relevant_args.extend((arg, value))
        elif arg in {"--no-mmproj", "--no-mmproj-auto"}:
            relevant_args.append(arg)
    return relevant_args


def download_model(dl_args):
    if "--mmproj-url" in dl_args:
        # Neither llama download nor llama-completion accepts an explicit projector URL.
        cli_cmd = [
            "llama-cli",
            *dl_args,
            "--single-turn",
            "-p",
            "System check",
            "-n",
            "1",
            "--no-display-prompt",
        ]
    else:
        # HF projector discovery works here without loading the model or its projector.
        cli_cmd = ["llama", "download", *dl_args]

    print(f"  Running: {shlex.join(cli_cmd)}")
    subprocess.run(cli_cmd, check=True, stdin=subprocess.DEVNULL)


def main():
    if not os.path.exists(CONFIG_YAML_PATH):
        print(f"Error: {CONFIG_YAML_PATH} not found.")
        sys.exit(1)

    print(f"Reading configuration from {CONFIG_YAML_PATH}...")
    with open(CONFIG_YAML_PATH, "r") as f:
        yaml_text = f.read()

    try:
        config = yaml.safe_load(yaml_text)
    except yaml.YAMLError as e:
        print(f"Error parsing YAML: {e}")
        sys.exit(1)

    models = config.get("models", {})

    print(f"Found {len(models)} models.")
    print("-" * 60)

    for model_name, model_config in models.items():
        cmd = model_config.get("cmd", "")
        if not cmd:
            print(f"Skipping {model_name}: No command found.")
            continue

        print(f"Processing model: {model_name}")
        dl_args = parse_args_from_cmd(cmd)

        if MODEL_SOURCE_ARGS.isdisjoint(dl_args):
            print("  Warning: No model download arguments found in command. Skipping.")
            continue

        try:
            download_model(dl_args)
            print("  -> Success/Verified.")
        except subprocess.CalledProcessError:
            print("  -> Failed (or maybe just interrupted).")
        except FileNotFoundError as error:
            print(
                f"  -> Error: {error.filename!r} not found in PATH. "
                "Please use llama.cpp build 12974 or newer."
            )
            return

        print("-" * 60)


if __name__ == "__main__":
    main()
