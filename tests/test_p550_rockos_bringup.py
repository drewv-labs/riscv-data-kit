"""Unit tests for SiFive HiFive Premier P550 RockOS flasher and bring-up fixes."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def _find_bash() -> str:
    for cand in ("/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return "bash"


BASH_BIN = _find_bash()


def test_p550_media_manifest_declares_pinned_rockos_fastboot() -> None:
    manifest = json.loads((REPO_ROOT / "src" / "boards" / "sifive" / "p550" / "media.json").read_text(encoding="utf-8"))
    rockos = manifest["media"]["rockos"]
    assert rockos["mode"] == "fastboot"
    assert rockos["script"] == "flash-rockos.sh"
    assert len(rockos["sha256"]) == 64
    for key in ("bootloader", "boot", "root"):
        art = rockos["artifacts"][key]
        assert art["url"].startswith("https://")
        assert art["fallback_url"].startswith("https://")
        assert len(art["sha256"]) == 64


def test_p550_rockos_flasher_dry_run_via_script_and_cli() -> None:
    for cmd in (
        [BASH_BIN, str(REPO_ROOT / "src" / "boards" / "sifive" / "p550" / "flash-rockos.sh"), "--dry-run"],
        [BASH_BIN, str(REPO_ROOT / "src" / "boards" / "sifive" / "p550" / "flash-rockos.sh"), "--nor-only", "--dry-run"],
        [BASH_BIN, str(REPO_ROOT / "bootstrap.sh"), "flash", "p550", "rockos", "--dry-run"],
    ):
        res = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, check=False)
        assert res.returncode == 0, res.stdout + res.stderr
        assert "[DRY-RUN] Preflight passed for sifive/p550 (rockos | fastboot" in res.stdout


def test_p550_hdmi_quirk_recognizes_rockos_display_subsystem_at_zero(tmp_path: Path) -> None:
    plat_base = tmp_path / "drivers"
    (plat_base / "es_drm" / "soc:display-subsystem@0").mkdir(parents=True)
    res = subprocess.run(
        [BASH_BIN, str(REPO_ROOT / "src" / "boards" / "sifive" / "p550" / "quirks" / "hdmi.sh"), "status", "--force"],
        cwd=str(REPO_ROOT),
        env={
            **os.environ,
            "RVDK_SOC": "eswin/eic7700x",
            "RVDK_DT_MODEL": "SiFive HiFive Premier P550",
            "RVDK_P550_PLAT_DRV_BASE": str(plat_base),
        },
        capture_output=True,
        text=True,
        check=False,
    )
    assert res.returncode == 0, res.stdout + res.stderr
    assert "enabled (crashcart-ready)" in res.stdout


def test_apt_stale_cn_lists_preserves_active_rockos_iscas_repo() -> None:
    src = (REPO_ROOT / "src" / "lib" / "apt.sh").read_text(encoding="utf-8")
    assert "_tok_active" in src
    assert "mirror.iscas.ac.cn/rockos/*" in src


def test_eic7700x_deeptune_and_pg18_abi_fallback_hooks() -> None:
    eic_dt = (REPO_ROOT / "src" / "bsp" / "eswin" / "eic7700x" / "deeptune.sh").read_text(encoding="utf-8")
    assert "eic7700_npu" in eic_dt
    assert "eic7700_dsp" in eic_dt
    assert "/lib/firmware/eic7700_dsp_fw" in eic_dt

    pg18 = (REPO_ROOT / "src" / "mods" / "postgresql" / "18-7-io_uring" / "forge.sh").read_text(encoding="utf-8")
    assert "apt-get install -s --no-install-recommends" in pg18
    assert "ABI-incompatible with host OS" in pg18

    apt_os = (REPO_ROOT / "src" / "os" / "bootstrap-apt.sh").read_text(encoding="utf-8")
    assert "loginctl terminate-user" in apt_os
