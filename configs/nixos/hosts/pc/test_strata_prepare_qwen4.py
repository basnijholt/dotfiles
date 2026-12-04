import importlib.util
import json
import subprocess
import sys
from pathlib import Path
from types import ModuleType, SimpleNamespace

import pytest


@pytest.fixture
def prepared(tmp_path, monkeypatch):
    # Use the real preparation logic, with no upstream checkout or model data.
    control = ModuleType("strata_control")
    control.qwen4_family = SimpleNamespace(
        GGUF_PROFILE_FILE="expert-profile-40x256.bin",
        GGUF_MTP_PACKED="mtp.gguf",
        MTP_REPO="Qwen/test",
        HF_REVISION="fixture",
        write_uniform_profile=lambda path: path.write_bytes(b"profile"),
    )
    monkeypatch.setitem(sys.modules, "strata_control", control)
    monkeypatch.setattr(sys, "path", sys.path.copy())
    script = Path(__file__).with_name("strata-prepare-qwen4.py")
    spec = importlib.util.spec_from_file_location("strata_prepare_qwen4", script)
    assert spec and spec.loader
    prep = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(prep)

    old, new, out = (tmp_path / name for name in ("old", "new", "out"))
    for snapshot in (old, new):
        for rel in prep.INPUTS.values():
            source = snapshot / rel
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_text(snapshot.name)

    def run(tool, *args):
        dest = args[args.index("--out") + 1]
        if tool == "qwen4_split_gguf.py":
            dest.write_bytes(args[args.index("--gguf") + 1].read_bytes())
        elif tool == "iq_pack.py":
            source = args[args.index("--gguf") + 1]
            assert source.is_file()
            (dest / "tokenizer").mkdir(parents=True)
            for file in (
                "native_experts.txt",
                "tokenizer/vocab.json",
                "tokenizer/chat_template.jinja",
                "tokenizer/merges.txt",
                "tokenizer/token_type.json",
                "tokenizer/tokenizer.json",
                "index.txt",
                "dense.bin",
            ):
                (dest / file).write_bytes(b"pack")
            (dest / "conversions.json").write_text(
                json.dumps(
                    {
                        "source_shards": [
                            {"name": source.name, "size": source.stat().st_size},
                        ]
                    }
                )
            )
            (dest / "compat-bf16.json").write_text(json.dumps({"source": str(source)}))
        elif tool == "mtp_fetch.py":
            dest.mkdir(exist_ok=True)
        elif tool == "mtp_pack.py":
            dest.write_bytes(b"MTP")
        elif tool == "mtp_rt.py":
            dest.mkdir()
            for file in ("dense.bin", "dense.txt", "experts.bin", "experts.txt"):
                (dest / file).write_bytes(b"rt")
        else:
            pytest.fail(f"unexpected tool: {tool}")

    monkeypatch.setattr(prep, "run", run)
    prep.prepare(old, out, force=False)
    return prep, old, new, out


def published(out):
    fingerprints = {}
    for path in sorted(out.rglob("*")):
        if path.name == ".prepare.lock":
            continue
        st = path.lstat()
        content = (
            path.readlink()
            if path.is_symlink()
            else path.read_bytes()
            if path.is_file()
            else None
        )
        fingerprints[path.relative_to(out)] = (st.st_ino, st.st_mtime_ns, content)
    return fingerprints


@pytest.mark.parametrize(
    "failed_tool",
    ["qwen4_split_gguf.py", "iq_pack.py", "mtp_fetch.py", "mtp_pack.py", "mtp_rt.py"],
)
def test_failed_force_preserves_published_files(prepared, monkeypatch, failed_tool):
    prep, _, new, out = prepared
    before = published(out)
    run = prep.run

    def fail_after_writing(tool, *args):
        run(tool, *args)
        if tool == failed_tool:
            raise subprocess.CalledProcessError(1, tool)

    monkeypatch.setattr(prep, "run", fail_after_writing)
    with pytest.raises(subprocess.CalledProcessError, match=failed_tool):
        prep.prepare(new, out, force=True)
    assert published(out) == before
    assert not list(out.glob(".prepare-*"))


def test_validates_all_links_before_preparing(prepared, monkeypatch):
    prep, _, new, out = prepared
    mmproj = out / "mmproj-BF16.gguf"
    mmproj.unlink()
    mmproj.write_bytes(b"not a symlink")
    before = published(out)
    monkeypatch.setattr(prep, "run", lambda *_: pytest.fail("unexpected rebuild"))

    with pytest.raises(ValueError, match="refusing to replace non-symlink"):
        prep.prepare(new, out, force=True)
    assert published(out) == before


