"""Unit & security tests for RVDK Layer 3 Tenstorrent tt-toplike module (src/mods/tt-toplike/forge.sh)."""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
BOOTSTRAP_SH = REPO_ROOT / "bootstrap.sh"
TT_TOPLIKE_FORGE = REPO_ROOT / "src" / "mods" / "tt-toplike" / "forge.sh"
BUNDLE_CATALOG = REPO_ROOT / "src" / "catalog" / "bundles.json"

TITAN_TT_TOPLIKE_SHA256 = "199d8541aeb9b40a282b9408d3ad39a951b3c99b2104d65a28296a031b981e37"


def _find_bash() -> str:
    for candidate in (
        shutil.which("bash"),
        "/opt/homebrew/bin/bash",
        "/usr/local/bin/bash",
        "/bin/bash",
    ):
        if not candidate or not Path(candidate).is_file():
            continue
        proc = subprocess.run(
            [candidate, "-c", 'printf "%s" "${BASH_VERSINFO[0]}"'],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.isdigit() and int(proc.stdout) >= 4:
            return candidate
    pytest.skip("Bash >= 4.0 is required for RVDK tt-toplike module tests")
    raise AssertionError("unreachable")


BASH_BIN = _find_bash()


def _extract_bash_function(file_path: Path, fn_name: str) -> str:
    text = file_path.read_text(encoding="utf-8")
    pattern = re.compile(rf"(?ms)^{re.escape(fn_name)}\(\)\s*\{{.*?\n\}}")
    match = pattern.search(text)
    assert match is not None, f"Could not extract {fn_name}() from {file_path}"
    return match.group(0)


def _write_exe(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _make_install_shim(bin_dir: Path, log_path: Path) -> Path:
    return _write_exe(
        bin_dir / "install",
        f"""#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "{log_path}"
is_dir="false"
mode=""
args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d) is_dir="true"; shift ;;
        -m) mode="${{2:-}}"; shift 2 ;;
        -o|-g) shift 2 ;;
        --) shift; while [[ $# -gt 0 ]]; do args+=("$1"); shift; done ;;
        *) args+=("$1"); shift ;;
    esac
done
if [[ "$is_dir" == "true" ]]; then
    for d in "${{args[@]}}"; do
        mkdir -p "$d"
        [[ -n "$mode" ]] && chmod "$mode" "$d"
    done
else
    dst="${{args[-1]}}"
    src_count=$(( ${{#args[@]}} - 1 ))
    for (( i=0; i<src_count; i++ )); do
        s="${{args[$i]}}"
        if [[ -d "$dst" || "$dst" == */ ]]; then
            mkdir -p "$dst"
            out="${{dst%/}}/$(basename "$s")"
        else
            mkdir -p "$(dirname "$dst")"
            out="$dst"
        fi
        cp -f "$s" "$out"
        [[ -n "$mode" ]] && chmod "$mode" "$out"
    done
fi
""",
    )


def test_tt_toplike_help_and_bootstrap_dispatch() -> None:
    for cmd in (
        [BASH_BIN, str(TT_TOPLIKE_FORGE), "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "tt-toplike", "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "toplike", "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "mods/tt-toplike", "--help"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, proc.stderr
        assert "Usage: sudo rvdk mods/tt-toplike" in proc.stdout
        assert "--if-present" in proc.stdout
        assert "--force-build" in proc.stdout
        assert "--jobs" in proc.stdout
        assert "--prebuilt-only" in proc.stdout


def test_tt_toplike_rejected_on_riscv32_nommu() -> None:
    proc = subprocess.run(
        [
            BASH_BIN,
            str(BOOTSTRAP_SH),
            "mods/tt-toplike",
            "--board",
            "waveshare/esp32-p4-wifi6",
            "--os",
            "esp-idf",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode != 0
    combined = proc.stdout + proc.stderr
    assert "unsupported on riscv32 / nommu" in combined


def test_tt_toplike_catalog_lookup_and_embedded_fallback(tmp_path: Path) -> None:
    fn_src = _extract_bash_function(TT_TOPLIKE_FORGE, "_tt_toplike_pinned_bundle_sha256")
    sha = "c" * 64
    cat_file = tmp_path / "bundles.json"
    cat_file.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "release_tag": "rvdk-v2",
                "bundles": {
                    "tt-toplike": {
                        "0.19.0": {
                            "ultrarisc-dp1000": {
                                "bundle": "tt-toplike-0.19.0-ultrarisc-dp1000.tar.zst",
                                "sha256": sha,
                                "release_tag": "rvdk-v2",
                            },
                            "wrong-tag": {
                                "bundle": "tt-toplike-0.19.0-wrong-tag.tar.zst",
                                "sha256": "d" * 64,
                                "release_tag": "rvdk-v999",
                            },
                        }
                    }
                },
            }
        ),
        encoding="utf-8",
    )

    script = f"""
set -euo pipefail
TT_TOPLIKE_VERSION="0.19.0"
{fn_src}
printf 'HIT=%s\\n' "$(_tt_toplike_pinned_bundle_sha256 "ultrarisc-dp1000" "tt-toplike-0.19.0-ultrarisc-dp1000.tar.zst" "{cat_file}")"
printf 'BAD_NAME=%s\\n' "$(_tt_toplike_pinned_bundle_sha256 "ultrarisc-dp1000" "wrong.tar.zst" "{cat_file}")"
printf 'BAD_TAG=%s\\n' "$(_tt_toplike_pinned_bundle_sha256 "wrong-tag" "tt-toplike-0.19.0-wrong-tag.tar.zst" "{cat_file}")"
printf 'MISS=%s\\n' "$(_tt_toplike_pinned_bundle_sha256 "sifive-p550" "tt-toplike-0.19.0-sifive-p550.tar.zst" "{cat_file}")"
printf 'FALLBACK=%s\\n' "$(_tt_toplike_pinned_bundle_sha256 "ultrarisc-dp1000" "tt-toplike-0.19.0-ultrarisc-dp1000.tar.zst" "{tmp_path / 'absent.json'}")"
"""
    proc = subprocess.run([BASH_BIN, "-c", script], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr
    assert f"HIT={sha}\n" in proc.stdout
    assert "BAD_NAME=\n" in proc.stdout
    assert "BAD_TAG=\n" in proc.stdout
    assert "MISS=\n" in proc.stdout
    assert f"FALLBACK={TITAN_TT_TOPLIKE_SHA256}\n" in proc.stdout


def test_tt_toplike_catalog_json_contains_pinned_titan_bundle() -> None:
    data = json.loads(BUNDLE_CATALOG.read_text(encoding="utf-8"))
    assert data["schema_version"] == 1
    assert "tt-toplike" in data["bundles"]
    assert "0.19.0" in data["bundles"]["tt-toplike"]
    entry = data["bundles"]["tt-toplike"]["0.19.0"]["ultrarisc-dp1000"]
    assert entry["bundle"] == "tt-toplike-0.19.0-ultrarisc-dp1000.tar.zst"
    assert entry["release_tag"] == "rvdk-v2"
    assert entry["sha256"] == TITAN_TT_TOPLIKE_SHA256
    assert re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]) is not None


@pytest.mark.parametrize(
    ("slug", "expected"),
    [
        ("ultrarisc-dp1000", "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb,+zbc,+zbs"),
        ("spacemit-k1", "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb,+zbc,+zbs"),
        ("spacemit-k3", "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb,+zbc,+zbs"),
        ("sifive-p550", "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb"),
        ("starfive-jh7110", "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb"),
        ("sifive-fu740", "-C target-cpu=generic-rv64"),
        ("riscv64-generic", "-C target-cpu=generic-rv64"),
        ("linux-amd64", ""),
        ("linux-arm64", ""),
    ],
)
def test_tt_toplike_rustflags_for_target(slug: str, expected: str) -> None:
    fn_src = _extract_bash_function(TT_TOPLIKE_FORGE, "_tt_toplike_rustflags_for_target")
    proc = subprocess.run(
        [BASH_BIN, "-c", f'set -euo pipefail\n{fn_src}\n_tt_toplike_rustflags_for_target "{slug}"'],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    got = proc.stdout.strip()
    assert got == expected
    assert "+v" not in got
    assert "+zfhmin" not in got
    assert "+rva22" not in got


def test_tt_toplike_stage_built_binary_installs_regular_and_rejects_symlinks(
    tmp_path: Path,
) -> None:
    bin_dir = tmp_path / "bin"
    install_log = tmp_path / "install.log"
    _make_install_shim(bin_dir, install_log)
    fn_src = _extract_bash_function(TT_TOPLIKE_FORGE, "_tt_toplike_stage_built_binary")

    # Happy path
    stage_ok = tmp_path / "stage_ok"
    (stage_ok / "usr" / "bin").mkdir(parents=True)
    (stage_ok / "usr" / "bin" / "tt-toplike").write_bytes(b"#!/bin/sh\necho tt-toplike 0.19.0\n")
    dst_ok = tmp_path / "out_ok" / "usr" / "bin" / "tt-toplike"

    ok_proc = subprocess.run(
        [
            BASH_BIN,
            "-c",
            f'set -euo pipefail\nlog_fatal() {{ printf "FATAL: %s\\n" "$1" >&2; exit 1; }}\n{fn_src}\n_tt_toplike_stage_built_binary "{stage_ok}" "{dst_ok}"',
        ],
        env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
        capture_output=True,
        text=True,
        check=False,
    )
    assert ok_proc.returncode == 0, ok_proc.stderr
    assert dst_ok.is_file()
    assert stat.S_IMODE(dst_ok.stat().st_mode) == 0o755
    assert "-m 0755 -o root -g root" in install_log.read_text(encoding="utf-8")

    # Symlink binary rejected
    secret = tmp_path / "secret"
    secret.write_text("SECRET", encoding="utf-8")
    stage_sym = tmp_path / "stage_sym"
    (stage_sym / "usr" / "bin").mkdir(parents=True)
    (stage_sym / "usr" / "bin" / "tt-toplike").symlink_to(secret)
    dst_sym = tmp_path / "out_sym" / "usr" / "bin" / "tt-toplike"

    sym_proc = subprocess.run(
        [
            BASH_BIN,
            "-c",
            f'set -euo pipefail\nlog_fatal() {{ printf "FATAL: %s\\n" "$1" >&2; exit 1; }}\n{fn_src}\n_tt_toplike_stage_built_binary "{stage_sym}" "{dst_sym}"',
        ],
        env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
        capture_output=True,
        text=True,
        check=False,
    )
    assert sym_proc.returncode != 0
    assert "symlink or non-regular" in sym_proc.stderr
    assert not dst_sym.exists()

    # Symlinked usr/bin directory rejected
    outside_bin = tmp_path / "outside_bin"
    outside_bin.mkdir()
    (outside_bin / "tt-toplike").write_bytes(b"evil")
    stage_dir_sym = tmp_path / "stage_dir_sym"
    (stage_dir_sym / "usr").mkdir(parents=True)
    (stage_dir_sym / "usr" / "bin").symlink_to(outside_bin)
    dst_dir_sym = tmp_path / "out_dir_sym" / "usr" / "bin" / "tt-toplike"

    dir_sym_proc = subprocess.run(
        [
            BASH_BIN,
            "-c",
            f'set -euo pipefail\nlog_fatal() {{ printf "FATAL: %s\\n" "$1" >&2; exit 1; }}\n{fn_src}\n_tt_toplike_stage_built_binary "{stage_dir_sym}" "{dst_dir_sym}"',
        ],
        env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
        capture_output=True,
        text=True,
        check=False,
    )
    assert dir_sym_proc.returncode != 0
    assert "symlinked or invalid" in dir_sym_proc.stderr
    assert not dst_dir_sym.exists()


def test_tt_toplike_module_security_invariants() -> None:
    text = TT_TOPLIKE_FORGE.read_text(encoding="utf-8")
    assert "tar --no-same-owner --no-same-permissions -I zstd -xf" in text
    assert "Refusing tt-toplike bundle containing symbolic links" in text
    assert "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL" in text
    assert "declare -F" not in text
    assert "/usr/bin/tt-toplike" in text
    assert "/usr/bin/tt-toplike-tui" in text
