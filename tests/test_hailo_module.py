"""Unit & security tests for RVDK Layer 3 Hailo NPU module (src/mods/hailo/forge.sh)."""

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
HAILO_FORGE = REPO_ROOT / "src" / "mods" / "hailo" / "forge.sh"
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
    pytest.skip("Bash >= 4.0 is required for RVDK Hailo module tests")
    raise AssertionError("unreachable")


BASH_BIN = _find_bash()


def _extract_bash_function(file_path: Path, fn_name: str) -> str:
    text = file_path.read_text(encoding="utf-8")
    pattern = re.compile(rf"(?ms)^{re.escape(fn_name)}\(\)\s*\{{.*?\n\}}")
    match = pattern.search(text)
    assert match is not None, f"Could not extract {fn_name}() from {file_path}"
    return match.group(0)


def test_hailo_help_and_bootstrap_dispatch() -> None:
    for cmd in (
        [BASH_BIN, str(HAILO_FORGE), "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "hailo", "--help"],
        [BASH_BIN, str(BOOTSTRAP_SH), "mods/hailo", "--help"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, proc.stderr
        assert "Usage: sudo rvdk mods/hailo" in proc.stdout
        assert "--if-present" in proc.stdout
        assert "--force-build" in proc.stdout


def test_hailo_rejected_on_riscv32_nommu() -> None:
    proc = subprocess.run(
        [
            BASH_BIN,
            str(BOOTSTRAP_SH),
            "mods/hailo",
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


def test_hailo_catalog_lookup_matches_kernel_slug(tmp_path: Path) -> None:
    fn_src = _extract_bash_function(HAILO_FORGE, "_hailo_pinned_bundle_sha256")
    sha = "a" * 64
    cat_file = tmp_path / "bundles.json"
    cat_file.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "release_tag": "rvdk-v2",
                "bundles": {
                    "hailo": {
                        "4.24.0": {
                            "spacemit-k1-6.6.63-ky": {
                                "bundle": "hailo-4.24.0-spacemit-k1-6.6.63-ky.tar.zst",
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
HAILO_VERSION="4.24.0"
{fn_src}
_hailo_pinned_bundle_sha256 "spacemit-k1-6.6.63-ky" "hailo-4.24.0-spacemit-k1-6.6.63-ky.tar.zst" "{cat_file}"
"""
    proc = subprocess.run([BASH_BIN, "-c", script], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.strip() == sha

    # Mismatched kernel release returns empty
    script_miss = f"""
set -euo pipefail
HAILO_VERSION="4.24.0"
{fn_src}
_hailo_pinned_bundle_sha256 "spacemit-k1-6.12.0-other" "hailo-4.24.0-spacemit-k1-6.12.0-other.tar.zst" "{cat_file}"
"""
    proc_miss = subprocess.run(
        [BASH_BIN, "-c", script_miss], capture_output=True, text=True, check=False
    )
    assert proc_miss.returncode == 0, proc_miss.stderr
    assert proc_miss.stdout.strip() == ""


def test_hailo_symlink_validator_allows_soname_and_rejects_escape(tmp_path: Path) -> None:
    fn_src = _extract_bash_function(HAILO_FORGE, "_hailo_validate_extracted_symlinks")

    good_dir = tmp_path / "good"
    lib_dir = good_dir / "usr" / "local" / "lib"
    lib_dir.mkdir(parents=True)
    real_so = lib_dir / "libhailort.so.4.24.0"
    real_so.write_bytes(b"ELF")
    os.symlink("libhailort.so.4.24.0", lib_dir / "libhailort.so.4")
    os.symlink("libhailort.so.4", lib_dir / "libhailort.so")

    def _run_validator(target_dir: Path) -> subprocess.CompletedProcess[str]:
        script = f"""
set -euo pipefail
log_fatal() {{ printf 'FATAL: %s\\n' "$1" >&2; exit 1; }}
{fn_src}
_hailo_validate_extracted_symlinks "{target_dir}"
"""
        return subprocess.run([BASH_BIN, "-c", script], capture_output=True, text=True, check=False)

    ok_res = _run_validator(good_dir)
    assert ok_res.returncode == 0, ok_res.stderr

    # Absolute symlink must be rejected
    abs_dir = tmp_path / "abs"
    abs_dir.mkdir()
    os.symlink("/etc/passwd", abs_dir / "evil")
    abs_res = _run_validator(abs_dir)
    assert abs_res.returncode != 0
    assert "absolute symlink" in abs_res.stderr

    # Relative escaping symlink must be rejected
    esc_dir = tmp_path / "esc"
    esc_dir.mkdir()
    outside = tmp_path / "outside.txt"
    outside.write_text("secret", encoding="utf-8")
    os.symlink("../outside.txt", esc_dir / "escape")
    esc_res = _run_validator(esc_dir)
    assert esc_res.returncode != 0
    assert "escaping staging root" in esc_res.stderr


def test_hailo_catalog_json_contains_hailo_section() -> None:
    data = json.loads(BUNDLE_CATALOG.read_text(encoding="utf-8"))
    assert data["schema_version"] == 1
    assert "hailo" in data["bundles"]
    assert "4.24.0" in data["bundles"]["hailo"]


def test_hailo_and_blackhole_modules_link_usr_bin_for_sudo_secure_path() -> None:
    """Ensure Hailo & Blackhole CLIs also expose /usr/bin symlinks for stripped sudo secure_path."""
    hailo_src = HAILO_FORGE.read_text(encoding="utf-8")
    assert "/usr/bin/hailortcli" in hailo_src
    assert "ln -sf /usr/local/bin/hailortcli /usr/bin/hailortcli" in hailo_src

    blackhole_forge = REPO_ROOT / "src" / "mods" / "blackhole" / "forge.sh"
    bh_src = blackhole_forge.read_text(encoding="utf-8")
    assert "/usr/bin/tt-smi" in bh_src
    assert "ln -sf /usr/local/bin/tt-smi /usr/bin/tt-smi" in bh_src