def test_successful_force_switches_snapshot_and_then_skips_rebuild(
    prepared, monkeypatch
):
    prep, _, new, out = prepared
    with pytest.raises(ValueError, match="use --force"):
        prep.prepare(new, out, force=False)
    before = published(out)
    run = prep.run

    def check_source(tool, *args):
        if tool == "iq_pack.py":
            source = args[args.index("--gguf") + 1]
            stage = args[args.index("--out") + 1].parent
            assert source == stage / "trunk40.gguf"
            assert source.read_bytes() == b"new"
            assert (out / "trunk40.gguf").read_bytes() == before[Path("trunk40.gguf")][
                2
            ]
        run(tool, *args)

    monkeypatch.setattr(prep, "run", check_source)
    prep.prepare(new, out, force=True)
    for name, rel in prep.INPUTS.items():
        assert (out / name).readlink() == new / rel
    assert (out / "trunk40.gguf").read_bytes() == b"new"
    pack = out / "pack"
    assert json.loads((pack / "compat-bf16.json").read_text())["source"] == str(
        out / "trunk40.gguf"
    )
    for file in pack.rglob("*"):
        if file.is_file():
            assert b".prepare-" not in file.read_bytes(), file

    monkeypatch.setattr(prep, "run", lambda *_: pytest.fail("unexpected rebuild"))
    prep.prepare(new, out, force=False)


@pytest.mark.parametrize(
    "file",
    [
        "index.txt",
        "tokenizer/merges.txt",
        "tokenizer/token_type.json",
        "tokenizer/tokenizer.json",
    ],
)
def test_repack_uses_existing_trunk(prepared, monkeypatch, file):
    prep, old, _, out = prepared
    trunk = out / "trunk40.gguf"
    inode = trunk.stat().st_ino
    managed = out / "pack" / file
    managed.unlink()
    run = prep.run

    def check_source(tool, *args):
        assert tool == "iq_pack.py"
        assert args[args.index("--gguf") + 1] == trunk
        run(tool, *args)

    monkeypatch.setattr(prep, "run", check_source)
    prep.prepare(old, out, force=False)
    assert managed.is_file()
    assert trunk.stat().st_ino == inode


@pytest.mark.parametrize("file", ["compat-bf16.json", "index.txt"])
def test_unexpected_pack_metadata_is_not_published(prepared, monkeypatch, file):
    prep, _, new, out = prepared
    before = published(out)
    run = prep.run

    def change_metadata(tool, *args):
        run(tool, *args)
        if tool == "iq_pack.py":
            pack = args[args.index("--out") + 1]
            source = args[args.index("--gguf") + 1]
            (pack / file).write_text("{}" if file.endswith(".json") else str(source))

    monkeypatch.setattr(prep, "run", change_metadata)
    with pytest.raises(ValueError, match=file):
        prep.prepare(new, out, force=True)
    assert published(out) == before


@pytest.mark.parametrize("file", ["pack/full/weights.bin", "mtp-rt/dense.bin"])
def test_uninitialized_output_refuses_existing_artifacts(prepared, monkeypatch, file):
    prep, old, _, initialized = prepared
    out = initialized.with_name("uninitialized")
    path = out / file
    path.parent.mkdir(parents=True)
    path.write_bytes(b"existing weights")
    before = published(out)
    monkeypatch.setattr(prep, "run", lambda *_: pytest.fail("unexpected rebuild"))

    with pytest.raises(ValueError, match="use --force"):
        prep.prepare(old, out, force=False)
    assert published(out) == before


@pytest.mark.parametrize("unmanaged", ["file", "directory", "symlink"])
def test_repair_refuses_unmanaged_pack_entries(prepared, monkeypatch, unmanaged):
    prep, old, _, out = prepared
    pack = out / "pack"
    (pack / "tokenizer" / "merges.txt").unlink()
    if unmanaged == "file":
        (pack / "unrelated.bin").write_bytes(b"keep me")
    elif unmanaged == "directory":
        (pack / "full").mkdir()
    else:
        vocab = pack / "tokenizer" / "vocab.json"
        vocab.unlink()
        vocab.symlink_to(out / "trunk40.gguf")
    before = published(out)
    monkeypatch.setattr(prep, "run", lambda *_: pytest.fail("unexpected rebuild"))

    with pytest.raises(ValueError, match="unmanaged.*use --force"):
        prep.prepare(old, out, force=False)
    assert published(out) == before


@pytest.mark.parametrize(
    ("name", "kind"),
    [
        ("pack", "symlink"),
        ("pack", "file"),
        ("mtp-rt", "symlink"),
        ("mtp-rt", "file"),
        ("trunk40.gguf", "symlink"),
        ("trunk40.gguf", "directory"),
        ("expert-profile-40x256.bin", "symlink"),
        ("expert-profile-40x256.bin", "directory"),
    ],
)
def test_force_refuses_wrong_output_types(prepared, monkeypatch, name, kind):
    prep, old, _, initialized = prepared
    out = initialized.with_name("unsafe")
    out.mkdir()
    path = out / name
    if kind == "symlink":
        path.symlink_to(initialized / name)
    elif kind == "directory":
        path.mkdir()
    else:
        path.write_bytes(b"not a directory")
    before = published(out)
    monkeypatch.setattr(prep, "run", lambda *_: pytest.fail("unexpected rebuild"))

    with pytest.raises(ValueError, match=f"refusing to replace.*{name}"):
        prep.prepare(old, out, force=True)
    assert published(out) == before
