"""Prepare the cached Unsloth Qwen4 UD-Q5_K_XL GGUF for Strata (no GPU needed)."""

import argparse
import fcntl
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS.parent))  # Strata's terminal/strata_control
from strata_control import qwen4_family as qwen4

SNAPSHOTS = Path(
    "/home/basnijholt/.cache/huggingface/hub/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots"
)
QUANT = "UD-Q5_K_XL"
INPUTS = {
    "source-trunk.gguf": f"{QUANT}/Qwen4-35B-A3B-{QUANT}-00001-of-00002.gguf",
    "ple.gguf": f"{QUANT}/Qwen4-35B-A3B-{QUANT}-00002-of-00002.gguf",
    "mmproj-BF16.gguf": "mmproj-BF16.gguf",
}
PACK_FILES = (
    "dense.bin",
    "index.txt",
    "native_experts.txt",
    "conversions.json",
    "compat-bf16.json",
    "tokenizer/vocab.json",
    "tokenizer/chat_template.jinja",
)


def run(tool, *args):
    subprocess.run([sys.executable, str(TOOLS / tool), *map(str, args)], check=True)


def complete(path, files, source=None):
    since = source.stat().st_mtime_ns if source else 0
    return all(
        (p := path / name).is_file()
        and p.stat().st_size > 0
        and p.stat().st_mtime_ns >= since
        for name in files
    )


def stage_pack(pack, source, trunk):
    run("iq_pack.py", "--gguf", source, "--out", pack, "--compat-bf16")
    if not complete(pack, PACK_FILES):
        raise ValueError(f"iq_pack.py left an incomplete pack in {pack}")

    # v0.2.26 records the absolute --gguf path only in this provenance file.
    # The runtime indices and conversions.json use shard basenames or offsets.
    provenance = pack / "compat-bf16.json"
    data = json.loads(provenance.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("source") != str(source.absolute()):
        raise ValueError(
            f"{provenance}: expected iq_pack.py source {source.absolute()}"
        )
    if source != trunk:
        data["source"] = str(trunk.absolute())
        provenance.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

    # Fail closed if a future packer adds another staging path to its metadata.
    stage_name = pack.parent.name.encode()
    for path in pack.rglob("*"):
        if path.is_file() and path.suffix != ".bin" and stage_name in path.read_bytes():
            raise ValueError(f"{path}: unexpected staging path in pack metadata")


def prepare(hf_dir, out, force):
    snapshots = (
        [hf_dir]
        if hf_dir
        else sorted(
            SNAPSHOTS.glob("*/"), key=lambda path: path.stat().st_mtime_ns, reverse=True
        )
    )
    snapshot = next((s for s in snapshots if complete(s, INPUTS.values())), None)
    if snapshot is None:
        raise ValueError(f"no complete {QUANT} snapshot in {hf_dir or SNAPSHOTS}")
    out.mkdir(parents=True, exist_ok=True)
    with (out / ".prepare.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        links = {}
        for name, rel in INPUTS.items():
            target = (snapshot / rel).resolve(strict=True)
            link = out / name
            if link.is_symlink():
                if link.resolve() == target:
                    continue
                if link.exists() and not force:
                    raise ValueError(
                        f"{link} points to another snapshot; use --force to change it"
                    )
            elif link.exists():
                raise ValueError(f"refusing to replace non-symlink {link}")
            links[link] = target

        trunk = out / "trunk40.gguf"
        src = snapshot / INPUTS["source-trunk.gguf"]
        pack = out / "pack"
        profile = out / qwen4.GGUF_PROFILE_FILE
        rt = out / "mtp-rt"
        rebuild_trunk = (
            force
            or out / "source-trunk.gguf" in links
            or not complete(out, [trunk.name], src)
        )
        rebuild_pack = rebuild_trunk or not complete(pack, PACK_FILES, trunk)
        rebuild_profile = force or not complete(out, [profile.name])
        rebuild_rt = force or not complete(
            rt, ["dense.bin", "dense.txt", "experts.bin", "experts.txt"]
        )

        with tempfile.TemporaryDirectory(prefix=".prepare-", dir=out) as tmp:
            stage = Path(tmp)
            # Finish all builds before replacing any published model artifacts.
            staged_trunk = stage / trunk.name
            staged_pack = stage / pack.name
            if rebuild_trunk:
                run("qwen4_split_gguf.py", "--gguf", src, "--out", staged_trunk)
            if rebuild_pack:
                stage_pack(staged_pack, staged_trunk if rebuild_trunk else trunk, trunk)
            if rebuild_profile:
                qwen4.write_uniform_profile(stage / profile.name)
            if rebuild_rt:
                # The embedded MTP is Q6_K; mtp_qwen4_rt.py expects Unsloth's Q8_0 sidecar.
                # Use v0.2.26 setup's preferred pipeline on the pinned Qwen BF16 checkpoint.
                repo = f"https://huggingface.co/{qwen4.MTP_REPO}/resolve/{qwen4.HF_REVISION}/"
                work = stage / "mtp-bf16"
                packed = stage / qwen4.GGUF_MTP_PACKED
                run("mtp_fetch.py", "fetch", "--out", work, "--repo", repo)
                run("mtp_pack.py", "--src", work, "--experts", "q8_0", "--out", packed)
                run("mtp_rt.py", "--gguf", packed, "--out", stage / rt.name)

            if rebuild_trunk:
                staged_trunk.replace(trunk)
            if rebuild_pack:
                if pack.exists():
                    shutil.rmtree(pack)
                staged_pack.rename(pack)
            if rebuild_profile:
                (stage / profile.name).replace(profile)
            if rebuild_rt:
                if rt.exists():
                    shutil.rmtree(rt)
                (stage / rt.name).rename(rt)
            for link, target in links.items():
                (stage / link.name).symlink_to(target)
                (stage / link.name).replace(link)
    print(f"Strata Qwen4 model ready in {out}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--hf-dir",
        type=Path,
        help="Hugging Face snapshot (default: latest complete cached snapshot)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path("/var/lib/strata/models/qwen4-35b-a3b"),
        help="model output directory (default: %(default)s)",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="rebuild prepared outputs and allow replacing source symlinks",
    )
    args = parser.parse_args()
    try:
        prepare(args.hf_dir, args.out_dir.resolve(), args.force)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{parser.prog}: {exc}\n")


if __name__ == "__main__":
    main()
