"""Unit & security tests for RVDK Layer 3 Tenstorrent Blackhole module (src/mods/blackhole/forge.sh)."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
BOOTSTRAP_SH = REPO_ROOT / "bootstrap.sh"
BLACKHOLE_FORGE = REPO_ROOT / "src" / "mods" / "blackhole" / "forge.sh"
BUNDLE_CATALOG = REPO_ROOT / "src" / "catalog" / "bundles.json"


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
    pytest.skip("Bash >= 4.0 is required for RVDK Blackhole module tests")
    raise AssertionError("unreachable")


BASH_BIN = _find_bash()


def _extract_bash_function(file_path: Path, fn_name: str) -> str:
    text = file_path.read_text(encoding="utf-8")
    pattern = re.compile(rf"(?ms)^{re.escape(fn_name)}\(\)\s*\{{.*?\n\}}")
    match = pattern.search(text)
    assert match is not None, f"Could not extract {fn_name}() from {file_path}"
    return match.group(0)


def test_blackhole_help_and_bootstrap_dispatch() -> None:
    for cmd in (
        [BASH_BIN, str(BLACKHOLE_FORGE), "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "blackhole", "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "tenstorrent", "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "mods/blackhole", "--help"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, proc.stderr
        assert "Usage: sudo rvdk mods/blackhole" in proc.stdout
        assert "--if-present" in proc.stdout
        assert "--force-build" in proc.stdout
        assert "--prebuilt-only" in proc.stdout


def test_blackhole_rejected_on_riscv32_nommu() -> None:
    proc = subprocess.run(
        [
            BASH_BIN,
            str(BOOTSTRAP_SH),
            "mods/blackhole",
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


def test_blackhole_catalog_lookup_matches_kernel_slug(tmp_path: Path) -> None:
    fn_src = _extract_bash_function(BLACKHOLE_FORGE, "_blackhole_pinned_bundle_sha256")
    sha = "b" * 64
    cat_file = tmp_path / "bundles.json"
    cat_file.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "release_tag": "rvdk-v2",
                "bundles": {
                    "blackhole": {
                        "2.13.0": {
                            "ultrarisc-dp1000-6.6.141-ur-dp1000-rvck": {
                                "bundle": "blackhole-2.13.0-ultrarisc-dp1000-6.6.141-ur-dp1000-rvck.tar.zst",
                                "sha256": sha,
                                "release_tag": "rvdk-v2",
                            }
                        }
                    }
                },
            }
        ),
        encoding="utf-8",
    )

    script = f"""
set -euo pipefail
BLACKHOLE_VERSION="2.13.0"
{fn_src}
_blackhole_pinned_bundle_sha256 "ultrarisc-dp1000-6.6.141-ur-dp1000-rvck" "blackhole-2.13.0-ultrarisc-dp1000-6.6.141-ur-dp1000-rvck.tar.zst" "{cat_file}"
"""
    proc = subprocess.run([BASH_BIN, "-c", script], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.strip() == sha

    # Mismatched kernel release returns empty
    script_miss = f"""
set -euo pipefail
BLACKHOLE_VERSION="2.13.0"
{fn_src}
_blackhole_pinned_bundle_sha256 "ultrarisc-dp1000-6.12.0-other" "blackhole-2.13.0-ultrarisc-dp1000-6.12.0-other.tar.zst" "{cat_file}"
"""
    proc_miss = subprocess.run(
        [BASH_BIN, "-c", script_miss], capture_output=True, text=True, check=False
    )
    assert proc_miss.returncode == 0, proc_miss.stderr
    assert proc_miss.stdout.strip() == ""


def test_blackhole_symlink_validator_allows_relative_and_rejects_escape(tmp_path: Path) -> None:
    fn_src = _extract_bash_function(BLACKHOLE_FORGE, "_blackhole_validate_extracted_symlinks")

    good_dir = tmp_path / "good"
    wheels_dir = good_dir / "wheels"
    wheels_dir.mkdir(parents=True)
    real_f = wheels_dir / "tt_smi-6.8.2-py3-none-any.whl"
    real_f.write_bytes(b"PK")
    os.symlink("tt_smi-6.8.2-py3-none-any.whl", wheels_dir / "latest.whl")

    def _run_validator(target_dir: Path) -> subprocess.CompletedProcess[str]:
        script = f"""
set -euo pipefail
log_fatal() {{ printf 'FATAL: %s\\n' "$1" >&2; exit 1; }}
{fn_src}
_blackhole_validate_extracted_symlinks "{target_dir}"
"""
        return subprocess.run([BASH_BIN, "-c", script], capture_output=True, text=True, check=False)

    ok_res = _run_validator(good_dir)
    assert ok_res.returncode == 0, ok_res.stderr

    abs_dir = tmp_path / "abs"
    abs_dir.mkdir()
    os.symlink("/etc/passwd", abs_dir / "evil")
    abs_res = _run_validator(abs_dir)
    assert abs_res.returncode != 0
    assert "absolute symlink" in abs_res.stderr

    esc_dir = tmp_path / "esc"
    esc_dir.mkdir()
    outside = tmp_path / "outside.txt"
    outside.write_text("secret", encoding="utf-8")
    os.symlink("../outside.txt", esc_dir / "escape")
    esc_res = _run_validator(esc_dir)
    assert esc_res.returncode != 0
    assert "escaping staging root" in esc_res.stderr


def test_blackhole_catalog_json_contains_pinned_titan_bundle() -> None:
    data = json.loads(BUNDLE_CATALOG.read_text(encoding="utf-8"))
    assert data["schema_version"] == 1
    assert "blackhole" in data["bundles"]
    assert "2.13.0" in data["bundles"]["blackhole"]
    entry = data["bundles"]["blackhole"]["2.13.0"]["ultrarisc-dp1000-6.6.141-ur-dp1000-rvck"]
    assert entry["bundle"] == "blackhole-2.13.0-ultrarisc-dp1000-6.6.141-ur-dp1000-rvck.tar.zst"
    assert entry["release_tag"] == "rvdk-v2"
    assert re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]) is not None
