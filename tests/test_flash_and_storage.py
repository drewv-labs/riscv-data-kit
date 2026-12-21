"""Mocked-subprocess regression tests for lib/flash.sh, lib/bsp.sh, and lib/storage_guard.sh."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import time
from pathlib import Path
from types import ModuleType

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent


def _find_bash() -> str:
    for candidate in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"):
        if not candidate or not Path(candidate).is_file():
            continue
        proc = subprocess.run(
            [candidate, "-c", "printf '%s' \"${BASH_VERSINFO[0]}\""],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.isdigit() and int(proc.stdout) >= 4:
            return candidate
    pytest.skip("Bash >= 4.0 is required for RVDK shell library tests")
    raise AssertionError("unreachable")


BASH_BIN = _find_bash()


def _run_bash(script: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        [BASH_BIN, "-c", script],
        capture_output=True,
        text=True,
        env=merged_env,
        check=False,
    )


def _write_exe(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _make_darwin_uname_shim(bin_dir: Path) -> None:
    real_uname = shutil.which("uname") or "/usr/bin/uname"
    _write_exe(
        bin_dir / "uname",
        f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-s" ]]; then
    printf 'Darwin\\n'
    exit 0
fi
exec "{real_uname}" "$@"
""",
    )


def _make_diskutil_shim(bin_dir: Path, info_output: str, call_log: Path | None = None) -> None:
    log_stmt = f'printf "%s\\n" "$*" >> "{call_log}"' if call_log else ":"
    _write_exe(
        bin_dir / "diskutil",
        f"""#!/usr/bin/env bash
{log_stmt}
case "${{1:-}}" in
    info)
        cat <<'EOF'
{info_output}
EOF
        exit 0
        ;;
    unmountDisk|eject)
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
""",
    )


class TestFlashMacosDiskutilInterlock:
    @pytest.mark.parametrize(
        ("label", "disk_arg", "diskutil_info"),
        [
            (
                "apple_silicon_apfs_synthesized_internal",
                "/dev/disk3",
                """   Device Identifier:         disk3
   Device Node:               /dev/disk3
   Device / Media Name:       APPLE SSD AP1024Q
   Device Location:           Internal
   Removable Media:           Fixed
   Virtual:                   Yes
   Disk Size:                 1.0 TB (1000204886016 Bytes)""",
            ),
            (
                "external_virtual_yes",
                "/dev/disk4",
                """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       Virtual Disk Image
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   Yes
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
            ),
            (
                "external_fixed_non_removable",
                "/dev/disk4",
                """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       USB NVMe Enclosure
   Device Location:           External
   Removable Media:           Fixed
   Virtual:                   No
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
            ),
            (
                "missing_fields_fail_closed",
                "/dev/disk4",
                """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       Unknown Device
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
            ),
        ],
    )
    def test_macos_diskutil_rejects_unsafe_or_missing_metadata(
        self, tmp_path: Path, label: str, disk_arg: str, diskutil_info: str
    ) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(bin_dir, diskutil_info)

        tiny_img = tmp_path / "tiny.img"
        tiny_img.write_bytes(b"small")

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main vf2 sd "{disk_arg}" --image "{tiny_img}" -y
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode != 0, f"{label} unexpectedly succeeded: {proc.stdout}"
        assert "Safety Interlock:" in proc.stderr, proc.stderr
        assert "rejected" in proc.stderr, proc.stderr

    def test_macos_diskutil_allows_external_removable_non_virtual(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk SDDR-B531
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
        )

        # Tiny custom image stops cleanly AFTER passing the diskutil interlock and size ceiling check
        tiny_img = tmp_path / "tiny.img"
        tiny_img.write_bytes(b"small")

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main vf2 sd /dev/disk4 --image "{tiny_img}" -y
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode != 0
        assert "Target macOS Media : /dev/disk4 -> /dev/rdisk4" in proc.stdout
        assert "Using custom image" in proc.stdout
        assert "is only 5 bytes (< 100 MiB)" in proc.stderr
        assert "requires External, non-Virtual, Removable media" not in proc.stderr


class TestUbootExt4AtomicStaging:
    def _setup_p550_uboot_ext4_env(
        self, tmp_path: Path
    ) -> tuple[dict[str, str], Path, Path, Path, str, Path, Path, Path, Path]:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk USB Stick
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
        )

        e2fs_prefix = tmp_path / "e2fsprogs"
        mkfs_log = tmp_path / "mkfs.log"
        mkfs_contents_log = tmp_path / "mkfs_contents.log"
        _write_exe(
            e2fs_prefix / "sbin" / "mkfs.ext4",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{mkfs_log}"
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-d" ]]; then
        ls -A "$arg" >> "{mkfs_contents_log}"
    fi
    prev="$arg"
done
exit 0
""",
        )
        _write_exe(
            bin_dir / "brew",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "--prefix" && "${{2:-}}" == "e2fsprogs" ]]; then
    printf '%s\\n' "{e2fs_prefix}"
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "sudo",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "-v" ]]; then
    exit 0
fi
exec "$@"
""",
        )
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        dd_log = tmp_path / "dd.log"
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{dd_log}"
exit 0
""",
        )

        zstd_log = tmp_path / "zstd.log"
        _write_exe(
            bin_dir / "zstd",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{zstd_log}"
printf 'UBOOT_EXT4_STAGED_PAYLOAD_BYTES\\n'
""",
        )

        # 100 MiB + 1 byte sparse source archive passes the >= 100 MiB size check in <1ms
        src_img = tmp_path / "p550-test.img.zst"
        with src_img.open("wb") as fh:
            fh.seek(104857600)
            fh.write(b"\x00")
        src_sha = hashlib.sha256(src_img.read_bytes()).hexdigest()

        cache_dir = tmp_path / "cache"
        stage_dir = cache_dir / "p550-usb-stage"
        staged_img = stage_dir / "ubuntu-24.04-preinstalled-server-riscv64.img"
        stage_stamp = cache_dir / "p550-usb-stage.rvdk-stage.sha256"

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_CACHE_DIR": str(cache_dir),
        }
        return env, src_img, stage_dir, staged_img, src_sha, stage_stamp, zstd_log, mkfs_log, mkfs_contents_log

    def test_uboot_ext4_atomic_staging_create_reuse_and_recover(self, tmp_path: Path) -> None:
        env, src_img, stage_dir, staged_img, src_sha, stage_stamp, zstd_log, mkfs_log, mkfs_contents_log = (
            self._setup_p550_uboot_ext4_env(tmp_path)
        )
        expected_staged_sha = hashlib.sha256(b"UBOOT_EXT4_STAGED_PAYLOAD_BYTES\n").hexdigest()
        payload_name = "ubuntu-24.04-preinstalled-server-riscv64.img"
        legacy_internal_stamp = stage_dir / f"{payload_name}.rvdk-stage.sha256"

        flash_cmd = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main p550 usb /dev/disk4 --image "{src_img}" --sha256 "{src_sha}" -y
"""
        # 1. Initial atomic decompression writes external .rvdk-stage.sha256 and leaves ONLY .img in stage_dir
        run1 = _run_bash(flash_cmd, env=env)
        assert run1.returncode == 0, run1.stderr
        assert staged_img.is_file()
        assert stage_stamp.is_file()
        assert stage_stamp.parent != stage_dir
        assert not legacy_internal_stamp.exists()
        assert [p.name for p in stage_dir.iterdir()] == [payload_name]
        assert stage_stamp.read_text(encoding="utf-8").strip() == f"{src_sha} {expected_staged_sha}"
        assert len(zstd_log.read_text(encoding="utf-8").splitlines()) == 1
        assert "-O ^metadata_csum_seed,^orphan_file" in mkfs_log.read_text(encoding="utf-8")
        # macOS uboot_ext4 must build a local ext4 image first and stream with dd bs=4m (never 4K mkfs directly on /dev/rdisk*)
        mkfs_line1 = mkfs_log.read_text(encoding="utf-8").splitlines()[0]
        assert "/dev/rdisk4" not in mkfs_line1
        assert "/dev/disk4" not in mkfs_line1
        dd_lines = (tmp_path / "dd.log").read_text(encoding="utf-8").splitlines()
        assert len(dd_lines) == 1
        assert "of=/dev/rdisk4" in dd_lines[0] or "of=/dev/disk4" in dd_lines[0]
        assert "bs=4m" in dd_lines[0]
        assert list(stage_stamp.parent.glob(".rvdk-p550-ext4.*")) == []

        # 2. Valid re-run reuses cached image without re-decompressing and purges any stale internal stamp
        legacy_internal_stamp.write_text("stale\n", encoding="utf-8")
        run2 = _run_bash(flash_cmd, env=env)
        assert run2.returncode == 0, run2.stderr
        assert "Reusing verified decompressed staging payload" in run2.stdout
        assert len(zstd_log.read_text(encoding="utf-8").splitlines()) == 1
        assert [p.name for p in stage_dir.iterdir()] == [payload_name]

        # 3. Tampered/truncated staged image is rejected with warning and atomically re-decompressed
        staged_img.write_bytes(b"CORRUPT")
        run3 = _run_bash(flash_cmd, env=env)
        assert run3.returncode == 0, run3.stderr
        assert "failed SHA-256 verification" in run3.stdout
        assert len(zstd_log.read_text(encoding="utf-8").splitlines()) == 2
        assert staged_img.read_bytes() == b"UBOOT_EXT4_STAGED_PAYLOAD_BYTES\n"
        assert [p.name for p in stage_dir.iterdir()] == [payload_name]
        assert stage_stamp.read_text(encoding="utf-8").strip() == f"{src_sha} {expected_staged_sha}"

        # 4. Missing sidecar is rejected with warning and atomically re-decompressed
        stage_stamp.unlink()
        run4 = _run_bash(flash_cmd, env=env)
        assert run4.returncode == 0, run4.stderr
        assert "is missing verification sidecar" in run4.stdout
        assert len(zstd_log.read_text(encoding="utf-8").splitlines()) == 3
        assert [p.name for p in stage_dir.iterdir()] == [payload_name]
        assert stage_stamp.read_text(encoding="utf-8").strip() == f"{src_sha} {expected_staged_sha}"

        # 5. Mismatched sidecar is rejected with warning and atomically re-decompressed
        stage_stamp.write_text(f"{'0' * 64} {expected_staged_sha}\n", encoding="utf-8")
        run5 = _run_bash(flash_cmd, env=env)
        assert run5.returncode == 0, run5.stderr
        assert "does not match source archive SHA-256" in run5.stdout
        assert len(zstd_log.read_text(encoding="utf-8").splitlines()) == 4
        assert [p.name for p in stage_dir.iterdir()] == [payload_name]
        assert stage_stamp.read_text(encoding="utf-8").strip() == f"{src_sha} {expected_staged_sha}"
        assert mkfs_contents_log.read_text(encoding="utf-8").splitlines() == [payload_name] * 5


class TestRewriteLabelToken:
    @pytest.mark.parametrize(
        ("lib_rel", "fn_name"),
        [
            ("src/lib/flash.sh", "_rvdk_flash_rewrite_label_token"),
            ("src/lib/bsp.sh", "_rvdk_bsp_rewrite_label_token"),
        ],
    )
    def test_token_bounded_label_rewrite_and_regex_metachar_safety(
        self, lib_rel: str, fn_name: str
    ) -> None:
        sample = (
            "LABEL=armbi_root\n"
            "root=LABEL=armbi_root,ro console=ttyS0\n"
            'append="root=LABEL=armbi_root rw"\n'
            "opt='LABEL=armbi_root'\n"
            "LABEL=armbi_root2\n"
            "LABEL=armbi_root_bak\n"
            "root=LABEL=my_armbi_root\n"
        )
        expected = (
            "LABEL=rvdk_sd_root\n"
            "root=LABEL=rvdk_sd_root,ro console=ttyS0\n"
            'append="root=LABEL=rvdk_sd_root rw"\n'
            "opt='LABEL=rvdk_sd_root'\n"
            "LABEL=armbi_root2\n"
            "LABEL=armbi_root_bak\n"
            "root=LABEL=my_armbi_root\n"
        )
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/{lib_rel}"
{fn_name} "armbi_root" "rvdk_sd_root" <<'EOF'
{sample.rstrip()}
EOF
"""
        proc = _run_bash(script)
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout == expected

        # Regex metacharacters in old/new labels must be treated as literals, never regex/backrefs
        meta_in = (
            "root=LABEL=a.b+c[1](x)*,ro\n"
            "LABEL=aXb+c[1](x)*\n"
            "LABEL=a.b+c[1](x)*_extra\n"
        )
        meta_expected = (
            "root=LABEL=new&\\1$lbl,ro\n"
            "LABEL=aXb+c[1](x)*\n"
            "LABEL=a.b+c[1](x)*_extra\n"
        )
        meta_script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/{lib_rel}"
{fn_name} 'a.b+c[1](x)*' 'new&\\1$lbl' <<'EOF'
{meta_in.rstrip()}
EOF
"""
        meta_proc = _run_bash(meta_script)
        assert meta_proc.returncode == 0, meta_proc.stderr
        assert meta_proc.stdout == meta_expected


class TestStorageGuard:
    def _load_guard_without_blk_dev_stat(self, tmp_path: Path) -> Path:
        guard_src = (REPO_ROOT / "src" / "lib" / "storage_guard.sh").read_text(encoding="utf-8")
        needle = '[[ -b "$dev" ]] || log_fatal "Block device not found: ${dev}"'
        assert needle in guard_src
        # Only relax -b to -e in the temp test copy so Interlock 1/2/3 run verbatim without root block nodes
        patched = tmp_path / "storage_guard_test.sh"
        patched.write_text(
            guard_src.replace(needle, '[[ -e "$dev" ]] || log_fatal "Block device not found: ${dev}"', 1),
            encoding="utf-8",
        )
        return patched

    def test_lsblk_mountpoints_multiline_escaped_and_legacy_fallback(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"

        # Case 1: Multi-line MOUNTPOINTS with '/' on second line
        _write_exe(
            bin_dir / "lsblk",
            """#!/usr/bin/env bash
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    printf '/mnt/data\\n/\\n'
    exit 0
fi
exit 0
""",
        )
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
_rvdk_lsblk_mountpoints /dev/nvme0n1
rvdk_device_backs_os_or_swap /dev/nvme0n1
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.splitlines() == ["/mnt/data", "/"]

        # Case 2: Escaped \\n and \\x0a separators in MOUNTPOINTS
        _write_exe(
            bin_dir / "lsblk",
            """#!/usr/bin/env bash
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    printf '%s\\n' '/mnt/data\\n/mnt/extra\\x0a/var'
    exit 0
fi
exit 0
""",
        )
        proc2 = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc2.returncode == 0, proc2.stderr
        assert proc2.stdout.splitlines() == ["/mnt/data", "/mnt/extra", "/var"]

        # Case 3: MOUNTPOINTS unsupported (exits non-zero), fallback to MOUNTPOINT
        _write_exe(
            bin_dir / "lsblk",
            """#!/usr/bin/env bash
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    exit 1
fi
if [[ "$*" == *"MOUNTPOINT"* ]]; then
    printf '/boot\\n'
    exit 0
fi
exit 0
""",
        )
        proc3 = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc3.returncode == 0, proc3.stderr
        assert proc3.stdout.splitlines() == ["/boot"]

        # Case 4: Non-OS mountpoint only -> rvdk_device_backs_os_or_swap returns 1
        _write_exe(
            bin_dir / "lsblk",
            """#!/usr/bin/env bash
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    printf '/mnt/scratch\\n'
    exit 0
fi
exit 0
""",
        )
        proc4 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
if rvdk_device_backs_os_or_swap /dev/nvme0n1; then
    exit 1
fi
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc4.returncode == 0, proc4.stderr

    def test_interlock3_lsblk_p_parsing_child_blkid_and_no_force_wipe_bypass(
        self, tmp_path: Path
    ) -> None:
        # Real storage_guard.sh still fails closed when dev is not a block device
        non_blk = tmp_path / "not_a_block_dev"
        non_blk.write_text("", encoding="utf-8")
        real_fail = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
rvdk_assert_device_safe_to_wipe "{non_blk}" "false" "RVDK_NVME"
"""
        )
        assert real_fail.returncode != 0
        assert "Block device not found" in real_fail.stderr

        # Parse check: empty FSTYPE="" and spaces in LABEL="My Data Drive"
        parse_proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
_rvdk_storage_parse_lsblk_line 'PATH="/dev/nvme0n1p1" TYPE="part" FSTYPE="" LABEL="My Data Drive"'
printf '%s|%s|%s|%s\\n' "$_RVDK_SG_PATH" "$_RVDK_SG_TYPE" "$_RVDK_SG_FSTYPE" "$_RVDK_SG_LABEL"
"""
        )
        assert parse_proc.returncode == 0, parse_proc.stderr
        assert parse_proc.stdout.strip() == "/dev/nvme0n1p1|part||My Data Drive"

        patched_guard = self._load_guard_without_blk_dev_stat(tmp_path)
        bin_dir = tmp_path / "bin"
        fake_dev = tmp_path / "fake_nvme0n1"
        fake_dev.write_text("", encoding="utf-8")

        # Scenario A: lsblk reports empty FSTYPE on parent & child, but blkid on child catches RVDK_NVME.
        # Even with RVDK_NVME passed as the 3rd arg and force_wipe=false, it MUST fail closed.
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-P -o PATH,TYPE,FSTYPE,LABEL"*)
        printf 'PATH="%s" TYPE="disk" FSTYPE="" LABEL="My Data Drive"\\n' "{fake_dev}"
        printf 'PATH="%sp1" TYPE="part" FSTYPE="" LABEL=""\\n' "{fake_dev}"
        ;;
    *"-nr -o PATH"*)
        printf '%s\\n%sp1\\n' "{fake_dev}" "{fake_dev}"
        ;;
    *)
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
if [[ "$node" == "{fake_dev}p1" ]]; then
    case "$*" in
        *"-s TYPE"*) printf 'ext4\\n' ;;
        *"-s LABEL"*) printf 'RVDK_NVME\\n' ;;
    esac
fi
exit 0
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        child_blkid_fail = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_guard}"
rvdk_assert_device_safe_to_wipe "{fake_dev}" "false" "RVDK_NVME"
""",
            env=env,
        )
        assert child_blkid_fail.returncode != 0
        assert "contains existing 'ext4' superblock" in child_blkid_fail.stderr
        assert "label=RVDK_NVME" in child_blkid_fail.stderr

        # Scenario B: lsblk -P sees FSTYPE="xfs" with spaced LABEL="My Data Drive" -> fails closed even if 3rd arg matches
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-P -o PATH,TYPE,FSTYPE,LABEL"*)
        printf 'PATH="%s" TYPE="disk" FSTYPE="" LABEL=""\\n' "{fake_dev}"
        printf 'PATH="%sp1" TYPE="part" FSTYPE="xfs" LABEL="My Data Drive"\\n' "{fake_dev}"
        ;;
    *)
        ;;
esac
exit 0
""",
        )
        lsblk_fail = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_guard}"
rvdk_assert_device_safe_to_wipe "{fake_dev}" "false" "My Data Drive"
""",
            env=env,
        )
        assert lsblk_fail.returncode != 0
        assert "already contains 'xfs' signature (label=My Data Drive)" in lsblk_fail.stderr

    def test_rvdk_converge_fstab_entry_idempotent_and_in_place_update(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        systemctl_log = tmp_path / "systemctl.log"
        _write_exe(
            bin_dir / "systemctl",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{systemctl_log}"
exit 1
""",
        )
        fstab = tmp_path / "fstab"
        fstab.write_text(
            "# /etc/fstab\n"
            "UUID=root-1111  /  ext4  defaults  0  1\n"
            "UUID=boot-2222  /boot  vfat  defaults  0  2\n",
            encoding="utf-8",
        )

        entry1 = "LABEL=RVDK_NVME  /mnt/nvme_data  xfs  rw,noatime,nodiratime,nofail  0  2"
        entry2 = "LABEL=RVDK_NVME  /mnt/nvme_data  xfs  rw,noatime,nodiratime,logbufs=8,nofail  0  2"

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        # Pass 1: add -> [OK]
        run1 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
rvdk_converge_fstab_entry "LABEL=RVDK_NVME" "/mnt/nvme_data" "xfs" "{entry1}" "{fstab}"
""",
            env=env,
        )
        assert run1.returncode == 0, run1.stderr
        assert "[OK]" in run1.stdout
        assert not systemctl_log.exists()
        expected1 = (
            "# /etc/fstab\n"
            "UUID=root-1111  /  ext4  defaults  0  1\n"
            "UUID=boot-2222  /boot  vfat  defaults  0  2\n"
            f"{entry1}\n"
        )
        assert fstab.read_text(encoding="utf-8") == expected1

        # Pass 2: unchanged -> [SKIP], zero systemctl calls
        run2 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
rvdk_converge_fstab_entry "LABEL=RVDK_NVME" "/mnt/nvme_data" "xfs" "{entry1}" "{fstab}"
""",
            env=env,
        )
        assert run2.returncode == 0, run2.stderr
        assert "[SKIP]" in run2.stdout
        assert "[OK]" not in run2.stdout
        assert fstab.read_text(encoding="utf-8") == expected1
        assert not systemctl_log.exists()

        # Pass 3: matching mount with trailing slash updates existing line in-place
        run3 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
rvdk_converge_fstab_entry "LABEL=NEW_SPEC" "/mnt/nvme_data/" "xfs" "{entry2}" "{fstab}"
""",
            env=env,
        )
        assert run3.returncode == 0, run3.stderr
        assert "[OK]" in run3.stdout
        assert not systemctl_log.exists()
        expected2 = (
            "# /etc/fstab\n"
            "UUID=root-1111  /  ext4  defaults  0  1\n"
            "UUID=boot-2222  /boot  vfat  defaults  0  2\n"
            f"{entry2}\n"
        )
        assert fstab.read_text(encoding="utf-8") == expected2


class TestFlashP4AndMinImageMib:
    def _make_p4_boards_dir(
        self,
        tmp_path: Path,
        *,
        min_image_mib: int | None = 4,
    ) -> tuple[Path, Path]:
        boards_dir = tmp_path / "boards"
        p4_dir = boards_dir / "waveshare" / "esp32-p4-wifi6"
        p4_dir.mkdir(parents=True)
        spy_log = tmp_path / "flash_sd_spy.log"
        _write_exe(
            p4_dir / "flash-sd.sh",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" > "{spy_log}"
exit 0
""",
        )
        sd_spec: dict[str, object] = {
            "mode": "sd_bootstrap",
            "script": "flash-sd.sh",
            "description": "Waveshare ESP32-P4 SD provisioning",
            "root_label": "RVDK_P4_SD",
            "min_size_gib": 4,
        }
        if min_image_mib is not None:
            sd_spec["min_image_mib"] = min_image_mib

        manifest = {
            "schema_version": 1,
            "board": "waveshare/esp32-p4-wifi6",
            "tag": "p4",
            "name": "Waveshare ESP32-P4-WIFI6-DEV-KIT",
            "soc": "espressif/esp32p4",
            "arch": "riscv32",
            "default_os": "esp-idf",
            "media": {"sd": sd_spec},
            "quirks": [],
        }
        (p4_dir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")
        return boards_dir, spy_log

    @pytest.mark.parametrize(
        "alias",
        [
            "espressif-esp32p4",
            "espressif/esp32p4",
            "waveshare-esp32-p4-wifi6",
            "waveshare/esp32-p4-wifi6",
            "waveshare-esp32-p4",
            "waveshare/esp32-p4",
            "waveshare-p4",
            "waveshare/p4",
            "esp32-p4-wifi6",
            "esp32-p4-wifi6-dev-kit",
            "esp32-p4",
            "esp32p4",
            "p4",
        ],
    )
    def test_resolve_manifest_all_13_esp32p4_aliases(self, tmp_path: Path, alias: str) -> None:
        boards_dir, _ = self._make_p4_boards_dir(tmp_path)
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
_rvdk_flash_resolve_manifest "{alias}"
"""
        proc = _run_bash(script, env={"RVDK_BOARDS_DIR": str(boards_dir)})
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == str(boards_dir / "waveshare" / "esp32-p4-wifi6" / "media.json")

    def test_sd_bootstrap_on_sd_forwards_extra_args_to_flash_sd(self, tmp_path: Path) -> None:
        boards_dir, spy_log = self._make_p4_boards_dir(tmp_path)
        stage_dir = tmp_path / "stage"
        img_file = tmp_path / "app.img"
        img_file.write_bytes(b"img")

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main p4 sd /dev/disk4 \\
    --tune iot \\
    --hostname sensor-01 \\
    --stage-dir "{stage_dir}" \\
    --stage-only \\
    --image "{img_file}" \\
    -n -y
"""
        proc = _run_bash(script, env={"RVDK_BOARDS_DIR": str(boards_dir)})
        assert proc.returncode == 0, proc.stderr
        recorded = spy_log.read_text(encoding="utf-8").strip()
        assert recorded == (
            f"--device /dev/disk4 --image {img_file} --root-label RVDK_P4_SD "
            f"--hostname sensor-01 --tune iot --stage-dir {stage_dir} --stage-only --dry-run --yes"
        )

        # Also test `--stage-only <dir>` syntax without positional disk
        spy_log.unlink()
        script2 = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main p4 sd --stage-only "{stage_dir}" --tune iot
"""
        proc2 = _run_bash(script2, env={"RVDK_BOARDS_DIR": str(boards_dir)})
        assert proc2.returncode == 0, proc2.stderr
        assert (
            spy_log.read_text(encoding="utf-8").strip()
            == f"--root-label RVDK_P4_SD --tune iot --stage-dir {stage_dir} --stage-only"
        )

    def test_sd_bootstrap_flags_fail_fast_on_raw_and_uboot_ext4_flashers(self, tmp_path: Path) -> None:
        """--hostname, --tune, --stage-dir, and --stage-only must fail fast on non-sd_bootstrap manifests."""
        stage_dir = tmp_path / "stage"
        cases = [
            ("vf2", "sd", ["--hostname", "node-01"]),
            ("vf2", "sd", ["--hostname=node-01"]),
            ("vf2", "sd", ["--tune", "iot"]),
            ("p550", "usb", ["--hostname", "node-01"]),
            ("p550", "usb", ["--stage-dir", str(stage_dir)]),
            ("p550", "usb", ["--stage-only"]),
        ]
        for board, medium, extra_flags in cases:
            flags_str = " ".join(f'"{f}"' for f in extra_flags)
            script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main {board} {medium} 4 {flags_str} --dry-run
"""
            proc = _run_bash(script)
            assert proc.returncode != 0, f"expected failure for {board} {medium} {extra_flags}"
            assert "only supported for 'sd_bootstrap' media manifests" in proc.stderr, proc.stderr

    def test_sd_bootstrap_hostname_equals_syntax_forwarded(self, tmp_path: Path) -> None:
        boards_dir, spy_log = self._make_p4_boards_dir(tmp_path)
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main p4 sd /dev/disk4 --hostname=sensor-02 --dry-run
"""
        proc = _run_bash(script, env={"RVDK_BOARDS_DIR": str(boards_dir)})
        assert proc.returncode == 0, proc.stderr
        assert (
            spy_log.read_text(encoding="utf-8").strip()
            == "--device /dev/disk4 --root-label RVDK_P4_SD --hostname sensor-02 --dry-run"
        )

    def test_min_image_mib_enforces_custom_threshold_and_default_100mib(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk MicroSD
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Disk Size:                 16.0 GB (16000000000 Bytes)""",
        )

        boards_dir_4mib, _ = self._make_p4_boards_dir(tmp_path / "m4", min_image_mib=4)
        boards_dir_def, _ = self._make_p4_boards_dir(tmp_path / "mdef", min_image_mib=None)

        img_1m = tmp_path / "small.img"
        with img_1m.open("wb") as fh:
            fh.seek(1024 * 1024 - 1)
            fh.write(b"\x00")

        img_5m = tmp_path / "valid5m.img"
        with img_5m.open("wb") as fh:
            fh.seek(5 * 1024 * 1024 - 1)
            fh.write(b"\x00")

        base_env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_FLASH_FORCE_RAW": "1",
        }

        dd_log = tmp_path / "dd.log"
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{dd_log}"
exit 0
""",
        )
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "brew", "#!/usr/bin/env bash\nexit 1\n")
        _write_exe(
            bin_dir / "sudo",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "-v" ]]; then
    exit 0
fi
exec "$@"
""",
        )

        # 1 MiB image fails `< 4 MiB` check
        fail_1m = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main p4 sd /dev/disk4 --image "{img_1m}" -y',
            env={**base_env, "RVDK_BOARDS_DIR": str(boards_dir_4mib)},
        )
        assert fail_1m.returncode != 0
        assert "(< 4 MiB)" in fail_1m.stderr
        assert not dd_log.exists()

        # 5 MiB image passes `< 4 MiB` check and executes dd
        pass_5m = subprocess.run(
            [
                BASH_BIN,
                "-c",
                f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main p4 sd /dev/disk4 --image "{img_5m}" -y',
            ],
            capture_output=True,
            text=True,
            env={**os.environ, **base_env, "RVDK_BOARDS_DIR": str(boards_dir_4mib)},
            timeout=15,
            check=False,
        )
        assert pass_5m.returncode == 0, pass_5m.stderr
        assert "Refusing to write!" not in pass_5m.stderr
        assert f"if={img_5m} of=/dev/rdisk4" in dd_log.read_text(encoding="utf-8")

        # Without explicit min_image_mib, default 100 MiB interlock still rejects 5 MiB image
        fail_def = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main p4 sd /dev/disk4 --image "{img_5m}" -y',
            env={**base_env, "RVDK_BOARDS_DIR": str(boards_dir_def)},
        )
        assert fail_def.returncode != 0
        assert "(< 100 MiB)" in fail_def.stderr


def _load_rvdk_ci() -> ModuleType:
    ci_path = REPO_ROOT / "src" / "tools" / "rvdk_ci.py"
    spec = importlib.util.spec_from_file_location("rvdk_ci", ci_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_linux_uname_shim(bin_dir: Path) -> None:
    real_uname = shutil.which("uname") or "/usr/bin/uname"
    _write_exe(
        bin_dir / "uname",
        f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-s" ]]; then
    printf 'Linux\\n'
    exit 0
fi
exec "{real_uname}" "$@"
""",
    )


class TestFlashPrefixGlobAndLinuxOsGuards:
    def test_mmcblk1_never_unmounts_or_skips_uuid_collision_for_mmcblk10p1(
        self, tmp_path: Path
    ) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        mmc1 = dev_dir / "mmcblk1"
        mmc1p1 = dev_dir / "mmcblk1p1"
        mmc10 = dev_dir / "mmcblk10"
        mmc10p1 = dev_dir / "mmcblk10p1"
        for node in (mmc1, mmc1p1, mmc10, mmc10p1):
            node.write_text("", encoding="utf-8")

        rvdk_ci = _load_rvdk_ci()
        flash_rendered = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "lib" / "flash.sh").read_text(encoding="utf-8"),
            REPO_ROOT,
        )
        needle = '[[ -n "$lp_path" && -b "$lp_path" ]]'
        assert needle in flash_rendered
        patched_flash = tmp_path / "flash_standalone.sh"
        patched_flash.write_text(
            flash_rendered.replace(needle, '[[ -n "$lp_path" && -e "$lp_path" ]]', 1).replace(
                "/proc/sys/kernel/random/uuid", str(tmp_path / "no_proc_uuid")
            ),
            encoding="utf-8",
        )

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        umount_log = tmp_path / "umount.log"
        tune2fs_log = tmp_path / "tune2fs.log"
        blkid_mode_file = tmp_path / "blkid_mode"
        blkid_mode_file.write_text("collide", encoding="utf-8")
        cur_label_file = tmp_path / "cur_label"
        cur_label_file.write_text("armbi_root", encoding="utf-8")

        _write_exe(bin_dir / "sudo", '#!/usr/bin/env bash\nexec "$@"\n')
        _write_exe(bin_dir / "partprobe", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "blockdev", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "udevadm", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "mount", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "e2fsck", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "debugfs", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "uuidgen",
            "#!/usr/bin/env bash\nprintf '22222222-3333-4444-5555-666666666666\\n'\n",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{umount_log}"
exit 0
""",
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"PATH,TYPE"* ]]; then
    printf '%s disk\\n%s part\\n' "{mmc1}" "{mmc1p1}"
    exit 0
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{tune2fs_log}"
if [[ "${{1:-}}" == "-l" ]]; then
    lbl="$(cat "{cur_label_file}")"
    cat <<EOF
Filesystem volume name:   ${{lbl}}
Filesystem magic number:  0xEF53
Filesystem features:      has_journal ext_attr resize_inode metadata_csum
Default mount options:    user_xattr acl
Block count:              131072
Block size:               4096
EOF
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then
    printf '%s' "$2" > "{cur_label_file}"
    exit 0
fi
cat "{cur_label_file}"
printf '\\n'
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-s UUID -o value"*)
        printf '11111111-2222-3333-4444-555555555555\\n'
        ;;
    *"-s LABEL -o value"*)
        cat "{cur_label_file}"
        printf '\\n'
        ;;
    *"-t UUID=11111111-2222-3333-4444-555555555555 -o device"*)
        if [[ "$(cat "{blkid_mode_file}")" == "collide" ]]; then
            printf '%s\\n%s\\n' "{mmc1p1}" "{mmc10p1}"
        else
            printf '%s\\n%s\\n' "{mmc1}" "{mmc1p1}"
        fi
        ;;
esac
exit 0
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        proc_collide = _run_bash(
            f"""
set -Eeuo pipefail
source "{patched_flash}"
_rvdk_flash_unmount_dev_children "{mmc1}" "true"
_rvdk_flash_postprocess_raw "Linux" "{mmc1}" "1" "rvdk_sd_root" "false" "false" "riscv64"
""",
            env=env,
        )
        assert proc_collide.returncode == 0, proc_collide.stderr
        umounted = umount_log.read_text(encoding="utf-8").splitlines()
        assert str(mmc1p1) in umounted
        assert str(mmc1) in umounted
        assert all("mmcblk10" not in entry for entry in umounted), umounted
        assert (
            f"Assigned unique ext4 UUID on {mmc1p1}: 22222222-3333-4444-5555-666666666666"
            in proc_collide.stdout
        )
        assert (
            f"-U 22222222-3333-4444-5555-666666666666 {mmc1p1}"
            in tune2fs_log.read_text(encoding="utf-8")
        )

        # Sibling partition/base device on the same disk does NOT trigger false collision
        tune2fs_log.unlink()
        cur_label_file.write_text("rvdk_sd_root", encoding="utf-8")
        blkid_mode_file.write_text("self_only", encoding="utf-8")
        proc_self = _run_bash(
            f"""
set -Eeuo pipefail
source "{patched_flash}"
_rvdk_flash_postprocess_raw "Linux" "{mmc1}" "1" "rvdk_sd_root" "false" "false" "riscv64"
""",
            env=env,
        )
        assert proc_self.returncode == 0, proc_self.stderr
        assert "Assigned unique ext4 UUID" not in proc_self.stdout
        assert "-U " not in tune2fs_log.read_text(encoding="utf-8")

    def test_flash_emmc_and_flash_sd_never_unmount_mmcblk10p1_for_mmcblk1(
        self, tmp_path: Path
    ) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        mmc1 = dev_dir / "mmcblk1"
        mmc1p1 = dev_dir / "mmcblk1p1"
        mmc10p1 = dev_dir / "mmcblk10p1"
        sd_root = dev_dir / "mmcblk0p1"
        for node in (mmc1, mmc1p1, mmc10p1, sd_root):
            node.write_text("", encoding="utf-8")

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        umount_log = tmp_path / "umount.log"
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{umount_log}"
exit 0
""",
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-rn -o PATH,TYPE"*)
        printf '%s disk\\n%s part\\n' "{mmc1}" "{mmc1p1}"
        ;;
    *"-no PKNAME"*)
        printf 'mmcblk0\\n'
        ;;
    *"-dn -o TYPE"*)
        printf 'disk\\n'
        ;;
    *"-dn -o RM"*)
        printf '1\\n'
        ;;
    *"-dn -o HOTPLUG"*)
        printf '1\\n'
        ;;
    *"-dn -o TRAN"*)
        printf 'mmc\\n'
        ;;
    *"-b -dn -o SIZE"*)
        printf '8589934592\\n'
        ;;
    *"-dn -o SIZE"*)
        printf '8G\\n'
        ;;
    *"-dn -o VENDOR,MODEL,SIZE"*)
        printf 'Fake MMC 8G\\n'
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "findmnt",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-n -o SOURCE /"* && "$*" != *"/boot"* && "$*" != *"/usr"* && "$*" != *"/var"* && "$*" != *"/home"* && "$*" != *"/etc"* && "$*" != *"/opt"* && "$*" != *"/root"* && "$*" != *"/srv"* ]]; then
    printf '%s\\n' "{sd_root}"
fi
exit 0
""",
        )
        for cmd_name in ("partprobe", "blockdev", "udevadm", "wipefs", "parted", "mkfs.vfat", "mkfs.ext4", "mount", "cp", "sync", "eject", "rsync", "dd", "blkid", "e2label"):
            _write_exe(bin_dir / cmd_name, "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "df", "#!/usr/bin/env bash\nprintf 'Filesystem 1M-blocks Used\\n/dev/root 8000 1000\\n'\n")
        _write_exe(bin_dir / "sudo", '#!/usr/bin/env bash\nexec "$@"\n')
        _write_exe(bin_dir / "id", '#!/usr/bin/env bash\nif [[ "${1:-}" == "-u" ]]; then printf "0\\n"; else printf "root\\n"; fi\n')

        rvdk_ci = _load_rvdk_ci()
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "RVDK_NO_PROGBAR": "1"}

        # 1. boards/waveshare/esp32-p4-wifi6/flash-sd.sh unmount isolation
        p4_src = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "flash-sd.sh").read_text(
                encoding="utf-8"
            ),
            REPO_ROOT,
        )
        p4_patched = tmp_path / "p4_flash_sd.sh"
        p4_text = (
            p4_src.replace('[[ -b "$arg" ]]', '[[ -e "$arg" ]]')
            .replace('[[ -b "$PART_DEV" ]]', '[[ -e "$PART_DEV" ]]')
            .replace('_stage_p4_tree "$STAGE_SOURCE"', 'mkdir -p "${STAGE_SOURCE}/config"')
        )
        p4_patched.write_text(p4_text, encoding="utf-8")
        proc_p4 = _run_bash(f'bash "{p4_patched}" "{mmc1}" -y', env=env)
        assert proc_p4.returncode == 0, proc_p4.stderr
        p4_umounts = umount_log.read_text(encoding="utf-8").splitlines()
        assert str(mmc1p1) in p4_umounts
        assert str(mmc1) in p4_umounts
        assert all("mmcblk10" not in entry for entry in p4_umounts), p4_umounts

        # 2. boards/orangepi/rv2/flash-emmc.sh unmount isolation (stops cleanly at blkid empty UUID after unmount)
        umount_log.unlink()
        uboot_dir = tmp_path / "uboot"
        uboot_dir.mkdir()
        for fn in ("bootinfo_emmc.bin", "bootinfo_sd.bin", "FSBL.bin", "u-boot-opensbi.itb"):
            (uboot_dir / fn).write_bytes(b"uboot")

        emmc_src = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh").read_text(
                encoding="utf-8"
            ),
            REPO_ROOT,
        )
        emmc_patched = tmp_path / "rv2_flash_emmc.sh"
        emmc_text = (
            emmc_src.replace(
                'rvdk_require_root "${BASH_SOURCE[0]:-}" ${orig_args[@]+"${orig_args[@]}"}',
                "true",
                1,
            )
            .replace('! -b "$live_root"', '! -e "$live_root"')
            .replace('! -b "$target_dev"', '! -e "$target_dev"')
            .replace('! -b "$emmc_part"', '! -e "$emmc_part"')
            .replace("/usr/lib/u-boot/platform_install.sh", str(tmp_path / "no_platform_install.sh"))
            .replace("/usr/lib/linux-u-boot-*", str(uboot_dir))
            .replace("/etc/fstab", str(tmp_path / "no_fstab"))
        )
        emmc_patched.write_text(emmc_text, encoding="utf-8")
        proc_emmc = _run_bash(f'bash "{emmc_patched}" --force -y "{mmc1}"', env=env)
        # Fails later at empty blkid UUID, AFTER executing the unmount + parted steps
        assert proc_emmc.returncode != 0
        emmc_umounts = umount_log.read_text(encoding="utf-8").splitlines()
        assert str(mmc1p1) in emmc_umounts
        assert str(mmc1) in emmc_umounts
        assert all("mmcblk10" not in entry for entry in emmc_umounts), emmc_umounts

    def test_linux_flashers_reject_x0a_multimount_boot_bypass(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        _write_exe(bin_dir / "findmnt", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "lsblk",
            r"""#!/usr/bin/env bash
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    printf '%s\n' '/mnt/tmp\x0a/boot'
    exit 0
fi
if [[ "$*" == *"-dn -o TYPE"* ]]; then
    printf 'disk\n'
    exit 0
fi
exit 0
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        tiny_img = tmp_path / "dummy.img"
        tiny_img.write_bytes(b"dummy")

        # 1. lib/flash.sh rejects \x0a-separated /mnt/tmp\x0a/boot
        proc_flash = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main vf2 sd /dev/sdb --image "{tiny_img}" -y
""",
            env=env,
        )
        assert proc_flash.returncode != 0
        assert "Safety Interlock:" in proc_flash.stderr
        assert "backs a critical OS filesystem or active SWAP" in proc_flash.stderr

        # 2. boards/waveshare/esp32-p4-wifi6/flash-sd.sh rejects \x0a-separated /mnt/tmp\x0a/boot
        flash_sd = REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "flash-sd.sh"
        proc_sd = _run_bash(f'bash "{flash_sd}" /dev/sdb --dry-run', env=env)
        assert proc_sd.returncode != 0
        assert "Safety Interlock:" in proc_sd.stderr
        assert "backs critical system mount" in proc_sd.stderr

        # Verify flash-sd.sh does NOT trigger "${arg}"* false positive when '/' is /dev/mmcblk10p1 and arg is /dev/mmcblk1
        bin_dir_pfx = tmp_path / "bin_pfx"
        _make_linux_uname_shim(bin_dir_pfx)
        _write_exe(
            bin_dir_pfx / "findmnt",
            """#!/usr/bin/env bash
if [[ "$*" == *"-rn -o TARGET,SOURCE"* ]]; then
    printf '/ /dev/mmcblk10p1\\n'
elif [[ "$*" == *"-n -o SOURCE /"* && "$*" != *"/boot"* && "$*" != *"/usr"* && "$*" != *"/var"* && "$*" != *"/home"* && "$*" != *"/etc"* && "$*" != *"/opt"* && "$*" != *"/root"* && "$*" != *"/srv"* ]]; then
    printf '/dev/mmcblk10p1\\n'
fi
exit 0
""",
        )
        _write_exe(
            bin_dir_pfx / "lsblk",
            """#!/usr/bin/env bash
if [[ "$*" == *"PKNAME"* ]]; then
    printf 'mmcblk10\\n'
fi
exit 0
""",
        )
        pfx_env = {"PATH": f"{bin_dir_pfx}:{os.environ['PATH']}"}
        proc_sd_mmc1 = _run_bash(f'bash "{flash_sd}" /dev/mmcblk1 --dry-run', env=pfx_env)
        assert proc_sd_mmc1.returncode != 0
        assert "backs critical system mount" not in proc_sd_mmc1.stderr
        assert "Block device not found: /dev/mmcblk1" in proc_sd_mmc1.stderr

        proc_sd_mmc10 = _run_bash(f'bash "{flash_sd}" /dev/mmcblk10 --dry-run', env=pfx_env)
        assert proc_sd_mmc10.returncode != 0
        assert "Safety Interlock:" in proc_sd_mmc10.stderr
        assert "backs critical system mount" in proc_sd_mmc10.stderr

        # 3. boards/orangepi/rv2/flash-emmc.sh rejects \x0a-separated /mnt/tmp\x0a/boot
        fake_sd_p1 = tmp_path / "mmcblk0p1"
        fake_sd_p1.write_text("", encoding="utf-8")
        bin_dir_emmc = tmp_path / "bin_emmc"
        _make_linux_uname_shim(bin_dir_emmc)
        _write_exe(
            bin_dir_emmc / "findmnt",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-n -o SOURCE /"* && "$*" != *"/boot"* && "$*" != *"/usr"* && "$*" != *"/var"* && "$*" != *"/home"* && "$*" != *"/etc"* && "$*" != *"/opt"* && "$*" != *"/root"* && "$*" != *"/srv"* ]]; then
    printf '%s\\n' "{fake_sd_p1}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir_emmc / "lsblk",
            r"""#!/usr/bin/env bash
if [[ "$*" == *"PKNAME"* ]]; then
    printf 'mmcblk0\n'
    exit 0
fi
if [[ "$*" == *"MOUNTPOINTS"* ]]; then
    printf '%s\n' '/mnt/tmp\x0a/boot'
    exit 0
fi
exit 0
""",
        )
        rvdk_ci = _load_rvdk_ci()
        emmc_rendered = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh").read_text(
                encoding="utf-8"
            ),
            REPO_ROOT,
        )
        emmc_check = tmp_path / "emmc_x0a.sh"
        emmc_check.write_text(
            emmc_rendered.replace('! -b "$live_root"', '! -e "$live_root"'),
            encoding="utf-8",
        )
        proc_emmc = _run_bash(
            f'bash "{emmc_check}" --force --dry-run /dev/mmcblk2',
            env={"PATH": f"{bin_dir_emmc}:{os.environ['PATH']}"},
        )
        assert proc_emmc.returncode != 0
        assert "Safety Interlock:" in proc_emmc.stderr
        assert "backs a critical OS filesystem or active SWAP" in proc_emmc.stderr

    def test_flash_emmc_literal_etc_hosts_replacement_regex_metachars(
        self, tmp_path: Path
    ) -> None:
        emmc_script = REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh"

        # 1. host.1 in hostname must replace ONLY literal host.1, never hostX1, host.1.local, host.10, or comments
        hosts1 = tmp_path / "hosts1"
        hosts1.write_text(
            "127.0.0.1\tlocalhost hostX1\n"
            "10.0.0.2\thost.1 host.1.local host.10\n"
            "# host.1 comment\n",
            encoding="utf-8",
        )
        proc1 = _run_bash(
            f"""
set -Eeuo pipefail
source "{emmc_script}"
_rvdk_emmc_update_etc_hosts "{hosts1}" "host.1" "rv2-node-01"
""",
        )
        assert proc1.returncode == 0, proc1.stderr
        assert hosts1.read_text(encoding="utf-8") == (
            "127.0.0.1\tlocalhost hostX1\n"
            "10.0.0.2\trv2-node-01 host.1.local host.10\n"
            "# host.1 comment\n"
        )

        # 2. When only hostX1 exists (no literal host.1), hostX1 is untouched and 127.0.1.1 entry is appended
        hosts2 = tmp_path / "hosts2"
        hosts2.write_text("127.0.0.1\tlocalhost hostX1\n", encoding="utf-8")
        proc2 = _run_bash(
            f"""
set -Eeuo pipefail
source "{emmc_script}"
_rvdk_emmc_update_etc_hosts "{hosts2}" "host.1" "rv2-node-01"
""",
        )
        assert proc2.returncode == 0, proc2.stderr
        assert hosts2.read_text(encoding="utf-8") == (
            "127.0.0.1\tlocalhost hostX1\n"
            "127.0.1.1\trv2-node-01\n"
        )

        # 3. Existing 127.0.1.1 line is updated cleanly without regex/backref corruption
        hosts3 = tmp_path / "hosts3"
        hosts3.write_text("127.0.0.1\tlocalhost\n127.0.1.1\thost.1\n", encoding="utf-8")
        proc3 = _run_bash(
            f"""
set -Eeuo pipefail
source "{emmc_script}"
_rvdk_emmc_update_etc_hosts "{hosts3}" "host.1" "rv2-node-02"
""",
        )
        assert proc3.returncode == 0, proc3.stderr
        assert hosts3.read_text(encoding="utf-8") == (
            "127.0.0.1\tlocalhost\n"
            "127.0.1.1\trv2-node-02\n"
        )

    @pytest.mark.parametrize(
        "rel_path",
        [
            "src/lib/flash.sh",
            "src/boards/orangepi/rv2/flash-emmc.sh",
            "src/boards/waveshare/esp32-p4-wifi6/flash-sd.sh",
        ],
    )
    def test_flashers_inline_storage_guard_and_have_no_prefix_globs(
        self, rel_path: str
    ) -> None:
        raw = (REPO_ROOT / rel_path).read_text(encoding="utf-8")
        for bad_glob in ('"${block_dev}"*', '"${target_dev}"*', '"${RESOLVED_BLOCK_DEV}"*', '"${arg}"*'):
            assert bad_glob not in raw, f"{rel_path} still contains prefix glob {bad_glob}"

        rvdk_ci = _load_rvdk_ci()
        rendered = rvdk_ci.render_standalone_script(raw, REPO_ROOT)
        assert "# --- BEGIN INLINED lib/storage_guard.sh ---" in rendered
        assert 'source "${_FLASH_LIB_DIR}/storage_guard.sh"' not in rendered
        assert 'source "${_REPO_ROOT}/lib/storage_guard.sh"' not in rendered
        syn = subprocess.run([BASH_BIN, "-n"], input=rendered, capture_output=True, text=True, check=False)
        assert syn.returncode == 0, syn.stderr


class TestFlashSha256AndResume:
    def test_local_image_preserved_on_sha256_mismatch_and_malformed_digest(
        self, tmp_path: Path
    ) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk MicroSD
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
        )

        local_img = tmp_path / "user-provided.img"
        payload = b"LOCAL_USER_IMAGE_DO_NOT_DELETE\n"
        local_img.write_bytes(payload)
        wrong_sha = "0" * 64
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        # 1. --image with wrong --sha256 aborts and preserves local file
        proc_mismatch = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main vf2 sd /dev/disk4 --image "{local_img}" --sha256 "{wrong_sha}" -y
""",
            env=env,
        )
        assert proc_mismatch.returncode != 0
        assert "SHA-256 MISMATCH" in proc_mismatch.stderr
        assert "Leaving source file untouched" in proc_mismatch.stderr
        assert local_img.is_file()
        assert local_img.read_bytes() == payload

        # 2. --image with malformed --sha256 aborts and preserves local file
        proc_malformed = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main vf2 sd /dev/disk4 --image "{local_img}" --sha256 "not-valid-hex" -y
""",
            env=env,
        )
        assert proc_malformed.returncode != 0
        assert "Invalid SHA-256 digest format" in proc_malformed.stderr
        assert local_img.is_file()
        assert local_img.read_bytes() == payload

        # 3. Direct _rvdk_flash_verify_sha256 default allow_purge=false preserves image and sidecar
        local_sha = tmp_path / "user-provided.img.sha256"
        local_sha.write_text(f"{wrong_sha}  user-provided.img\n", encoding="utf-8")
        proc_default_keep = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
_rvdk_flash_verify_sha256 "{local_img}" "{local_sha}" "" "{wrong_sha}" "false" "root" "false"
""",
            env=env,
        )
        assert proc_default_keep.returncode != 0
        assert local_img.is_file()
        assert local_sha.is_file()

        # 4. Managed $cache_dir verification (allow_purge=true) purges untrusted cached artifacts
        cached_img = tmp_path / "cached.img"
        cached_sha = tmp_path / "cached.img.sha256"
        cached_img.write_bytes(payload)
        cached_sha.write_text(f"{wrong_sha}  cached.img\n", encoding="utf-8")
        proc_purge = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
_rvdk_flash_verify_sha256 "{cached_img}" "{cached_sha}" "" "{wrong_sha}" "false" "root" "false" "true"
""",
            env=env,
        )
        assert proc_purge.returncode != 0
        assert "Purged untrusted image" in proc_purge.stderr
        assert not cached_img.exists()
        assert not cached_sha.exists()

    @pytest.mark.parametrize("use_fallback", [False, True])
    def test_curl_resume_failure_purges_stale_part_and_retries_from_byte_zero(
        self, tmp_path: Path, use_fallback: bool
    ) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk MicroSD
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Disk Size:                 32.0 GB (32000000000 Bytes)""",
        )
        _write_exe(bin_dir / "dd", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sudo", '#!/usr/bin/env bash\nif [[ "${1:-}" == "-v" ]]; then exit 0; fi\nexec "$@"\n')
        _write_exe(bin_dir / "brew", "#!/usr/bin/env bash\nexit 1\n")

        good_payload = b"FRESH_VALID_IMAGE_HEADER\n" + (b"\x00" * (1024 * 1024))
        good_sha = hashlib.sha256(good_payload).hexdigest()
        payload_src = tmp_path / "upstream_payload.img"
        payload_src.write_bytes(good_payload)

        boards_dir = tmp_path / "boards"
        demo_dir = boards_dir / "demo" / "testboard"
        demo_dir.mkdir(parents=True)
        _write_exe(demo_dir / "flash-sd.sh", "#!/usr/bin/env bash\nexit 0\n")

        primary_url = "https://primary.example/demo.img"
        fallback_url = "https://fallback.example/fallback.img"
        manifest = {
            "schema_version": 1,
            "board": "demo/testboard",
            "tag": "testboard",
            "name": "Demo Test Board",
            "soc": "demo/soc",
            "default_os": "debian-13",
            "media": {
                "sd": {
                    "mode": "raw",
                    "script": "flash-sd.sh",
                    "image": "demo.img",
                    "url": primary_url,
                    "sha256": good_sha,
                    "fallback_url": fallback_url,
                    "fallback_sha256": good_sha,
                    "min_image_mib": 1,
                    "min_size_gib": 8,
                }
            },
            "quirks": [],
        }
        (demo_dir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")

        cache_dir = tmp_path / "cache"
        cache_dir.mkdir()
        stale_part = cache_dir / ("fallback.img.part" if use_fallback else "demo.img.part")
        stale_part.write_bytes(b"STALE_CORRUPT_PARTIAL_BYTES_CAUSING_416")

        curl_log = tmp_path / "curl.log"
        fail_primary_line = (
            f'if [[ "$url" == "{primary_url}" ]]; then exit 22; fi'
            if use_fallback
            else ""
        )
        _write_exe(
            bin_dir / "curl",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{curl_log}"
out=""
has_resume="false"
url=""
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-o" ]]; then
        out="$arg"
        prev=""
        continue
    fi
    if [[ "$prev" == "-C" && "$arg" == "-" ]]; then
        has_resume="true"
        prev=""
        continue
    fi
    prev="$arg"
    url="$arg"
done
{fail_primary_line}
if [[ "$has_resume" == "true" ]]; then
    # Simulate HTTP 416 Range Not Satisfiable on stale .part
    exit 33
fi
if [[ -e "$out" ]]; then
    printf 'stale .part was not removed before clean retry: %s\\n' "$out" >&2
    exit 99
fi
cp "{payload_src}" "$out"
exit 0
""",
        )

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_BOARDS_DIR": str(boards_dir),
            "RVDK_CACHE_DIR": str(cache_dir),
        }
        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
rvdk_flash_main testboard sd /dev/disk4 -y
""",
            env=env,
        )
        assert proc.returncode == 0, f"stdout={proc.stdout}\nstderr={proc.stderr}"
        assert "Resumed download failed" in proc.stdout
        assert not stale_part.exists()

        cached_target = cache_dir / ("fallback.img" if use_fallback else "demo.img")
        assert cached_target.is_file()
        assert cached_target.read_bytes() == good_payload

        curl_calls = curl_log.read_text(encoding="utf-8").splitlines()
        if use_fallback:
            assert len(curl_calls) == 3
            assert primary_url in curl_calls[0] and "-C -" not in curl_calls[0]
            assert fallback_url in curl_calls[1] and "-C -" in curl_calls[1]
            assert fallback_url in curl_calls[2] and "-C -" not in curl_calls[2]
        else:
            assert len(curl_calls) == 2
            assert primary_url in curl_calls[0] and "-C -" in curl_calls[0]
            assert primary_url in curl_calls[1] and "-C -" not in curl_calls[1]


class TestBspConvergeMmcPeerSafety:
    def _prepare_bsp_harness(
        self, tmp_path: Path
    ) -> tuple[Path, Path, Path, Path, Path, Path]:
        sys_block = tmp_path / "sys_block"
        dev_dir = tmp_path / "dev"
        mnt_tmp = tmp_path / "mnt_tmp"
        bin_dir = tmp_path / "bin"
        for d in (sys_block, dev_dir, mnt_tmp, bin_dir):
            d.mkdir(parents=True)

        bsp_src = (REPO_ROOT / "src" / "lib" / "bsp.sh").read_text(encoding="utf-8")
        patched_bsp = tmp_path / "bsp_test.sh"
        patched_text = (
            bsp_src.replace('source "${_RVDK_BSP_LIB_DIR}/common.sh"', f'source "{REPO_ROOT}/src/lib/common.sh"')
            .replace("for sys_mmc in /sys/block/mmcblk*; do", f'for sys_mmc in "{sys_block}"/mmcblk*; do')
            .replace('"/dev/${mmc_name}p"*', f'"{dev_dir}/${{mmc_name}}p"*')
            .replace('"/dev/${mmc_name}"', f'"{dev_dir}/${{mmc_name}}"')
            .replace('[[ -n "$live_root" && -b "$live_root" ]]', '[[ -n "$live_root" && -e "$live_root" ]]')
            .replace('[[ -n "$root_part" && -b "$root_part" ]]', '[[ -n "$root_part" && -e "$root_part" ]]')
            .replace("/tmp/rvdk_mmc_uuid.XXXXXX", f"{mnt_tmp}/rvdk_mmc_uuid.XXXXXX")
            .replace("/etc/fstab", str(tmp_path / "no_host_fstab"))
            .replace("/proc/sys/kernel/random/uuid", str(tmp_path / "no_proc_uuid"))
        )
        patched_bsp.write_text(patched_text, encoding="utf-8")
        return patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, tmp_path

    def _add_mmc_node(self, sys_block: Path, dev_dir: Path, name: str, dev_type: str, parts: list[str]) -> None:
        node_dir = sys_block / name / "device"
        node_dir.mkdir(parents=True)
        (node_dir / "type").write_text(f"{dev_type}\n", encoding="utf-8")
        (dev_dir / name).write_text("", encoding="utf-8")
        for p in parts:
            (dev_dir / p).write_text("", encoding="utf-8")

    def test_peer_uuid_mount_failure_aborts_with_zero_tune2fs_or_e2label_and_no_leaked_tmpdir(
        self, tmp_path: Path
    ) -> None:
        patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, _ = self._prepare_bsp_harness(tmp_path)
        self._add_mmc_node(sys_block, dev_dir, "mmcblk0", "SD", ["mmcblk0p1"])
        self._add_mmc_node(sys_block, dev_dir, "mmcblk2", "MMC", ["mmcblk2p1"])

        sd_p1 = dev_dir / "mmcblk0p1"
        emmc_p1 = dev_dir / "mmcblk2p1"
        shared_uuid = "11111111-2222-3333-4444-555555555555"

        tune2fs_log = tmp_path / "tune2fs.log"
        e2label_write_log = tmp_path / "e2label_write.log"
        _write_exe(
            bin_dir / "findmnt",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-n -o SOURCE /"* ]]; then
    printf '%s\\n' "{sd_p1}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"{dev_dir}/mmcblk2"* ]]; then
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000" LABEL=""\\n' "{dev_dir}/mmcblk2"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000" LABEL="armbi_root"\\n' "{emmc_p1}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s TYPE -o value"*) printf 'ext4\\n' ;;
    *"-s UUID -o value"*) printf '%s\\n' "{shared_uuid}" ;;
    *"-s LABEL -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'; else printf 'armbi_root\\n'; fi
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then
    printf '%s\\n' "$*" >> "{e2label_write_log}"
    exit 0
fi
if [[ "${{1:-}}" == "{sd_p1}" ]]; then
    printf 'rvdk_sd_root\\n'
else
    printf 'armbi_root\\n'
fi
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{tune2fs_log}"
if [[ "${{1:-}}" == "-l" ]]; then
    printf 'Default mount options:    user_xattr acl\\n'
    exit 0
fi
exit 0
""",
        )
        _write_exe(bin_dir / "e2fsck", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "uuidgen", "#!/usr/bin/env bash\nprintf '22222222-3333-4444-5555-666666666666\\n'\n")
        _write_exe(bin_dir / "mount", "#!/usr/bin/env bash\nexit 32\n")
        _write_exe(bin_dir / "umount", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "mountpoint", "#!/usr/bin/env bash\nexit 1\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_bsp}"
rvdk_bsp_converge_mmc_root_labels
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, proc.stderr
        assert "[WARN]" in proc.stdout
        assert "Failed to mount peer" in proc.stdout
        assert "De-collided" not in proc.stdout
        assert "Labeled" not in proc.stdout
        tune2fs_calls = tune2fs_log.read_text(encoding="utf-8").splitlines() if tune2fs_log.exists() else []
        assert all("-U" not in line and str(emmc_p1) not in line for line in tune2fs_calls), tune2fs_calls
        assert not e2label_write_log.exists()
        assert list(mnt_tmp.iterdir()) == []

    def test_dual_partition_peer_rewrites_uuid_and_label_and_aborts_on_boot_mount_failure(
        self, tmp_path: Path
    ) -> None:
        patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, _ = self._prepare_bsp_harness(tmp_path)
        self._add_mmc_node(sys_block, dev_dir, "mmcblk0", "SD", ["mmcblk0p1"])
        self._add_mmc_node(sys_block, dev_dir, "mmcblk2", "MMC", ["mmcblk2p1", "mmcblk2p2"])

        sd_p1 = dev_dir / "mmcblk0p1"
        emmc_boot = dev_dir / "mmcblk2p1"
        emmc_root = dev_dir / "mmcblk2p2"
        old_uuid = "11111111-2222-3333-4444-555555555555"
        new_uuid = "22222222-3333-4444-5555-666666666666"

        peer_root_backing = tmp_path / "peer_root_backing"
        (peer_root_backing / "etc").mkdir(parents=True)
        (peer_root_backing / "boot").mkdir(parents=True)
        (peer_root_backing / "etc" / "fstab").write_text(
            f"UUID={old_uuid}\t/\text4\tdefaults\t0\t1\n"
            "LABEL=armbi_root\t/mnt/clone\text4\tro\t0\t2\n"
            "LABEL=armbi_root2\t/mnt/extra\text4\tdefaults\t0\t2\n",
            encoding="utf-8",
        )

        peer_boot_backing = tmp_path / "peer_boot_backing"
        (peer_boot_backing / "extlinux").mkdir(parents=True)
        (peer_boot_backing / "spacemit").mkdir(parents=True)
        (peer_boot_backing / "orangepiEnv.txt").write_text(
            f"rootdev=UUID={old_uuid}\nrootfstype=ext4\n", encoding="utf-8"
        )
        (peer_boot_backing / "armbianEnv.txt").write_text(
            "rootdev=LABEL=armbi_root\n", encoding="utf-8"
        )
        (peer_boot_backing / "extlinux" / "extlinux.conf").write_text(
            f'append="root=UUID={old_uuid} root=LABEL=armbi_root rw"\n', encoding="utf-8"
        )
        (peer_boot_backing / "spacemit" / "env_k1-x.txt").write_text(
            f"root=LABEL=armbi_root\nuuid={old_uuid}\n", encoding="utf-8"
        )

        state_dir = tmp_path / "state"
        state_dir.mkdir()
        (state_dir / "emmc_uuid").write_text(old_uuid, encoding="utf-8")
        (state_dir / "emmc_label").write_text("armbi_root", encoding="utf-8")
        (state_dir / "fail_boot_mount").write_text("1", encoding="utf-8")
        ops_log = tmp_path / "ops.log"
        mnt_map = tmp_path / "mnt_map"
        mnt_map.mkdir()

        _write_exe(
            bin_dir / "findmnt",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-n -o SOURCE /"* ]]; then
    printf '%s\\n' "{sd_p1}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"{dev_dir}/mmcblk2"* ]]; then
    lbl="$(cat "{state_dir}/emmc_label")"
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000" LABEL=""\\n' "{dev_dir}/mmcblk2"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="134217728" LABEL="armbi_boot"\\n' "{emmc_boot}"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000" LABEL="%s"\\n' "{emmc_root}" "$lbl"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s TYPE -o value"*) printf 'ext4\\n' ;;
    *"-s UUID -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then
            printf '%s\\n' "{old_uuid}"
        elif [[ "$node" == "{emmc_root}" ]]; then
            cat "{state_dir}/emmc_uuid"
            printf '\\n'
        fi
        ;;
    *"-s LABEL -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then
            printf 'rvdk_sd_root\\n'
        elif [[ "$node" == "{emmc_boot}" ]]; then
            printf 'armbi_boot\\n'
        elif [[ "$node" == "{emmc_root}" ]]; then
            cat "{state_dir}/emmc_label"
            printf '\\n'
        fi
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then
    printf 'e2label %s\\n' "$*" >> "{ops_log}"
    printf '%s' "$2" > "{state_dir}/emmc_label"
    exit 0
fi
if [[ "${{1:-}}" == "{sd_p1}" ]]; then
    printf 'rvdk_sd_root\\n'
elif [[ "${{1:-}}" == "{emmc_root}" ]]; then
    cat "{state_dir}/emmc_label"
    printf '\\n'
fi
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-l" ]]; then
    printf 'Default mount options:    user_xattr acl\\n'
    exit 0
fi
printf 'tune2fs %s\\n' "$*" >> "{ops_log}"
if [[ "${{1:-}}" == "-U" ]]; then
    target_dev="${{3:-}}"
    if [[ -f "{mnt_map}/root.dev" && "$(cat "{mnt_map}/root.dev")" == "$target_dev" ]]; then
        echo "tune2fs: filesystem is mounted" >&2
        exit 1
    fi
    if [[ ! -f "{state_dir}/fsck_clean" ]]; then
        echo "Please run 'e2fsck -f $target_dev' first." >&2
        exit 1
    fi
    printf '%s' "${{2:-}}" > "{state_dir}/emmc_uuid"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2fsck",
            f"""#!/usr/bin/env bash
printf 'e2fsck %s\\n' "$*" >> "{ops_log}"
if [[ "$*" == *"-pf"* ]]; then
    touch "{state_dir}/fsck_clean"
fi
exit 0
""",
        )
        _write_exe(bin_dir / "uuidgen", f"#!/usr/bin/env bash\nprintf '%s\\n' '{new_uuid}'\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "mountpoint",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
if [[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]]; then
    exit 0
fi
if [[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]; then
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "mount",
            f"""#!/usr/bin/env bash
src="$1"
tgt="$2"
printf 'mount %s %s\\n' "$src" "$tgt" >> "{ops_log}"
if [[ "$src" == "{emmc_root}" ]]; then
    rm -f "{state_dir}/fsck_clean"
    cp -a "{peer_root_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/root.tgt"
    printf '%s' "$src" > "{mnt_map}/root.dev"
    exit 0
elif [[ "$src" == "{emmc_boot}" ]]; then
    if [[ "$(cat "{state_dir}/fail_boot_mount")" == "1" ]]; then
        exit 32
    fi
    [[ -d "$tgt" ]] || exit 1
    cp -a "{peer_boot_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/boot.tgt"
    printf '%s' "$src" > "{mnt_map}/boot.dev"
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
printf 'umount %s\\n' "$tgt" >> "{ops_log}"
if [[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]]; then
    rm -rf "{peer_boot_backing}/"*
    cp -a "$tgt/." "{peer_boot_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/boot.tgt" "{mnt_map}/boot.dev"
    exit 0
fi
if [[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]; then
    if [[ -f "{mnt_map}/boot.tgt" ]]; then
        echo "umount: target is busy (/boot still mounted)" >&2
        exit 1
    fi
    rm -rf "{peer_root_backing}/"*
    cp -a "$tgt/." "{peer_root_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/root.tgt" "{mnt_map}/root.dev"
    exit 0
fi
exit 1
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        cmd = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_bsp}"
rvdk_bsp_converge_mmc_root_labels
"""

        # 1. Separate /boot mount failure cleans up rootfs mount + tmpdir and performs ZERO superblock writes
        proc_boot_fail = _run_bash(cmd, env=env)
        assert proc_boot_fail.returncode == 0, proc_boot_fail.stderr
        assert "Failed to mount peer eMMC boot partition" in proc_boot_fail.stdout
        ops1 = ops_log.read_text(encoding="utf-8").splitlines()
        assert any(line.startswith(f"mount {emmc_root}") for line in ops1)
        assert any(line.startswith(f"mount {emmc_boot}") for line in ops1)
        assert any(line.startswith("umount ") for line in ops1)
        assert all(not line.startswith(("tune2fs ", "e2label ")) for line in ops1), ops1
        assert (state_dir / "emmc_uuid").read_text(encoding="utf-8") == old_uuid
        assert (state_dir / "emmc_label").read_text(encoding="utf-8") == "armbi_root"
        assert list(mnt_tmp.iterdir()) == []
        assert not (mnt_map / "root.tgt").exists()
        assert not (mnt_map / "boot.tgt").exists()

        # 2. Both rootfs and /boot mount succeed -> rewrite UUID= + LABEL= across /etc/fstab & /boot/*,
        #    sync, unmount /boot then rootfs, then mutate UUID + LABEL
        ops_log.unlink()
        (state_dir / "fail_boot_mount").write_text("0", encoding="utf-8")
        proc_ok = _run_bash(cmd, env=env)
        assert proc_ok.returncode == 0, proc_ok.stderr
        assert f"De-collided duplicate eMMC ext4 UUID on {emmc_root} -> {new_uuid}" in proc_ok.stdout
        assert f"Labeled eMMC ext4 rootfs: {emmc_root} -> rvdk_emmc_root" in proc_ok.stdout
        assert (state_dir / "emmc_uuid").read_text(encoding="utf-8") == new_uuid
        assert (state_dir / "emmc_label").read_text(encoding="utf-8") == "rvdk_emmc_root"
        assert list(mnt_tmp.iterdir()) == []

        ops2 = ops_log.read_text(encoding="utf-8").splitlines()
        # Pre-mount e2fsck -pf, mount root, mount /boot, umount /boot, umount root,
        # post-unmount e2fsck -pf, tune2fs -U, e2label
        assert len(ops2) == 8, ops2
        assert ops2[0] == f"e2fsck -pf {emmc_root}"
        assert ops2[1].startswith(f"mount {emmc_root} ")
        assert ops2[2].startswith(f"mount {emmc_boot} ") and ops2[2].endswith("/boot")
        assert ops2[3].startswith("umount ") and ops2[3].endswith("/boot")
        assert ops2[4].startswith("umount ") and not ops2[4].endswith("/boot")
        assert ops2[5] == f"e2fsck -pf {emmc_root}"
        assert ops2[6] == f"tune2fs -U {new_uuid} {emmc_root}"
        assert ops2[7] == f"e2label {emmc_root} rvdk_emmc_root"

        assert (peer_root_backing / "etc" / "fstab").read_text(encoding="utf-8") == (
            f"UUID={new_uuid}\t/\text4\tdefaults\t0\t1\n"
            "LABEL=rvdk_emmc_root\t/mnt/clone\text4\tro\t0\t2\n"
            "LABEL=armbi_root2\t/mnt/extra\text4\tdefaults\t0\t2\n"
        )
        assert (peer_boot_backing / "orangepiEnv.txt").read_text(encoding="utf-8") == (
            f"rootdev=UUID={new_uuid}\nrootfstype=ext4\n"
        )
        assert (peer_boot_backing / "armbianEnv.txt").read_text(encoding="utf-8") == (
            "rootdev=LABEL=rvdk_emmc_root\n"
        )
        assert (peer_boot_backing / "extlinux" / "extlinux.conf").read_text(encoding="utf-8") == (
            f'append="root=UUID={new_uuid} root=LABEL=rvdk_emmc_root rw"\n'
        )
        assert (peer_boot_backing / "spacemit" / "env_k1-x.txt").read_text(encoding="utf-8") == (
            f"root=LABEL=rvdk_emmc_root\nuuid={new_uuid}\n"
        )

        # 3. Converged re-run emits [SKIP] and performs zero mounts or superblock mutations
        ops_log.unlink()
        proc_skip = _run_bash(cmd, env=env)
        assert proc_skip.returncode == 0, proc_skip.stderr
        assert "[SKIP]" in proc_skip.stdout
        assert "[OK]" not in proc_skip.stdout
        assert not ops_log.exists()

    def test_peer_symlink_escape_aborts_cleanly_and_allows_in_tree_relative_symlinks(
        self, tmp_path: Path
    ) -> None:
        patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, _ = self._prepare_bsp_harness(tmp_path)
        self._add_mmc_node(sys_block, dev_dir, "mmcblk0", "SD", ["mmcblk0p1"])
        self._add_mmc_node(sys_block, dev_dir, "mmcblk2", "MMC", ["mmcblk2p1", "mmcblk2p2"])

        sd_p1 = dev_dir / "mmcblk0p1"
        emmc_boot = dev_dir / "mmcblk2p1"
        emmc_root = dev_dir / "mmcblk2p2"
        old_uuid = "11111111-2222-3333-4444-555555555555"
        new_uuid = "22222222-3333-4444-5555-666666666666"

        host_etc = tmp_path / "host_etc"
        host_etc.mkdir()
        host_fstab = host_etc / "fstab"
        host_fstab_orig = f"UUID={old_uuid}\t/\text4\tdefaults\t0\t1\n"
        host_fstab.write_text(host_fstab_orig, encoding="utf-8")

        host_boot = tmp_path / "host_boot"
        host_boot.mkdir()
        host_env = host_boot / "orangepiEnv.txt"
        host_env_orig = f"rootdev=UUID={old_uuid}\n"
        host_env.write_text(host_env_orig, encoding="utf-8")

        peer_root_backing = tmp_path / "peer_root_backing"
        peer_root_backing.mkdir()
        (peer_root_backing / "etc").mkdir()
        (peer_root_backing / "etc" / "fstab").write_text(f"UUID={old_uuid}\t/\text4\tdefaults\t0\t1\n", encoding="utf-8")
        # Escaping symlink on peer rootfs: boot -> live host /boot
        (peer_root_backing / "boot").symlink_to(host_boot)

        state_dir = tmp_path / "state"
        state_dir.mkdir()
        (state_dir / "has_boot_part").write_text("1", encoding="utf-8")
        (state_dir / "emmc_uuid").write_text(old_uuid, encoding="utf-8")
        (state_dir / "emmc_label").write_text("armbi_root", encoding="utf-8")
        ops_log = tmp_path / "ops.log"
        mnt_map = tmp_path / "mnt_map"
        mnt_map.mkdir()

        _write_exe(
            bin_dir / "findmnt",
            f'#!/usr/bin/env bash\nif [[ "$*" == *"-n -o SOURCE /"* ]]; then printf "%s\\n" "{sd_p1}"; fi\nexit 0\n',
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"{dev_dir}/mmcblk2"* ]]; then
    lbl="$(cat "{state_dir}/emmc_label")"
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000" LABEL=""\\n' "{dev_dir}/mmcblk2"
    if [[ "$(cat "{state_dir}/has_boot_part")" == "1" ]]; then
        printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="134217728" LABEL="armbi_boot"\\n' "{emmc_boot}"
    fi
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000" LABEL="%s"\\n' "{emmc_root}" "$lbl"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s TYPE -o value"*) printf 'ext4\\n' ;;
    *"-s UUID -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then
            printf '%s\\n' "{old_uuid}"
        elif [[ "$node" == "{emmc_root}" ]]; then
            cat "{state_dir}/emmc_uuid"; printf '\\n'
        fi
        ;;
    *"-s LABEL -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'
        elif [[ "$node" == "{emmc_boot}" ]]; then printf 'armbi_boot\\n'
        elif [[ "$node" == "{emmc_root}" ]]; then cat "{state_dir}/emmc_label"; printf '\\n'
        fi
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then
    printf 'e2label %s\\n' "$*" >> "{ops_log}"
    printf '%s' "$2" > "{state_dir}/emmc_label"
    exit 0
fi
if [[ "${{1:-}}" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'; else cat "{state_dir}/emmc_label"; printf '\\n'; fi
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-l" ]]; then printf 'Default mount options:    user_xattr acl\\n'; exit 0; fi
printf 'tune2fs %s\\n' "$*" >> "{ops_log}"
if [[ "${{1:-}}" == "-U" ]]; then printf '%s' "${{2:-}}" > "{state_dir}/emmc_uuid"; fi
exit 0
""",
        )
        _write_exe(bin_dir / "e2fsck", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "uuidgen", f"#!/usr/bin/env bash\nprintf '%s\\n' '{new_uuid}'\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "mountpoint",
            f'#!/usr/bin/env bash\ntgt="${{@: -1}}"\n[[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]\n',
        )
        _write_exe(
            bin_dir / "mount",
            f"""#!/usr/bin/env bash
src="$1"; tgt="$2"
printf 'mount %s %s\\n' "$src" "$tgt" >> "{ops_log}"
if [[ "$src" == "{emmc_root}" ]]; then
    cp -a "{peer_root_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/root.tgt"
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
printf 'umount %s\\n' "$tgt" >> "{ops_log}"
if [[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]; then
    rm -rf "{peer_root_backing}/"*
    cp -a "$tgt/." "{peer_root_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/root.tgt"
    exit 0
fi
exit 1
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        cmd = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_bsp}"
rvdk_bsp_converge_mmc_root_labels
"""

        # Case A: boot -> host_boot symlink refused BEFORE mounting boot_slice
        proc_boot_sym = _run_bash(cmd, env=env)
        assert proc_boot_sym.returncode == 0, proc_boot_sym.stderr
        assert "[WARN]" in proc_boot_sym.stdout
        assert host_env.read_text(encoding="utf-8") == host_env_orig
        ops_a = ops_log.read_text(encoding="utf-8").splitlines()
        assert all(emmc_boot.name not in line for line in ops_a), ops_a
        assert all(not line.startswith(("tune2fs ", "e2label ")) for line in ops_a), ops_a
        assert list(mnt_tmp.iterdir()) == []

        # Case B: single-partition peer with etc -> host_etc symlink aborts cleanly
        ops_log.unlink()
        (state_dir / "has_boot_part").write_text("0", encoding="utf-8")
        (peer_root_backing / "boot").unlink()
        (peer_root_backing / "boot").mkdir()
        shutil.rmtree(peer_root_backing / "etc")
        (peer_root_backing / "etc").symlink_to(host_etc)
        proc_etc_sym = _run_bash(cmd, env=env)
        assert proc_etc_sym.returncode == 0, proc_etc_sym.stderr
        assert "[WARN]" in proc_etc_sym.stdout
        assert host_fstab.read_text(encoding="utf-8") == host_fstab_orig
        ops_b = ops_log.read_text(encoding="utf-8").splitlines()
        assert all(not line.startswith(("tune2fs ", "e2label ")) for line in ops_b), ops_b
        assert list(mnt_tmp.iterdir()) == []

        # Case C: legitimate in-tree relative symlink (boot/boot -> .) is allowed and rewritten
        ops_log.unlink()
        (peer_root_backing / "etc").unlink()
        (peer_root_backing / "etc").mkdir()
        (peer_root_backing / "etc" / "fstab").write_text(host_fstab_orig, encoding="utf-8")
        (peer_root_backing / "boot" / "extlinux").mkdir(parents=True)
        (peer_root_backing / "boot" / "extlinux" / "extlinux.conf").write_text(
            f"append root=UUID={old_uuid} root=LABEL=armbi_root\n", encoding="utf-8"
        )
        (peer_root_backing / "boot" / "boot").symlink_to(".")
        proc_rel_ok = _run_bash(cmd, env=env)
        assert proc_rel_ok.returncode == 0, proc_rel_ok.stderr
        assert "[WARN]" not in proc_rel_ok.stdout
        assert (peer_root_backing / "boot" / "extlinux" / "extlinux.conf").read_text(encoding="utf-8") == (
            f"append root=UUID={new_uuid} root=LABEL=rvdk_emmc_root\n"
        )
        assert (state_dir / "emmc_uuid").read_text(encoding="utf-8") == new_uuid
        assert (state_dir / "emmc_label").read_text(encoding="utf-8") == "rvdk_emmc_root"

    def test_corrupt_peer_e2fsck_rc4_aborts_without_mount_tune2fs_or_e2label(
        self, tmp_path: Path
    ) -> None:
        patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, _ = self._prepare_bsp_harness(tmp_path)
        self._add_mmc_node(sys_block, dev_dir, "mmcblk0", "SD", ["mmcblk0p1"])
        self._add_mmc_node(sys_block, dev_dir, "mmcblk2", "MMC", ["mmcblk2p1"])

        sd_p1 = dev_dir / "mmcblk0p1"
        emmc_p1 = dev_dir / "mmcblk2p1"
        shared_uuid = "11111111-2222-3333-4444-555555555555"
        ops_log = tmp_path / "ops.log"

        _write_exe(
            bin_dir / "findmnt",
            f'#!/usr/bin/env bash\nif [[ "$*" == *"-n -o SOURCE /"* ]]; then printf "%s\\n" "{sd_p1}"; fi\nexit 0\n',
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"{dev_dir}/mmcblk2"* ]]; then
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000" LABEL=""\\n' "{dev_dir}/mmcblk2"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000" LABEL="armbi_root"\\n' "{emmc_p1}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s TYPE -o value"*) printf 'ext4\\n' ;;
    *"-s UUID -o value"*) printf '%s\\n' "{shared_uuid}" ;;
    *"-s LABEL -o value"*) if [[ "$node" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'; else printf 'armbi_root\\n'; fi ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then printf 'e2label %s\\n' "$*" >> "{ops_log}"; exit 0; fi
if [[ "${{1:-}}" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'; else printf 'armbi_root\\n'; fi
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-l" ]]; then printf 'Default mount options:    user_xattr acl\\n'; exit 0; fi
printf 'tune2fs %s\\n' "$*" >> "{ops_log}"
exit 0
""",
        )
        _write_exe(bin_dir / "e2fsck", "#!/usr/bin/env bash\nexit 4\n")
        _write_exe(bin_dir / "mount", f'#!/usr/bin/env bash\nprintf "mount %s\\n" "$*" >> "{ops_log}"\nexit 0\n')
        _write_exe(bin_dir / "umount", f'#!/usr/bin/env bash\nprintf "umount %s\\n" "$*" >> "{ops_log}"\nexit 0\n')
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_bsp}"
rvdk_bsp_converge_mmc_root_labels
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, proc.stderr
        assert "[WARN]" in proc.stdout
        assert "e2fsck returned 4" in proc.stdout
        assert not ops_log.exists()
        assert list(mnt_tmp.iterdir()) == []


class TestRv2FlashEmmcAndMediaJson:
    @pytest.mark.parametrize(
        "bad_args",
        [
            ["--device"],
            ["-d"],
            ["--device", "-n"],
            ["--root-label"],
            ["--root-label", "--yes"],
            ["--hostname"],
            ["--hostname", "--dry-run"],
            ["--root-label", ""],
        ],
    )
    def test_flash_emmc_missing_or_flag_option_args_rejected(self, bad_args: list[str]) -> None:
        emmc_script = REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh"
        proc = subprocess.run(
            [BASH_BIN, str(emmc_script), *bad_args],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode != 0
        assert "requires an argument" in proc.stderr
        assert "shift count out of range" not in proc.stderr

    @pytest.mark.parametrize("use_register_cleanup", [True, False])
    @pytest.mark.parametrize(
        ("sig", "expected_rc"),
        [
            (signal.SIGTERM, 143),
            (signal.SIGINT, 130),
        ],
    )
    def test_flash_emmc_signal_cleanup_runs_once(
        self,
        tmp_path: Path,
        use_register_cleanup: bool,
        sig: signal.Signals,
        expected_rc: int,
    ) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        sd_root = dev_dir / "mmcblk0p1"
        emmc_dev = dev_dir / "mmcblk2"
        emmc_p1 = dev_dir / "mmcblk2p1"
        emmc_boot0 = dev_dir / "mmcblk2boot0"
        for node in (sd_root, emmc_dev, emmc_p1, emmc_boot0):
            node.write_text("", encoding="utf-8")

        uboot_dir = tmp_path / "uboot"
        uboot_dir.mkdir()
        for fn in ("bootinfo_emmc.bin", "bootinfo_sd.bin", "FSBL.bin", "u-boot-opensbi.itb"):
            (uboot_dir / fn).write_bytes(b"uboot")

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        systemctl_log = tmp_path / "systemctl.log"
        umount_log = tmp_path / "umount.log"
        _write_exe(
            bin_dir / "findmnt",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-n -o SOURCE /"* && "$*" != *"/boot"* && "$*" != *"/usr"* && "$*" != *"/var"* && "$*" != *"/home"* && "$*" != *"/etc"* && "$*" != *"/opt"* && "$*" != *"/root"* && "$*" != *"/srv"* ]]; then
    printf '%s\\n' "{sd_root}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-rn -o PATH,TYPE"*) printf '%s disk\\n%s part\\n' "{emmc_dev}" "{emmc_p1}" ;;
    *"-no PKNAME"*) printf 'mmcblk0\\n' ;;
    *"-dn -o TYPE"*) printf 'disk\\n' ;;
    *"-b -dn -o SIZE"*) printf '16000000000\\n' ;;
    *"-dn -o SIZE"*) printf '16G\\n' ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
if [[ "$*" == *"-s UUID -o value"* ]]; then
    if [[ "$node" == "{sd_root}" ]]; then
        printf '11111111-2222-3333-4444-555555555555\\n'
    else
        printf '22222222-3333-4444-5555-666666666666\\n'
    fi
elif [[ "$*" == *"-s LABEL -o value"* ]]; then
    printf 'rvdk_emmc_root\\n'
fi
exit 0
""",
        )
        _write_exe(bin_dir / "df", "#!/usr/bin/env bash\nprintf 'Filesystem 1M-blocks Used\\n/dev/root 8000 500\\n'\n")
        mnt_tmp = tmp_path / "mnt_tmp"
        mnt_tmp.mkdir()
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{umount_log}"
tgt="${{@: -1}}"
if [[ "$tgt" == *"/rvdk_rv2_emmc."* && -d "$tgt" ]]; then
    rm -rf "$tgt/"*
fi
exit 0
""",
        )
        _write_exe(bin_dir / "mountpoint", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "systemctl", f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{systemctl_log}"\nexit 0\n')
        for cmd in ("partprobe", "blockdev", "udevadm", "wipefs", "parted", "dd", "mkfs.ext4", "e2label", "mount", "sync", "rsync"):
            _write_exe(bin_dir / cmd, "#!/usr/bin/env bash\nexit 0\n")

        cleanup_count_log = tmp_path / "cleanup_count.log"
        pid_file = tmp_path / "emmc.pid"
        boot0_ro_file = tmp_path / "force_ro"
        boot0_ro_file.write_text("0\n", encoding="utf-8")

        rvdk_ci = _load_rvdk_ci()
        emmc_src = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh").read_text(encoding="utf-8"),
            REPO_ROOT,
        )
        if not use_register_cleanup:
            emmc_src = emmc_src.replace(
                "if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then",
                "if false; then",
            )

        pause_stub = (
            f'_EMMC_BOOT0_RO_UNLOCKED="{boot0_ro_file}"\n'
            '_STOPPED_SVCS=("postgresql.service")\n'
            f'printf "%s\\n" "$$" > "{pid_file}"\n'
            "sleep 30 >/dev/null 2>&1 &\n"
            "_wait_pid=$!\n"
            'wait "$_wait_pid"'
        )
        emmc_patched = tmp_path / "flash_emmc_sig.sh"
        emmc_text = (
            emmc_src.replace(
                'rvdk_require_root "${BASH_SOURCE[0]:-}" ${orig_args[@]+"${orig_args[@]}"}',
                "true",
                1,
            )
            .replace('! -b "$live_root"', '! -e "$live_root"')
            .replace('! -b "$target_dev"', '! -e "$target_dev"')
            .replace('! -b "$emmc_part"', '! -e "$emmc_part"')
            .replace("/usr/lib/u-boot/platform_install.sh", str(tmp_path / "no_platform_install.sh"))
            .replace("/usr/lib/linux-u-boot-*", str(uboot_dir))
            .replace("/etc/fstab", str(tmp_path / "no_fstab"))
            .replace("/tmp/rvdk_rv2_emmc.XXXXXX", f"{mnt_tmp}/rvdk_rv2_emmc.XXXXXX")
            .replace(
                '_rvdk_emmc_cleanup() {\n',
                f'_rvdk_emmc_cleanup() {{\n    echo "called" >> "{cleanup_count_log}"\n',
                1,
            )
            .replace(
                'rsync -aHAX --numeric-ids --delete "${rsync_excludes[@]}" / "${_EMMC_TMP_MNT}/"',
                pause_stub,
                1,
            )
        )
        emmc_patched.write_text(emmc_text, encoding="utf-8")
        emmc_patched.chmod(0o755)

        proc = subprocess.Popen(
            [BASH_BIN, "-c", '"$1" "$2" --force -y "$3"; exit $?', "_", BASH_BIN, str(emmc_patched), str(emmc_dev)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        try:
            deadline = time.monotonic() + 5.0
            while not pid_file.exists() or not pid_file.read_text(encoding="utf-8").strip():
                if proc.poll() is not None:
                    out, err = proc.communicate(timeout=2.0)
                    raise AssertionError(
                        f"flash-emmc.sh exited early (rc={proc.returncode}):\nstdout={out}\nstderr={err}"
                    )
                assert time.monotonic() < deadline, "Timed out waiting for flash-emmc.sh PID"
                time.sleep(0.02)
            child_pid = int(pid_file.read_text(encoding="utf-8").strip())
            os.kill(child_pid, sig)
            _, stderr = proc.communicate(timeout=5.0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()

        assert proc.returncode == expected_rc, stderr
        assert cleanup_count_log.read_text(encoding="utf-8").splitlines() == ["called"]
        assert boot0_ro_file.read_text(encoding="utf-8") == "1\n"
        assert "start postgresql.service" in systemctl_log.read_text(encoding="utf-8").splitlines()
        rv2_umounts = [line for line in umount_log.read_text(encoding="utf-8").splitlines() if "rvdk_rv2_emmc." in line]
        assert len(rv2_umounts) == 1
        assert not Path(rv2_umounts[0]).exists()

    def test_rv2_media_json_aligned_with_debian_trixie_image(self) -> None:
        manifest_path = REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "media.json"
        doc = json.loads(manifest_path.read_text(encoding="utf-8"))
        assert doc["schema_version"] == 1
        assert doc["default_os"] == "debian-13"
        sd = doc["media"]["sd"]
        assert "trixie" in sd["image"].lower()
        assert "trixie" in sd["description"].lower()



class TestPhase5FlashAndStorageRegressions:
    def test_bsp_converge_rolls_back_configs_when_tune2fs_fails(self, tmp_path: Path) -> None:
        helper = TestBspConvergeMmcPeerSafety()
        patched_bsp, sys_block, dev_dir, mnt_tmp, bin_dir, _ = helper._prepare_bsp_harness(tmp_path)
        helper._add_mmc_node(sys_block, dev_dir, "mmcblk0", "SD", ["mmcblk0p1"])
        helper._add_mmc_node(sys_block, dev_dir, "mmcblk2", "MMC", ["mmcblk2p1", "mmcblk2p2"])

        sd_p1 = dev_dir / "mmcblk0p1"
        emmc_boot = dev_dir / "mmcblk2p1"
        emmc_root = dev_dir / "mmcblk2p2"
        old_uuid = "11111111-2222-3333-4444-555555555555"
        new_uuid = "22222222-3333-4444-5555-666666666666"

        peer_root_backing = tmp_path / "peer_root"
        (peer_root_backing / "etc").mkdir(parents=True)
        (peer_root_backing / "boot").mkdir(parents=True)
        orig_fstab = f"UUID={old_uuid}\t/\text4\tdefaults\t0\t1\nLABEL=armbi_root\t/mnt/clone\text4\tro\t0\t2\n"
        (peer_root_backing / "etc" / "fstab").write_text(orig_fstab, encoding="utf-8")

        peer_boot_backing = tmp_path / "peer_boot"
        peer_boot_backing.mkdir()
        orig_env = f"rootdev=UUID={old_uuid}\nrootfstype=ext4\n"
        (peer_boot_backing / "orangepiEnv.txt").write_text(orig_env, encoding="utf-8")

        mnt_map = tmp_path / "mnt_map"
        mnt_map.mkdir()
        ops_log = tmp_path / "ops.log"

        _write_exe(
            bin_dir / "findmnt",
            f'#!/usr/bin/env bash\nif [[ "$*" == *"-n -o SOURCE /"* ]]; then printf "%s\\n" "{sd_p1}"; fi\nexit 0\n',
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"{dev_dir}/mmcblk2"* ]]; then
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000" LABEL=""\\n' "{dev_dir}/mmcblk2"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="134217728" LABEL="armbi_boot"\\n' "{emmc_boot}"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000" LABEL="armbi_root"\\n' "{emmc_root}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s TYPE -o value"*) printf 'ext4\\n' ;;
    *"-s UUID -o value"*) printf '%s\\n' "{old_uuid}" ;;
    *"-s LABEL -o value"*)
        if [[ "$node" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'
        elif [[ "$node" == "{emmc_boot}" ]]; then printf 'armbi_boot\\n'
        else printf 'armbi_root\\n'
        fi
        ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ $# -ge 2 ]]; then printf 'e2label %s\\n' "$*" >> "{ops_log}"; exit 0; fi
if [[ "${{1:-}}" == "{sd_p1}" ]]; then printf 'rvdk_sd_root\\n'; else printf 'armbi_root\\n'; fi
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-l" ]]; then printf 'Default mount options:    user_xattr acl\\n'; exit 0; fi
printf 'tune2fs %s\\n' "$*" >> "{ops_log}"
exit 1
""",
        )
        _write_exe(bin_dir / "e2fsck", f'#!/usr/bin/env bash\nprintf "e2fsck %s\\n" "$*" >> "{ops_log}"\nexit 0\n')
        _write_exe(bin_dir / "uuidgen", f"#!/usr/bin/env bash\nprintf '%s\\n' '{new_uuid}'\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "mountpoint",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
[[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]] && exit 0
[[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]] && exit 0
exit 1
""",
        )
        _write_exe(
            bin_dir / "mount",
            f"""#!/usr/bin/env bash
src="$1"; tgt="$2"
printf 'mount %s %s\\n' "$src" "$tgt" >> "{ops_log}"
if [[ "$src" == "{emmc_root}" ]]; then
    cp -a "{peer_root_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/root.tgt"
    exit 0
elif [[ "$src" == "{emmc_boot}" ]]; then
    cp -a "{peer_boot_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/boot.tgt"
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
printf 'umount %s\\n' "$tgt" >> "{ops_log}"
if [[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]]; then
    rm -rf "{peer_boot_backing}/"*
    cp -a "$tgt/." "{peer_boot_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/boot.tgt"
    exit 0
fi
if [[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]; then
    rm -rf "{peer_root_backing}/"*
    cp -a "$tgt/." "{peer_root_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/root.tgt"
    exit 0
fi
exit 1
""",
        )

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{patched_bsp}"
rvdk_bsp_converge_mmc_root_labels
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode != 0
        assert "tune2fs -U failed" in proc.stderr
        assert (peer_root_backing / "etc" / "fstab").read_text(encoding="utf-8") == orig_fstab
        assert (peer_boot_backing / "orangepiEnv.txt").read_text(encoding="utf-8") == orig_env
        assert list(mnt_tmp.iterdir()) == []
        ops = ops_log.read_text(encoding="utf-8").splitlines()
        assert all(not line.startswith("e2label ") for line in ops), ops

    def test_flash_postprocess_raw_ordering_boot_fail_symlink_and_rollback(self, tmp_path: Path) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        mmc1 = dev_dir / "mmcblk1"
        mmc1p1 = dev_dir / "mmcblk1p1"  # boot
        mmc1p2 = dev_dir / "mmcblk1p2"  # root
        mmc2p2 = dev_dir / "mmcblk2p2"  # colliding peer
        for node in (mmc1, mmc1p1, mmc1p2, mmc2p2):
            node.write_text("", encoding="utf-8")

        old_uuid = "11111111-2222-3333-4444-555555555555"
        new_uuid = "22222222-3333-4444-5555-666666666666"

        root_backing = tmp_path / "root_backing"
        (root_backing / "etc").mkdir(parents=True)
        (root_backing / "boot" / "boot" / "extlinux").mkdir(parents=True)
        boot_backing = tmp_path / "boot_backing"
        (boot_backing / "boot" / "extlinux").mkdir(parents=True)

        orig_fstab = f"UUID={old_uuid}\t/\text4\tdefaults\t0\t1\n"
        orig_uenv = f"root=UUID={old_uuid}\n"
        orig_extlinux = f"append root=UUID={old_uuid} rw\n"
        (root_backing / "etc" / "fstab").write_text(orig_fstab, encoding="utf-8")
        (boot_backing / "uEnv.txt").write_text(orig_uenv, encoding="utf-8")
        (boot_backing / "boot" / "extlinux" / "extlinux.conf").write_text(orig_extlinux, encoding="utf-8")

        state_dir = tmp_path / "state"
        state_dir.mkdir()
        (state_dir / "fail_boot_mount").write_text("1", encoding="utf-8")
        (state_dir / "fail_tune2fs").write_text("0", encoding="utf-8")
        mnt_map = tmp_path / "mnt_map"
        mnt_map.mkdir()
        ops_log = tmp_path / "ops.log"
        mnt_tmp = tmp_path / "mnt_tmp"
        mnt_tmp.mkdir()

        flash_src = (REPO_ROOT / "src" / "lib" / "flash.sh").read_text(encoding="utf-8")
        patched_flash = tmp_path / "flash_postproc_test.sh"
        patched_flash.write_text(
            flash_src.replace('[[ -b "$root_slice" ]]', '[[ -e "$root_slice" ]]')
            .replace('[[ -b "$boot_slice" ]]', '[[ -e "$boot_slice" ]]')
            .replace('[[ -n "$lp_path" && -b "$lp_path" ]]', '[[ -n "$lp_path" && -e "$lp_path" ]]')
            .replace('[[ -n "$cand" && -b "$cand" ]]', '[[ -n "$cand" && -e "$cand" ]]')
            .replace('[[ -b "$p" ]]', '[[ -e "$p" ]]')
            .replace("/tmp/rvdk_postflash.XXXXXX", f"{mnt_tmp}/rvdk_postflash.XXXXXX")
            .replace("/proc/sys/kernel/random/uuid", str(tmp_path / "no_proc_uuid"))
            .replace('source "${_FLASH_LIB_DIR}/common.sh"', f'source "{REPO_ROOT}/src/lib/common.sh"')
            .replace('source "${_FLASH_LIB_DIR}/storage_guard.sh"', f'source "{REPO_ROOT}/src/lib/storage_guard.sh"'),
            encoding="utf-8",
        )

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        _write_exe(bin_dir / "sudo", '#!/usr/bin/env bash\nexec "$@"\n')
        _write_exe(bin_dir / "partprobe", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "udevadm", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "uuidgen", f"#!/usr/bin/env bash\nprintf '%s\\n' '{new_uuid}'\n")
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
if [[ "$*" == *"-P -n -o PATH,TYPE,FSTYPE,SIZE"* ]]; then
    printf 'PATH="%s" TYPE="disk" FSTYPE="" SIZE="16000000000"\\n' "{mmc1}"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="134217728"\\n' "{mmc1p1}"
    printf 'PATH="%s" TYPE="part" FSTYPE="ext4" SIZE="15000000000"\\n' "{mmc1p2}"
    exit 0
fi
if [[ "$*" == *"-rn -o PATH,TYPE"* ]]; then
    printf '%s disk\\n%s part\\n%s part\\n' "{mmc1}" "{mmc1p1}" "{mmc1p2}"
    exit 0
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
case "$*" in
    *"-s UUID -o value"*) printf '%s\\n' "{old_uuid}" ;;
    *"-s LABEL -o value"*)
        if [[ "$node" == "{mmc1p1}" ]]; then
            printf 'armbi_boot\\n'
        else
            printf 'armbi_root\\n'
        fi
        ;;
    *"-t UUID={old_uuid} -o device"*) printf '%s\\n%s\\n' "{mmc1p2}" "{mmc2p2}" ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ "$#" -ge 2 ]]; then
    printf '%s' "$2" > "{state_dir}/cur_label"
elif [[ -f "{state_dir}/cur_label" ]]; then
    cat "{state_dir}/cur_label"
    printf '\\n'
else
    printf 'armbi_root\\n'
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "e2fsck",
            f"""#!/usr/bin/env bash
printf 'e2fsck %s\\n' "$*" >> "{ops_log}"
if [[ "$*" == *"-pf"* ]]; then
    touch "{state_dir}/fsck_clean"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "tune2fs",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-l" ]]; then
    dev="${{2:-}}"
    if [[ "$dev" == "{mmc1p1}" ]]; then
        printf 'Filesystem magic number:  0xEF53\\nFilesystem volume name:   armbi_boot\\nBlock count:              32768\\nBlock size:               4096\\nFilesystem features:      has_journal metadata_csum\\n'
    else
        printf 'Filesystem magic number:  0xEF53\\nFilesystem volume name:   armbi_root\\nBlock count:              1048576\\nBlock size:               4096\\nFilesystem features:      has_journal metadata_csum\\n'
    fi
    exit 0
fi
printf 'tune2fs %s\\n' "$*" >> "{ops_log}"
if [[ "${{1:-}}" == "-U" ]]; then
    if [[ "$(cat "{state_dir}/fail_tune2fs")" == "1" ]]; then
        exit 1
    fi
    if [[ ! -f "{state_dir}/fsck_clean" ]]; then
        echo "Please run e2fsck -f first." >&2
        exit 1
    fi
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "mountpoint",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
[[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]] && exit 0
[[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]] && exit 0
exit 1
""",
        )
        _write_exe(
            bin_dir / "mount",
            f"""#!/usr/bin/env bash
src="$1"; tgt="$2"
printf 'mount %s %s\\n' "$src" "$tgt" >> "{ops_log}"
if [[ "$src" == "{mmc1p2}" ]]; then
    rm -f "{state_dir}/fsck_clean"
    cp -a "{root_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/root.tgt"
    exit 0
elif [[ "$src" == "{mmc1p1}" ]]; then
    if [[ "$(cat "{state_dir}/fail_boot_mount")" == "1" ]]; then
        exit 32
    fi
    cp -a "{boot_backing}/." "$tgt/"
    printf '%s' "$tgt" > "{mnt_map}/boot.tgt"
    exit 0
fi
exit 1
""",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
printf 'umount %s\\n' "$tgt" >> "{ops_log}"
if [[ -f "{mnt_map}/boot.tgt" && "$(cat "{mnt_map}/boot.tgt")" == "$tgt" ]]; then
    rm -rf "{boot_backing}/"*
    cp -a "$tgt/." "{boot_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/boot.tgt"
    exit 0
fi
if [[ -f "{mnt_map}/root.tgt" && "$(cat "{mnt_map}/root.tgt")" == "$tgt" ]]; then
    rm -rf "{root_backing}/"*
    cp -a "$tgt/." "{root_backing}/"
    rm -rf "$tgt/"*
    rm -f "{mnt_map}/root.tgt"
    exit 0
fi
exit 0
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        run_cmd = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
source "{REPO_ROOT}/src/lib/storage_guard.sh"
source "{patched_flash}"
_rvdk_flash_postprocess_raw "Linux" "{mmc1}" "2" "rvdk_sd_root" "false" "false" "riscv64"
"""

        # 1. /boot mount failure must be fatal and perform ZERO tune2fs -U calls
        p_boot_fail = _run_bash(run_cmd, env=env)
        assert p_boot_fail.returncode != 0
        assert "Failed to mount separate /boot partition" in p_boot_fail.stderr
        ops_fail = ops_log.read_text(encoding="utf-8").splitlines()
        assert all(not line.startswith("tune2fs -U") for line in ops_fail), ops_fail

        # 2. Symlinked boot/uEnv.txt is never followed and parent-dir symlink escaping mount root aborts before tune2fs -U
        ops_log.unlink()
        (state_dir / "fail_boot_mount").write_text("0", encoding="utf-8")
        outside_uenv = tmp_path / "outside_uEnv.txt"
        outside_uenv.write_text(orig_uenv, encoding="utf-8")
        (boot_backing / "uEnv.txt").unlink()
        (boot_backing / "uEnv.txt").symlink_to(outside_uenv)
        outside_ext_dir = tmp_path / "outside_extlinux"
        outside_ext_dir.mkdir()
        (outside_ext_dir / "extlinux.conf").write_text(orig_extlinux, encoding="utf-8")
        shutil.rmtree(boot_backing / "boot" / "extlinux")
        (boot_backing / "boot" / "extlinux").symlink_to(outside_ext_dir)
        p_sym = _run_bash(run_cmd, env=env)
        assert p_sym.returncode != 0
        assert "Failed to update target boot configuration files" in p_sym.stderr
        assert outside_uenv.read_text(encoding="utf-8") == orig_uenv
        assert (outside_ext_dir / "extlinux.conf").read_text(encoding="utf-8") == orig_extlinux
        ops_sym = ops_log.read_text(encoding="utf-8").splitlines()
        assert all(not line.startswith("tune2fs -U") for line in ops_sym), ops_sym

        # 3. tune2fs -U failure rolls back rewritten fstab, uEnv.txt, and boot/extlinux/extlinux.conf
        ops_log.unlink()
        (boot_backing / "uEnv.txt").unlink()
        (boot_backing / "uEnv.txt").write_text(orig_uenv, encoding="utf-8")
        ext_path = boot_backing / "boot" / "extlinux"
        if ext_path.is_symlink() or ext_path.is_file():
            ext_path.unlink()
        elif ext_path.is_dir():
            shutil.rmtree(ext_path)
        ext_path.mkdir(parents=True)
        (boot_backing / "boot" / "extlinux" / "extlinux.conf").write_text(orig_extlinux, encoding="utf-8")
        (state_dir / "fail_tune2fs").write_text("1", encoding="utf-8")
        p_rb = _run_bash(run_cmd, env=env)
        assert p_rb.returncode != 0
        assert (root_backing / "etc" / "fstab").read_text(encoding="utf-8") == orig_fstab
        assert (boot_backing / "uEnv.txt").read_text(encoding="utf-8") == orig_uenv
        assert (boot_backing / "boot" / "extlinux" / "extlinux.conf").read_text(encoding="utf-8") == orig_extlinux

        # 4. Happy path: rewrites fstab, uEnv.txt, boot/extlinux/extlinux.conf; runs e2fsck -pf post-unmount before tune2fs -U
        ops_log.unlink()
        (state_dir / "fail_tune2fs").write_text("0", encoding="utf-8")
        p_ok = _run_bash(run_cmd, env=env)
        assert p_ok.returncode == 0, p_ok.stderr
        assert (root_backing / "etc" / "fstab").read_text(encoding="utf-8") == f"UUID={new_uuid}\t/\text4\tdefaults\t0\t1\n"
        assert (boot_backing / "uEnv.txt").read_text(encoding="utf-8") == f"root=UUID={new_uuid}\n"
        assert (boot_backing / "boot" / "extlinux" / "extlinux.conf").read_text(encoding="utf-8") == f"append root=UUID={new_uuid} rw\n"
        ops_ok = ops_log.read_text(encoding="utf-8").splitlines()
        tune_idx = max(i for i, line in enumerate(ops_ok) if line == f"tune2fs -U {new_uuid} {mmc1p2}")
        mount_idx = max(i for i, line in enumerate(ops_ok[:tune_idx]) if line.startswith(f"mount {mmc1p2} "))
        umount_idx = max(i for i, line in enumerate(ops_ok[:tune_idx]) if line.startswith("umount ") and "rvdk_postflash" in line)
        fsck_idx = max(i for i, line in enumerate(ops_ok[:tune_idx]) if line == f"e2fsck -pf {mmc1p2}")
        assert mount_idx < umount_idx < fsck_idx < tune_idx, ops_ok

    def test_esp32p4_linux_flash_sd_vfat_rejects_cp_preserve(self, tmp_path: Path) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        sdb = dev_dir / "sdb"
        sdb1 = dev_dir / "sdb1"
        sdb.write_text("", encoding="utf-8")
        sdb1.write_text("", encoding="utf-8")

        stage_dir = tmp_path / "stage_src"
        (stage_dir / "config").mkdir(parents=True)
        (stage_dir / "config" / "rvdk-kit.env").write_text("RVDK_BOARD=waveshare/esp32-p4-wifi6\n", encoding="utf-8")

        vfat_mnt_backing = tmp_path / "vfat_mnt"
        vfat_mnt_backing.mkdir()
        mnt_tmp = tmp_path / "mnt_tmp"
        mnt_tmp.mkdir()
        cp_log = tmp_path / "cp.log"

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        real_cp = shutil.which("cp") or "/bin/cp"
        _write_exe(
            bin_dir / "cp",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{cp_log}"
for arg in "$@"; do
    case "$arg" in
        -a|-p|--archive|--preserve|--preserve=*)
            echo "cp: failed to preserve ownership on vfat: Operation not permitted" >&2
            exit 1
            ;;
    esac
done
# macOS BSD cp lacks --no-preserve; strip GNU-only --no-preserve=* before delegating
args=()
for arg in "$@"; do
    [[ "$arg" == --no-preserve=* ]] && continue
    args+=("$arg")
done
exec "{real_cp}" "${{args[@]}}"
""",
        )
        _write_exe(bin_dir / "sudo", '#!/usr/bin/env bash\nexec "$@"\n')
        _write_exe(bin_dir / "parted", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "mkfs.vfat", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "wipefs", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "partprobe", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "udevadm", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "eject", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "findmnt", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-rn -o PATH,TYPE"*) printf '%s disk\\n%s part\\n' "{sdb}" "{sdb1}" ;;
    *"-dn -o TYPE"*) printf 'disk\\n' ;;
    *"-dn -o RM"*) printf '1\\n' ;;
    *"-dn -o HOTPLUG"*) printf '1\\n' ;;
    *"-dn -o TRAN"*) printf 'usb\\n' ;;
    *"-b -dn -o SIZE"*) printf '32000000000\\n' ;;
    *"-dn -o VENDOR,MODEL,SIZE"*) printf 'USB SD 32G\\n' ;;
    *"-dn -o SIZE,MODEL"*) printf '32G USB_SD\\n' ;;
    *"-dn -o MOUNTPOINTS"*) printf '\\n' ;;
esac
exit 0
""",
        )
        _write_exe(bin_dir / "mount", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
if [[ "$tgt" == *"/rvdk_p4_sd_mnt."* && -d "$tgt" ]]; then
    "{real_cp}" -R "$tgt/." "{vfat_mnt_backing}/"
    rm -rf "$tgt/"*
fi
exit 0
""",
        )

        rvdk_ci = _load_rvdk_ci()
        flash_sd_src = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "flash-sd.sh").read_text(encoding="utf-8"),
            REPO_ROOT,
        )
        fake_board_dir = tmp_path / "repo" / "boards" / "waveshare" / "esp32-p4-wifi6"
        fake_board_dir.mkdir(parents=True)
        (tmp_path / "repo" / "bsp").symlink_to(REPO_ROOT / "src" / "bsp")
        (tmp_path / "repo" / "lib").symlink_to(REPO_ROOT / "src" / "lib")
        (fake_board_dir / "deeptune.sh").symlink_to(REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "deeptune.sh")
        (fake_board_dir / "media.json").symlink_to(REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "media.json")
        (fake_board_dir / "quirks").symlink_to(REPO_ROOT / "src" / "boards" / "waveshare" / "esp32-p4-wifi6" / "quirks")
        patched_sd = fake_board_dir / "p4_flash_sd_linux.sh"
        patched_sd.write_text(
            flash_sd_src.replace('[[ -b "$arg" ]]', '[[ -e "$arg" ]]')
            .replace('! -b "$RESOLVED_BLOCK_DEV"', '! -e "$RESOLVED_BLOCK_DEV"')
            .replace('[[ -b "$PART_DEV" ]]', '[[ -e "$PART_DEV" ]]')
            .replace("/tmp/rvdk_p4_sd_mnt.XXXXXX", f"{mnt_tmp}/rvdk_p4_sd_mnt.XXXXXX"),
            encoding="utf-8",
        )

        proc = _run_bash(
            f'bash "{patched_sd}" "{sdb}" --stage-dir "{stage_dir}" -y --noprogbar',
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, f"stdout={proc.stdout}\nstderr={proc.stderr}"
        assert (vfat_mnt_backing / "config" / "rvdk-kit.env").is_file()
        cp_calls = cp_log.read_text(encoding="utf-8").splitlines()
        assert any("--no-preserve=mode,ownership" in c for c in cp_calls), cp_calls

    def test_rv2_flash_emmc_preserves_custom_fstab_mounts_and_creates_dirs(self, tmp_path: Path) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        sd_root = dev_dir / "mmcblk0p1"
        emmc_dev = dev_dir / "mmcblk2"
        emmc_p1 = dev_dir / "mmcblk2p1"
        for node in (sd_root, emmc_dev, emmc_p1):
            node.write_text("", encoding="utf-8")

        uboot_dir = tmp_path / "uboot"
        uboot_dir.mkdir()
        for fn in ("bootinfo_emmc.bin", "bootinfo_sd.bin", "FSBL.bin", "u-boot-opensbi.itb"):
            (uboot_dir / fn).write_bytes(b"uboot")

        host_fstab = tmp_path / "host_fstab"
        host_fstab.write_text(
            "# Host fstab\n"
            "UUID=11111111-2222-3333-4444-555555555555\t/\text4\tdefaults\t0\t1\n"
            "UUID=aaaa-bbbb\t/boot\text4\tdefaults\t0\t2\n"
            "tmpfs\t/tmp\ttmpfs\tdefaults\t0\t0\n"
            "tmpfs\t/run/user\ttmpfs\tdefaults\t0\t0\n"
            "proc\t/proc\tproc\tdefaults\t0\t0\n"
            "/dev/mmcblk0p2\t/mnt/sd_extra\text4\tdefaults\t0\t2\n"
            "/swapfile\tnone\tswap\tsw\t0\t0\n"
            "UUID=33333333-4444-5555-6666-777777777777\t/srv/data\txfs\tdefaults,noatime\t0\t2\n"
            "UUID=44444444-5555-6666-7777-888888888888\t/var/lib/postgresql\text4\tdefaults,noatime\t0\t2\n",
            encoding="utf-8",
        )

        emmc_backing = tmp_path / "emmc_backing"
        emmc_backing.mkdir()
        mnt_tmp = tmp_path / "mnt_tmp"
        mnt_tmp.mkdir()

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        _write_exe(
            bin_dir / "findmnt",
            f'#!/usr/bin/env bash\nif [[ "$*" == *"-n -o SOURCE /"* && "$*" != *"/boot"* && "$*" != *"/usr"* && "$*" != *"/var"* && "$*" != *"/home"* && "$*" != *"/etc"* && "$*" != *"/opt"* && "$*" != *"/root"* && "$*" != *"/srv"* ]]; then printf "%s\\n" "{sd_root}"; fi\nexit 0\n',
        )
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-rn -o PATH,TYPE"*) printf '%s disk\\n%s part\\n' "{emmc_dev}" "{emmc_p1}" ;;
    *"-no PKNAME"*) printf 'mmcblk0\\n' ;;
    *"-dn -o TYPE"*) printf 'disk\\n' ;;
    *"-b -dn -o SIZE"*) printf '16000000000\\n' ;;
    *"-dn -o SIZE"*) printf '16G\\n' ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "blkid",
            f"""#!/usr/bin/env bash
node="${{@: -1}}"
if [[ "$*" == *"-s UUID -o value"* ]]; then
    if [[ "$node" == "{sd_root}" ]]; then
        printf '11111111-2222-3333-4444-555555555555\\n'
    else
        printf '22222222-3333-4444-5555-666666666666\\n'
    fi
elif [[ "$*" == *"-s LABEL -o value"* ]]; then
    printf 'rvdk_emmc_root\\n'
fi
exit 0
""",
        )
        _write_exe(bin_dir / "df", "#!/usr/bin/env bash\nprintf 'Filesystem 1M-blocks Used\\n/dev/root 8000 500\\n'\n")
        _write_exe(bin_dir / "mountpoint", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "mount",
            """#!/usr/bin/env bash
tgt="${@: -1}"
mkdir -p "$tgt/etc" "$tgt/boot"
exit 0
""",
        )
        _write_exe(
            bin_dir / "umount",
            f"""#!/usr/bin/env bash
tgt="${{@: -1}}"
if [[ "$tgt" == *"/rvdk_rv2_emmc."* && -d "$tgt" ]]; then
    cp -R "$tgt/." "{emmc_backing}/"
    rm -rf "$tgt/"*
fi
exit 0
""",
        )
        for cmd in ("partprobe", "blockdev", "udevadm", "wipefs", "parted", "dd", "mkfs.ext4", "sync", "rsync", "systemctl"):
            _write_exe(bin_dir / cmd, "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "e2label",
            f"""#!/usr/bin/env bash
if [[ "${{#}}" -eq 1 ]]; then
    if [[ "$1" == "{sd_root}" ]]; then
        printf 'rvdk_sd_root\\n'
    else
        printf 'rvdk_emmc_root\\n'
    fi
fi
exit 0
""",
        )

        rvdk_ci = _load_rvdk_ci()
        emmc_src = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "boards" / "orangepi" / "rv2" / "flash-emmc.sh").read_text(encoding="utf-8"),
            REPO_ROOT,
        )
        emmc_patched = tmp_path / "flash_emmc_fstab.sh"
        emmc_patched.write_text(
            emmc_src.replace(
                'rvdk_require_root "${BASH_SOURCE[0]:-}" ${orig_args[@]+"${orig_args[@]}"}',
                "true",
                1,
            )
            .replace('! -b "$live_root"', '! -e "$live_root"')
            .replace('! -b "$target_dev"', '! -e "$target_dev"')
            .replace('! -b "$emmc_part"', '! -e "$emmc_part"')
            .replace("/usr/lib/u-boot/platform_install.sh", str(tmp_path / "no_platform_install.sh"))
            .replace("/usr/lib/linux-u-boot-*", str(uboot_dir))
            .replace("if [[ -f /etc/fstab ]]; then", f'if [[ -f "{host_fstab}" ]]; then')
            .replace("' /etc/fstab)", f'\' "{host_fstab}")')
            .replace("/tmp/rvdk_rv2_emmc.XXXXXX", f"{mnt_tmp}/rvdk_rv2_emmc.XXXXXX"),
            encoding="utf-8",
        )

        proc = _run_bash(
            f'bash "{emmc_patched}" --force -y "{emmc_dev}"',
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, f"stdout={proc.stdout}\nstderr={proc.stderr}"
        out_fstab = (emmc_backing / "etc" / "fstab").read_text(encoding="utf-8")
        assert "UUID=22222222-3333-4444-5555-666666666666\t/\text4" in out_fstab
        assert "UUID=33333333-4444-5555-6666-777777777777\t/srv/data\txfs\tdefaults,noatime\t0\t2" in out_fstab
        assert "UUID=44444444-5555-6666-7777-888888888888\t/var/lib/postgresql\text4\tdefaults,noatime\t0\t2" in out_fstab
        assert "/mnt/sd_extra" not in out_fstab
        assert "/swapfile" not in out_fstab
        assert "/run/user" not in out_fstab
        assert "\tproc\t" not in out_fstab
        assert "/boot" not in out_fstab
        assert (emmc_backing / "srv" / "data").is_dir()
        assert (emmc_backing / "var" / "lib" / "postgresql").is_dir()


class TestFlashPurgeCachedImages:
    def _populate_mixed_cache(self, tmp_path: Path) -> tuple[Path, Path]:
        cache_dir = tmp_path / "cache"
        cache_dir.mkdir(parents=True)

        # Orange Pi RV2 artifacts (current manifest + sidecars + stale version + stage dir)
        (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2").write_bytes(b"R" * 4096)
        (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.sha256").write_text("abc\n", encoding="utf-8")
        (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.part").write_bytes(b"P" * 512)
        (cache_dir / "Orangepirv2_0.9.0_debian_trixie.img.bz2").write_bytes(b"O" * 2048)
        rv2_stage = cache_dir / "rv2-sd-stage"
        rv2_stage.mkdir()
        (rv2_stage / "payload.img").write_bytes(b"S" * 1024)
        (cache_dir / "rv2-sd-stage.rvdk-stage.sha256").write_text("stamp\n", encoding="utf-8")

        # Orange Pi RV (non-RV2) artifact to guard against prefix collision
        (cache_dir / "Orangepirv_1.0.0_debian.img.bz2").write_bytes(b"V" * 1024)

        # StarFive VF2 & VF2-Lite artifacts
        (cache_dir / "starfive-jh7110-202510-minimal-desktop-wayland.img.zst").write_bytes(b"F" * 4096)
        (cache_dir / "starfive-jh7110-202510-minimal-desktop-wayland.img.bz2").write_bytes(b"F" * 2048)
        (cache_dir / "vf2-custom-test.img.zst").write_bytes(b"C" * 1024)
        (cache_dir / "vf2-lite-202510.img.zst").write_bytes(b"L" * 1024)
        (cache_dir / "vf2lite-202510.img.zst").write_bytes(b"L" * 1024)

        # SiFive P550 artifacts (primary + fallback + uboot_ext4 staging)
        (cache_dir / "sifive-p550-ubuntu-24.04-preinstalled-server-riscv64.img.zst").write_bytes(b"U" * 4096)
        (cache_dir / "ubuntu-24.04-preinstalled-server-riscv64.img.xz").write_bytes(b"U" * 2048)
        p550_stage = cache_dir / "p550-usb-stage"
        p550_stage.mkdir()
        (p550_stage / "ubuntu-24.04-preinstalled-server-riscv64.img").write_bytes(b"X" * 8192)
        (cache_dir / "p550-usb-stage.rvdk-stage.sha256").write_text("p550stamp\n", encoding="utf-8")

        # Uncataloged stale flash image + tmp sidecar
        (cache_dir / "custom-old-riscv.img.xz").write_bytes(b"Z" * 1024)
        (cache_dir / "custom-old-riscv.img.xz.sha256.tmp").write_text("tmp\n", encoding="utf-8")

        # Non-flash caches that MUST be preserved
        (cache_dir / "tailscale").mkdir()
        (cache_dir / "tailscale" / "tailscale_1.80_riscv64.tgz").write_bytes(b"T" * 512)
        (cache_dir / "go" / "pkg" / "mod").mkdir(parents=True)
        (cache_dir / "go" / "pkg" / "mod" / "cache.txt").write_text("go\n", encoding="utf-8")
        (cache_dir / "rvdk-postgresql-18.7-riscv64.tar.zst").write_bytes(b"G" * 512)
        (cache_dir / "rvdk-postgresql-18.7-riscv64.tar.zst.sha256").write_text("pg\n", encoding="utf-8")
        (cache_dir / "notes.txt").write_text("keep\n", encoding="utf-8")

        # Symlink pointing outside cache_dir (must be ignored; external file preserved)
        outside_file = tmp_path / "outside.img.zst"
        outside_file.write_bytes(b"E" * 256)
        (cache_dir / "symlinked-rv2.img.zst").symlink_to(outside_file)

        return cache_dir, outside_file

    def test_purge_all_removes_flash_artifacts_and_preserves_non_flash_caches(self, tmp_path: Path) -> None:
        cache_dir, outside_file = self._populate_mixed_cache(tmp_path)
        env = {"RVDK_CACHE_DIR": str(cache_dir)}

        # 1. Dry-run previews without deleting
        dry = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --dry-run',
            env=env,
        )
        assert dry.returncode == 0, dry.stderr
        assert "[DRY-RUN] Would purge" in dry.stdout
        assert "reclaimable" in dry.stdout
        assert (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2").is_file()
        assert (cache_dir / "p550-usb-stage").is_dir()

        # 2. Actual purge removes all flash images, sidecars, and staging caches
        run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images',
            env=env,
        )
        assert run.returncode == 0, run.stderr
        assert "[OK]" in run.stdout
        assert "reclaimed" in run.stdout

        for removed in (
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2",
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.sha256",
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.part",
            "Orangepirv2_0.9.0_debian_trixie.img.bz2",
            "rv2-sd-stage",
            "rv2-sd-stage.rvdk-stage.sha256",
            "Orangepirv_1.0.0_debian.img.bz2",
            "starfive-jh7110-202510-minimal-desktop-wayland.img.zst",
            "starfive-jh7110-202510-minimal-desktop-wayland.img.bz2",
            "vf2-custom-test.img.zst",
            "vf2-lite-202510.img.zst",
            "vf2lite-202510.img.zst",
            "sifive-p550-ubuntu-24.04-preinstalled-server-riscv64.img.zst",
            "ubuntu-24.04-preinstalled-server-riscv64.img.xz",
            "p550-usb-stage",
            "p550-usb-stage.rvdk-stage.sha256",
            "custom-old-riscv.img.xz",
            "custom-old-riscv.img.xz.sha256.tmp",
        ):
            assert not (cache_dir / removed).exists(), f"Expected {removed} to be purged"

        # Cache dir itself, non-flash caches, and symlinked outside file MUST survive
        assert cache_dir.is_dir()
        assert (cache_dir / "tailscale" / "tailscale_1.80_riscv64.tgz").is_file()
        assert (cache_dir / "go" / "pkg" / "mod" / "cache.txt").is_file()
        assert (cache_dir / "rvdk-postgresql-18.7-riscv64.tar.zst").is_file()
        assert (cache_dir / "rvdk-postgresql-18.7-riscv64.tar.zst.sha256").is_file()
        assert (cache_dir / "notes.txt").is_file()
        assert outside_file.is_file()

        # 3. Second run is strictly idempotent ([SKIP], exit 0)
        rerun = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images',
            env=env,
        )
        assert rerun.returncode == 0, rerun.stderr
        assert "[SKIP]" in rerun.stdout
        assert "No locally cached flash images found" in rerun.stdout

    @pytest.mark.parametrize(
        "cli_args",
        [
            "rv2",
            "--target rv2",
            "--target=rv2",
            "--target orangepi/rv2",
            "orangepi-rv2",
        ],
    )
    def test_purge_target_rv2_forms_only_purge_rv2_artifacts(self, tmp_path: Path, cli_args: str) -> None:
        cache_dir, outside_file = self._populate_mixed_cache(tmp_path)
        env = {"RVDK_CACHE_DIR": str(cache_dir)}

        run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images {cli_args}',
            env=env,
        )
        assert run.returncode == 0, run.stderr
        assert "for orangepi/rv2" in run.stdout

        # All RV2 artifacts purged
        for removed in (
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2",
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.sha256",
            "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2.part",
            "Orangepirv2_0.9.0_debian_trixie.img.bz2",
            "rv2-sd-stage",
            "rv2-sd-stage.rvdk-stage.sha256",
        ):
            assert not (cache_dir / removed).exists(), f"Expected {removed} to be purged for rv2"

        # All other boards & non-flash caches preserved
        for kept in (
            "Orangepirv_1.0.0_debian.img.bz2",
            "starfive-jh7110-202510-minimal-desktop-wayland.img.zst",
            "starfive-jh7110-202510-minimal-desktop-wayland.img.bz2",
            "vf2-custom-test.img.zst",
            "vf2-lite-202510.img.zst",
            "sifive-p550-ubuntu-24.04-preinstalled-server-riscv64.img.zst",
            "ubuntu-24.04-preinstalled-server-riscv64.img.xz",
            "p550-usb-stage",
            "p550-usb-stage.rvdk-stage.sha256",
            "custom-old-riscv.img.xz",
            "tailscale/tailscale_1.80_riscv64.tgz",
            "rvdk-postgresql-18.7-riscv64.tar.zst",
        ):
            assert (cache_dir / kept).exists(), f"Expected {kept} to be preserved when targeting rv2"
        assert outside_file.is_file()

        # Idempotent re-run emits [SKIP]
        rerun = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images {cli_args}',
            env=env,
        )
        assert rerun.returncode == 0, rerun.stderr
        assert "[SKIP]" in rerun.stdout
        assert "No locally cached flash images found for orangepi/rv2" in rerun.stdout

    def test_purge_target_specificity_p550_vf2_and_rv_no_cross_board_bleed(self, tmp_path: Path) -> None:
        cache_dir, _ = self._populate_mixed_cache(tmp_path)
        env = {"RVDK_CACHE_DIR": str(cache_dir)}

        # 1. Target p550 purges primary, fallback, and uboot_ext4 stage dir/stamp only
        p550_run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --target p550',
            env=env,
        )
        assert p550_run.returncode == 0, p550_run.stderr
        assert not (cache_dir / "sifive-p550-ubuntu-24.04-preinstalled-server-riscv64.img.zst").exists()
        assert not (cache_dir / "ubuntu-24.04-preinstalled-server-riscv64.img.xz").exists()
        assert not (cache_dir / "p550-usb-stage").exists()
        assert not (cache_dir / "p550-usb-stage.rvdk-stage.sha256").exists()
        assert (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2").is_file()

        # 2. Target vf2 purges vf2 primary/fallback/stale while preserving vf2-lite
        vf2_run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images vf2',
            env=env,
        )
        assert vf2_run.returncode == 0, vf2_run.stderr
        assert not (cache_dir / "starfive-jh7110-202510-minimal-desktop-wayland.img.zst").exists()
        assert not (cache_dir / "starfive-jh7110-202510-minimal-desktop-wayland.img.bz2").exists()
        assert not (cache_dir / "vf2-custom-test.img.zst").exists()
        assert (cache_dir / "vf2-lite-202510.img.zst").is_file()
        assert (cache_dir / "vf2lite-202510.img.zst").is_file()

        # 3. Target orangepi/rv purges Orangepirv_* while preserving Orangepirv2_*
        rv_run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --target rv',
            env=env,
        )
        assert rv_run.returncode == 0, rv_run.stderr
        assert not (cache_dir / "Orangepirv_1.0.0_debian.img.bz2").exists()
        assert (cache_dir / "Orangepirv2_1.0.0_debian_trixie_minimal_linux6.6.63-v3.img.bz2").is_file()

    def test_purge_cli_validation_help_and_unsafe_cache_dir_interlock(self, tmp_path: Path) -> None:
        missing_cache = tmp_path / "does_not_exist" / "cache"
        env = {"RVDK_CACHE_DIR": str(missing_cache)}

        # Help works without touching filesystem
        help_run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --help',
            env=env,
        )
        assert help_run.returncode == 0, help_run.stderr
        assert "--target <board>" in help_run.stdout

        # Missing cache dir with valid target exits 0 with [SKIP]
        empty_run = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --target rv2',
            env=env,
        )
        assert empty_run.returncode == 0, empty_run.stderr
        assert "[SKIP]" in empty_run.stdout

        # Unknown board fails fast even when cache dir does not exist
        bad_board = _run_bash(
            f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images --target nonexistent-board',
            env=env,
        )
        assert bad_board.returncode != 0
        assert "Unknown board 'nonexistent-board'" in bad_board.stderr

        # Missing --target argument, duplicate target, and unknown flag all fail fast
        for bad_args in ("--target", "--target=", "--target --dry-run", "rv2 --target vf2", "rv2 vf2", "--bogus"):
            proc = _run_bash(
                f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images {bad_args}',
                env=env,
            )
            assert proc.returncode != 0, f"Expected failure for args: {bad_args}"

        # Unsafe RVDK_CACHE_DIR values fail closed via rvdk_assert_safe_managed_dir
        symlink_cache = tmp_path / "symlink_cache"
        real_dir = tmp_path / "real_cache"
        real_dir.mkdir()
        symlink_cache.symlink_to(real_dir)
        for bad_cache in ("/", "/tmp", "relative/cache", str(symlink_cache)):
            bad_env_run = _run_bash(
                f'bash "{REPO_ROOT}/bootstrap.sh" flash purge-cached-images',
                env={"RVDK_CACHE_DIR": bad_cache},
            )
            assert bad_env_run.returncode != 0, f"Unsafe RVDK_CACHE_DIR={bad_cache!r} was not rejected"
            assert "Unsafe RVDK_CACHE_DIR" in bad_env_run.stderr


def _build_synthetic_gpt_image(path: Path, total_sectors: int = 4096) -> bytes:
    """Create a valid minimal 512B-sector UEFI/GPT disk image for unit tests."""
    import struct
    import zlib

    sector = 512
    num_entries = 128
    entry_size = 128
    part_bytes = num_entries * entry_size
    part_sectors = (part_bytes + sector - 1) // sector
    first_usable = 2 + part_sectors
    backup_lba = total_sectors - 1
    backup_part_lba = backup_lba - part_sectors
    last_usable = backup_part_lba - 1

    buf = bytearray(total_sectors * sector)
    # Protective MBR signature at 510..512
    buf[510] = 0x55
    buf[511] = 0xAA

    # One dummy ESP partition entry (LBA 2048..3071)
    part_array = bytearray(part_sectors * sector)
    esp_type_guid = bytes.fromhex("28732ac11ff8d211ba4b00a0c93ec93b")
    unique_guid = bytes.fromhex("0102030405060708090a0b0c0d0e0f10")
    struct.pack_into("<16s16sQQQ", part_array, 0, esp_type_guid, unique_guid, 2048, 3071, 0)
    part_crc = zlib.crc32(part_array[:part_bytes]) & 0xFFFFFFFF

    disk_guid = bytes.fromhex("11223344556677889900aabbccddeeff")
    hdr_size = 92

    def make_header(my_lba: int, alt_lba: int, entry_lba: int) -> bytes:
        hdr = bytearray(sector)
        struct.pack_into(
            "<8sIIIIQQQQ16sQIII",
            hdr,
            0,
            b"EFI PART",
            0x00010000,
            hdr_size,
            0,
            0,
            my_lba,
            alt_lba,
            first_usable,
            last_usable,
            disk_guid,
            entry_lba,
            num_entries,
            entry_size,
            part_crc,
        )
        crc = zlib.crc32(hdr[:hdr_size]) & 0xFFFFFFFF
        struct.pack_into("<I", hdr, 16, crc)
        return bytes(hdr)

    pri_hdr = make_header(1, backup_lba, 2)
    bak_hdr = make_header(backup_lba, 1, backup_part_lba)

    buf[sector : 2 * sector] = pri_hdr
    buf[2 * sector : (2 + part_sectors) * sector] = part_array
    buf[backup_part_lba * sector : backup_lba * sector] = part_array
    buf[backup_lba * sector : (backup_lba + 1) * sector] = bak_hdr

    raw = bytes(buf)
    path.write_bytes(raw)
    return raw


class TestMilkVTitanNvmeFlasher:
    @pytest.mark.parametrize(
        "alias",
        [
            "titan",
            "dp1000",
            "milkv-titan",
            "milkv/titan",
            "milk-v/titan",
            "ultrarisc-titan",
            "ultrarisc/titan",
        ],
    )
    def test_resolve_manifest_all_7_titan_aliases(self, alias: str) -> None:
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/flash.sh"
_rvdk_flash_resolve_manifest "{alias}"
"""
        proc = _run_bash(script)
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == str(REPO_ROOT / "src" / "boards" / "milkv" / "titan" / "media.json")

    def test_macos_nvme_enclosure_interlocks_4kn_ceiling_and_root_guard(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)

        def write_diskutil(target_info: str, root_info: str = "") -> None:
            _write_exe(
                bin_dir / "diskutil",
                f"""#!/usr/bin/env bash
case "${{1:-}}" in
    info)
        if [[ "${{2:-}}" == "/" ]]; then
            cat <<'EOF'
{root_info}
EOF
        else
            cat <<'EOF'
{target_info}
EOF
        fi
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
""",
            )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        root_disk0 = """   Device Identifier:         disk3s1s1
   Part of Whole:             disk3
   Mount Point:               /
   APFS Physical Store:       disk0s2"""

        # 1. External USB-NVMe enclosure (Fixed, 512B LBA, 1 TB) passes titan nvme --dry-run (via thin wrapper too)
        enclosure_1tb = """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       Samsung SSD 990 PRO 1TB
   Protocol:                  USB
   Device Location:           External
   Removable Media:           Fixed
   Virtual:                   No
   Content (IOContent):       GUID_partition_scheme
   Device Block Size:         512 Bytes
   Disk Size:                 1.0 TB (1000204886016 Bytes)"""
        write_diskutil(enclosure_1tb, root_disk0)

        ok_dry = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-nvme.sh" 4 --dry-run',
            env=env,
        )
        assert ok_dry.returncode == 0, ok_dry.stderr
        assert "[DRY-RUN] Safety interlocks passed for milkv/titan (nvme)" in ok_dry.stdout
        assert "sector=512B" in ok_dry.stdout
        assert "multipart=3x7z" in ok_dry.stdout
        assert "gpt_fixup=true" in ok_dry.stdout

        # vf2 sd must STILL reject Fixed media
        vf2_reject = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main vf2 sd 4 --dry-run',
            env=env,
        )
        assert vf2_reject.returncode != 0
        assert "requires External, non-Virtual, Removable media" in vf2_reject.stderr

        # 2. 4Kn (4096B logical sector) NVMe fails closed with nvme format guidance
        enclosure_4kn = enclosure_1tb.replace("Device Block Size:         512 Bytes", "Device Block Size:         4096 Bytes")
        write_diskutil(enclosure_4kn, root_disk0)
        fail_4kn = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 --dry-run',
            env=env,
        )
        assert fail_4kn.returncode != 0
        assert "4096-byte logical sectors (4Kn)" in fail_4kn.stderr
        assert "nvme format" in fail_4kn.stderr

        # 3. 4 TB NVMe exceeds max_safe_gib (2048 GiB) unless --force is passed
        enclosure_4tb = enclosure_1tb.replace(
            "Disk Size:                 1.0 TB (1000204886016 Bytes)",
            "Disk Size:                 4.0 TB (4000787030016 Bytes)",
        )
        write_diskutil(enclosure_4tb, root_disk0)
        fail_4tb = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 --dry-run',
            env=env,
        )
        assert fail_4tb.returncode != 0
        assert "exceeds 2048 GiB" in fail_4tb.stderr

        ok_4tb_force = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 --dry-run --force',
            env=env,
        )
        assert ok_4tb_force.returncode == 0, ok_4tb_force.stderr

        # 4. Active macOS root physical store on external disk4 is blocked
        root_on_disk4 = """   Device Identifier:         disk5s1s1
   Part of Whole:             disk5
   Mount Point:               /
   APFS Physical Store:       disk4s2"""
        write_diskutil(enclosure_1tb, root_on_disk4)
        fail_root = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 --dry-run',
            env=env,
        )
        assert fail_root.returncode != 0
        assert "backs the active macOS root volume" in fail_root.stderr

        # 5. APFS / Synthesized container rejected even if External
        apfs_ext = enclosure_1tb.replace(
            "Content (IOContent):       GUID_partition_scheme",
            "Content (IOContent):       Apple_APFS",
        )
        write_diskutil(apfs_ext, root_disk0)
        fail_apfs = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 --dry-run',
            env=env,
        )
        assert fail_apfs.returncode != 0
        assert "APFS/synthesized" in fail_apfs.stderr

    def test_linux_direct_pcie_nvme_and_4kn_interlock(self, tmp_path: Path) -> None:
        dev_dir = tmp_path / "dev"
        dev_dir.mkdir()
        nvme_dev = dev_dir / "nvme1n1"
        nvme_dev.write_text("", encoding="utf-8")

        rvdk_ci = _load_rvdk_ci()
        flash_rendered = rvdk_ci.render_standalone_script(
            (REPO_ROOT / "src" / "lib" / "flash.sh").read_text(encoding="utf-8"),
            REPO_ROOT,
        )
        patched_flash = tmp_path / "flash_standalone.sh"
        patched_flash.write_text(
            flash_rendered.replace('[[ ! -b "$block_dev" ]]', '[[ ! -e "$block_dev" ]]', 1),
            encoding="utf-8",
        )

        bin_dir = tmp_path / "bin"
        _make_linux_uname_shim(bin_dir)
        log_sec_file = tmp_path / "log_sec"
        log_sec_file.write_text("512", encoding="utf-8")

        _write_exe(bin_dir / "findmnt", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "lsblk",
            f"""#!/usr/bin/env bash
case "$*" in
    *"-dn -o TYPE"*) printf 'disk\n' ;;
    *"-dn -o RM"*) printf '0\n' ;;
    *"-dn -o HOTPLUG"*) printf '0\n' ;;
    *"-dn -o TRAN"*) printf 'nvme\n' ;;
    *"-b -dn -o SIZE"*) printf '512110190592\n' ;;
    *"-dn -o LOG-SEC"*) cat "{log_sec_file}"; printf '\n' ;;
    *"-dn -o VENDOR,MODEL,SIZE"*) printf 'Samsung 980 PRO 512G\n' ;;
esac
exit 0
""",
        )

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_BOARDS_DIR": str(REPO_ROOT / "src" / "boards"),
        }

        # Direct PCIe NVMe without --allow-non-removable fails with clear PCIe NVMe hint
        fail_direct = _run_bash(
            f'set -Eeuo pipefail; source "{patched_flash}"; rvdk_flash_main titan nvme "{nvme_dev}" --dry-run',
            env=env,
        )
        assert fail_direct.returncode != 0
        assert "direct PCIe NVMe disk" in fail_direct.stderr
        assert "--allow-non-removable" in fail_direct.stderr

        # With --allow-non-removable and 512B LBA, passes --dry-run
        ok_direct = _run_bash(
            f'set -Eeuo pipefail; source "{patched_flash}"; rvdk_flash_main titan nvme "{nvme_dev}" --allow-non-removable --dry-run',
            env=env,
        )
        assert ok_direct.returncode == 0, ok_direct.stderr
        assert "[DRY-RUN] Safety interlocks passed for milkv/titan (nvme)" in ok_direct.stdout
        assert "sector=512B" in ok_direct.stdout

        # 4Kn (LOG-SEC=4096) rejected even with --allow-non-removable
        log_sec_file.write_text("4096", encoding="utf-8")
        fail_4kn = _run_bash(
            f'set -Eeuo pipefail; source "{patched_flash}"; rvdk_flash_main titan nvme "{nvme_dev}" --allow-non-removable --dry-run',
            env=env,
        )
        assert fail_4kn.returncode != 0
        assert "4096-byte logical sectors (4Kn)" in fail_4kn.stderr

    def test_multipart_7z_download_md5_stage_reuse_and_purge(self, tmp_path: Path) -> None:
        img_name = "ubuntu-24.04-titan-test.img"
        img_src = tmp_path / img_name
        img_bytes = _build_synthetic_gpt_image(img_src, total_sectors=4096)  # 2 MiB
        img_md5 = hashlib.md5(img_bytes).hexdigest()

        part1_bytes = b"7z-part-one-payload"
        part2_bytes = b"7z-part-two-payload"
        part1_sha = hashlib.sha256(part1_bytes).hexdigest()
        part2_sha = hashlib.sha256(part2_bytes).hexdigest()

        src_store = tmp_path / "remote_store"
        src_store.mkdir()
        (src_store / f"{img_name}.7z.001").write_bytes(part1_bytes)
        (src_store / f"{img_name}.7z.002").write_bytes(part2_bytes)

        boards_dir = tmp_path / "boards"
        titan_dir = boards_dir / "milkv" / "titan"
        titan_dir.mkdir(parents=True)
        (titan_dir / "flash-nvme.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        manifest = {
            "schema_version": 1,
            "board": "milkv/titan",
            "tag": "titan",
            "name": "Milk-V Titan (DP1000)",
            "soc": "ultrarisc/dp1000",
            "default_os": "ubuntu-24.04",
            "media": {
                "nvme": {
                    "mode": "raw",
                    "script": "flash-nvme.sh",
                    "image": img_name,
                    "extracted_md5": img_md5,
                    "parts": [
                        {
                            "name": f"{img_name}.7z.001",
                            "url": f"https://example.invalid/{img_name}.7z.001",
                            "sha256": part1_sha,
                        },
                        {
                            "name": f"{img_name}.7z.002",
                            "url": f"https://example.invalid/{img_name}.7z.002",
                            "sha256": part2_sha,
                        },
                    ],
                    "root_part": "auto",
                    "require_512b_sector": True,
                    "gpt_fixup": False,
                    "min_size_gib": 32,
                    "max_safe_gib": 2048,
                    "min_image_mib": 1,
                }
            },
            "quirks": [],
        }
        (titan_dir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")

        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       NVMe Enclosure
   Protocol:                  USB
   Device Location:           External
   Removable Media:           Fixed
   Virtual:                   No
   Content (IOContent):       GUID_partition_scheme
   Device Block Size:         512 Bytes
   Disk Size:                 256.0 GB (256060514304 Bytes)""",
        )

        sevenz_log = tmp_path / "7zz.log"
        dd_log = tmp_path / "dd.log"
        corrupt_7z_flag = tmp_path / "corrupt_7z"
        _write_exe(
            bin_dir / "curl",
            f"""#!/usr/bin/env bash
out=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
name="$(basename "$url")"
cp "{src_store}/${{name}}" "$out"
""",
        )
        _write_exe(
            bin_dir / "7zz",
            f"""#!/usr/bin/env bash
printf '%s\n' "$*" >> "{sevenz_log}"
out_dir=""
for arg in "$@"; do
    case "$arg" in
        -o*) out_dir="${{arg#-o}}" ;;
    esac
done
if [[ -f "{corrupt_7z_flag}" ]]; then
    printf 'corrupted-image-data' > "${{out_dir}}/{img_name}"
else
    cp "{img_src}" "${{out_dir}}/{img_name}"
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
printf '%s\n' "$*" >> "{dd_log}"
exit 0
""",
        )
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "brew", "#!/usr/bin/env bash\nexit 1\n")
        _write_exe(
            bin_dir / "sudo",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "-v" ]]; then exit 0; fi
exec "$@"
""",
        )

        cache_dir = tmp_path / "cache"
        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_BOARDS_DIR": str(boards_dir),
            "RVDK_CACHE_DIR": str(cache_dir),
            "RVDK_NO_PROGBAR": "1",
        }

        # 1. Corrupt extraction fails closed on extracted_md5 and leaves no staged image
        corrupt_7z_flag.write_text("1", encoding="utf-8")
        fail_md5 = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 -y',
            env=env,
        )
        assert fail_md5.returncode != 0
        assert "MD5 MISMATCH" in fail_md5.stderr
        assert not (cache_dir / "titan-nvme-stage" / img_name).exists()
        assert not dd_log.exists()

        # 2. Clean extraction verifies per-part SHA-256 + extracted_md5 + writes via dd
        corrupt_7z_flag.unlink()
        sevenz_log.unlink()
        ok_first = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 -y',
            env=env,
        )
        assert ok_first.returncode == 0, ok_first.stderr
        assert f"Verified MD5       : {img_md5}" in ok_first.stdout
        assert len(sevenz_log.read_text(encoding="utf-8").splitlines()) == 1
        assert f"if={cache_dir}/titan-nvme-stage/{img_name} of=/dev/rdisk4" in dd_log.read_text(encoding="utf-8")

        # 3. Second run reuses verified staged image without re-invoking 7zz
        ok_second = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan nvme 4 -y',
            env=env,
        )
        assert ok_second.returncode == 0, ok_second.stderr
        assert "Reusing verified extracted image" in ok_second.stdout
        assert len(sevenz_log.read_text(encoding="utf-8").splitlines()) == 1

        # 4. Purge --target titan removes all split volumes, stage dir, and sidecars while keeping unrelated files
        unrelated = cache_dir / "unrelated-board.img.zst"
        unrelated.write_bytes(b"keep-me")
        purge_run = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_purge_cached_images --target titan',
            env=env,
        )
        assert purge_run.returncode == 0, purge_run.stderr
        assert not (cache_dir / f"{img_name}.7z.001").exists()
        assert not (cache_dir / f"{img_name}.7z.002").exists()
        assert not (cache_dir / "titan-nvme-stage").exists()
        assert not (cache_dir / "titan-nvme-stage.rvdk-stage.sha256").exists()
        assert unrelated.is_file()

    def test_gpt_preflight_validation_and_backup_relocation_idempotency(self, tmp_path: Path) -> None:
        import struct
        import zlib

        # 1. Verify GPT preflight check passes on valid GPT, rejects non-GPT & corrupt CRC
        valid_img = tmp_path / "valid_gpt.img"
        img_bytes = _build_synthetic_gpt_image(valid_img, total_sectors=4096)

        bad_non_gpt = tmp_path / "non_gpt.img"
        bad_non_gpt.write_bytes(b"\x00" * (4096 * 512))

        bad_crc = tmp_path / "bad_crc.img"
        corrupted = bytearray(img_bytes)
        corrupted[512 + 16] ^= 0xFF
        bad_crc.write_bytes(bytes(corrupted))

        ok_chk = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_flash_verify_gpt_image "{valid_img}"'
        )
        assert ok_chk.returncode == 0, ok_chk.stderr
        assert "Verified GPT image" in ok_chk.stdout

        fail_non = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_flash_verify_gpt_image "{bad_non_gpt}"'
        )
        assert fail_non.returncode != 0
        assert "valid UEFI/GPT header" in fail_non.stderr

        fail_crc = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_flash_verify_gpt_image "{bad_crc}"'
        )
        assert fail_crc.returncode != 0
        assert "valid UEFI/GPT header" in fail_crc.stderr

        # 2. Simulate streaming a 2 MiB (4096-sector) GPT image onto an 8 MiB (16384-sector) NVMe target
        target_sectors = 16384
        target_bytes = target_sectors * 512
        fake_disk = tmp_path / "fake_nvme.bin"
        fake_disk.write_bytes(img_bytes + (b"\x00" * (target_bytes - len(img_bytes))))

        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(bin_dir, "")
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        # First fixup relocates backup GPT + partition array to true tail (LBA 16383)
        fix1 = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_flash_fixup_gpt_backup "Darwin" "{fake_disk}" "{fake_disk}" "{target_bytes}"',
            env=env,
        )
        assert fix1.returncode == 0, fix1.stderr
        assert f"Relocated backup GPT: {fake_disk} (backup LBA {target_sectors - 1}," in fix1.stdout

        # Validate both Primary & Relocated Backup GPT headers + CRC32s directly from disk bytes
        disk_data = fake_disk.read_bytes()
        pri = disk_data[512:1024]
        bak = disk_data[(target_sectors - 1) * 512 : target_sectors * 512]
        assert pri[0:8] == b"EFI PART"
        assert bak[0:8] == b"EFI PART"

        pri_fields = struct.unpack_from("<8sIIIIQQQQ16sQIII", pri, 0)
        bak_fields = struct.unpack_from("<8sIIIIQQQQ16sQIII", bak, 0)
        hdr_size = pri_fields[2]
        expected_bak_lba = target_sectors - 1
        expected_bak_part_lba = expected_bak_lba - 32
        expected_last_usable = expected_bak_part_lba - 1

        assert pri_fields[5] == 1  # Primary MyLBA
        assert pri_fields[6] == expected_bak_lba  # Primary AlternateLBA
        assert pri_fields[8] == expected_last_usable  # Primary LastUsableLBA
        assert (zlib.crc32(pri[:16] + b"\x00\x00\x00\x00" + pri[20:hdr_size]) & 0xFFFFFFFF) == pri_fields[3]

        assert bak_fields[5] == expected_bak_lba  # Backup MyLBA
        assert bak_fields[6] == 1  # Backup AlternateLBA
        assert bak_fields[8] == expected_last_usable  # Backup LastUsableLBA
        assert bak_fields[10] == expected_bak_part_lba  # Backup PartitionEntryLBA
        assert (zlib.crc32(bak[:16] + b"\x00\x00\x00\x00" + bak[20:hdr_size]) & 0xFFFFFFFF) == bak_fields[3]

        # Relocated backup partition array matches primary partition array byte-for-byte
        pri_parts = disk_data[2 * 512 : 34 * 512]
        bak_parts = disk_data[expected_bak_part_lba * 512 : expected_bak_lba * 512]
        assert bak_parts == pri_parts
        assert (zlib.crc32(bak_parts) & 0xFFFFFFFF) == bak_fields[13]

        # Second invocation is strictly idempotent ([SKIP])
        fix2 = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_flash_fixup_gpt_backup "Darwin" "{fake_disk}" "{fake_disk}" "{target_bytes}"',
            env=env,
        )
        assert fix2.returncode == 0, fix2.stderr
        assert "[SKIP]" in fix2.stdout
        assert "already aligned to tail" in fix2.stdout

    def test_titan_usb_medium_strict_removable_and_image_exceeds_disk_guard(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)

        usb_removable = """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk Ultra USB 3.0
   Protocol:                  USB
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Content (IOContent):       GUID_partition_scheme
   Device Block Size:         512 Bytes
   Disk Size:                 31.0 GB (31000000000 Bytes)"""
        _make_diskutil_shim(bin_dir, usb_removable)

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        # 1. Bootable USB-A thin wrapper passes --dry-run on a nominal 32 GB (31.0 GB / ~28.8 GiB) USB stick
        ok_usb = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --dry-run',
            env=env,
        )
        assert ok_usb.returncode == 0, ok_usb.stderr
        assert "[DRY-RUN] Safety interlocks passed for milkv/titan (usb)" in ok_usb.stdout
        assert "multipart=3x7z" in ok_usb.stdout

        # 2. titan usb keeps strict Removable requirement (rejects Fixed unless --allow-non-removable)
        _make_diskutil_shim(bin_dir, usb_removable.replace("Removable Media:           Removable", "Removable Media:           Fixed"))
        fail_fixed = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --dry-run',
            env=env,
        )
        assert fail_fixed.returncode != 0
        assert "requires External, non-Virtual, Removable media" in fail_fixed.stderr

        # 3. Uncompressed raw .img larger than target disk capacity fails closed before dd
        tiny_usb = usb_removable.replace(
            "Disk Size:                 31.0 GB (31000000000 Bytes)",
            "Disk Size:                 17.2 GB (17200000000 Bytes)",
        )
        _make_diskutil_shim(bin_dir, tiny_usb)
        oversized_img = tmp_path / "oversized.img"
        with oversized_img.open("wb") as fh:
            fh.seek(18_000_000_000 - 1)
            fh.write(b"\x00")

        boards_dir = tmp_path / "boards"
        titan_dir = boards_dir / "milkv" / "titan"
        titan_dir.mkdir(parents=True)
        (titan_dir / "flash-usb.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        manifest = {
            "schema_version": 1,
            "board": "milkv/titan",
            "tag": "titan",
            "name": "Milk-V Titan (DP1000)",
            "soc": "ultrarisc/dp1000",
            "default_os": "ubuntu-24.04",
            "media": {
                "usb": {
                    "mode": "raw",
                    "script": "flash-usb.sh",
                    "image": "dummy.img",
                    "sha256": "a" * 64,
                    "min_size_gib": 16,
                    "max_safe_gib": 256,
                    "min_image_mib": 1,
                    "gpt_fixup": False,
                }
            },
            "quirks": [],
        }
        (titan_dir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")

        fail_oversize = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; rvdk_flash_main titan usb 4 --image "{oversized_img}" -y',
            env={**env, "RVDK_BOARDS_DIR": str(boards_dir)},
        )
        assert fail_oversize.returncode != 0
        assert "exceeds target /dev/disk4 capacity" in fail_oversize.stderr

    def test_ssh_key_resolution_validation_dry_run_and_debugfs_preflight(self, tmp_path: Path) -> None:
        fake_home = tmp_path / "home"
        ssh_dir = fake_home / ".ssh"
        ssh_dir.mkdir(parents=True)
        pub_key = ssh_dir / "id_ed25519.pub"
        pub_key.write_text(
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestKeyPayloadForRvdkFlasher1234567890 tester@host\n",
            encoding="utf-8",
        )
        priv_key = ssh_dir / "id_ed25519"
        priv_key.write_text(
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAA=\n-----END OPENSSH PRIVATE KEY-----\n",
            encoding="utf-8",
        )
        bad_key = tmp_path / "garbage.pub"
        bad_key.write_text("not-an-ssh-key\n", encoding="utf-8")

        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(
            bin_dir,
            """   Device Identifier:         disk4
   Device Node:               /dev/disk4
   Device / Media Name:       SanDisk Ultra USB 3.0
   Protocol:                  USB
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Content (IOContent):       GUID_partition_scheme
   Device Block Size:         512 Bytes
   Disk Size:                 31.0 GB (31000000000 Bytes)""",
        )
        _write_exe(bin_dir / "debugfs", "#!/usr/bin/env bash\nexit 0\n")

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": str(fake_home)}

        # 1a. _rvdk_resolve_ssh_pubkey "auto" picks id_ed25519.pub inside the target home
        auto_res = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; _rvdk_resolve_ssh_pubkey "auto" "{fake_home}"',
            env=env,
        )
        assert auto_res.returncode == 0, auto_res.stderr
        assert auto_res.stdout.strip() == str(pub_key)

        # 1b. Explicit --ssh-key succeeds in --dry-run via thin wrapper
        ok_auto = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --ssh-key "{pub_key}" --dry-run',
            env=env,
        )
        assert ok_auto.returncode == 0, ok_auto.stderr
        assert f"ssh_key={pub_key}" in ok_auto.stdout

        # 2. Private key file is rejected fail-closed
        fail_priv = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --ssh-key "{priv_key}" --dry-run',
            env=env,
        )
        assert fail_priv.returncode != 0
        assert "PRIVATE key" in fail_priv.stderr or "Invalid SSH public key" in fail_priv.stderr

        # 3. Garbage key file is rejected
        fail_bad = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --ssh-key "{bad_key}" --dry-run',
            env=env,
        )
        assert fail_bad.returncode != 0
        assert "Invalid SSH public key" in fail_bad.stderr

        # 4. Invalid --ssh-user is rejected
        fail_user = _run_bash(
            f'bash "{REPO_ROOT}/src/boards/milkv/titan/flash-usb.sh" 4 --ssh-key auto --ssh-user "bad/user" --dry-run',
            env=env,
        )
        assert fail_user.returncode != 0
        assert "Invalid --ssh-user" in fail_user.stderr

    def test_seed_ext4_ssh_access_real_ext4_image_clears_shadow_expiry_and_is_idempotent(
        self, tmp_path: Path
    ) -> None:
        e2fs_dirs = [
            Path("/opt/homebrew/opt/e2fsprogs/sbin"),
            Path("/usr/local/opt/e2fsprogs/sbin"),
            Path("/sbin"),
            Path("/usr/sbin"),
        ]
        mke2fs_bin = None
        debugfs_bin = None
        e2fsck_bin = None
        for d in e2fs_dirs:
            if (d / "mke2fs").is_file() and (d / "debugfs").is_file() and (d / "e2fsck").is_file():
                mke2fs_bin = str(d / "mke2fs")
                debugfs_bin = str(d / "debugfs")
                e2fsck_bin = str(d / "e2fsck")
                break
        if not (mke2fs_bin and debugfs_bin and e2fsck_bin):
            pytest.skip("e2fsprogs (mke2fs/debugfs/e2fsck) not installed on host")

        ext4_img = tmp_path / "rootfs.ext4"
        ext4_img.write_bytes(b"\x00" * (8 * 1024 * 1024))
        subprocess.run([mke2fs_bin, "-t", "ext4", "-q", "-F", str(ext4_img)], check=True)

        # Populate realistic Ubuntu 24.04 /etc/passwd, /etc/shadow (ubuntu expired: sp_lstchg=0), /etc/ssh/sshd_config.d
        passwd_src = tmp_path / "passwd"
        passwd_src.write_text(
            "root:x:0:0:root:/root:/bin/bash\n"
            "ubuntu:x:1000:1000:Ubuntu:/home/ubuntu:/bin/bash\n",
            encoding="utf-8",
        )
        shadow_src = tmp_path / "shadow"
        shadow_src.write_text(
            "root:*:19800:0:99999:7:::\n"
            "ubuntu:$y$j9T$fakehashvalue$abcdef:0:0:99999:7:::\n",
            encoding="utf-8",
        )
        init_cmds = tmp_path / "init_cmds"
        init_cmds.write_text(
            f"mkdir /etc\n"
            f"mkdir /etc/ssh\n"
            f"mkdir /etc/ssh/sshd_config.d\n"
            f"mkdir /home\n"
            f"mkdir /home/ubuntu\n"
            f"sif /home/ubuntu uid 1000\n"
            f"sif /home/ubuntu gid 1000\n"
            f"sif /home/ubuntu mode 040755\n"
            f"write {passwd_src} /etc/passwd\n"
            f"write {shadow_src} /etc/shadow\n"
            f"sif /etc/shadow uid 0\n"
            f"sif /etc/shadow gid 42\n"
            f"sif /etc/shadow mode 0100640\n",
            encoding="utf-8",
        )
        subprocess.run([debugfs_bin, "-w", "-f", str(init_cmds), str(ext4_img)], check=True)

        pub_key_line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestKeyPayloadForRvdkFlasher1234567890 tester@host"
        pub_key_file = tmp_path / "id_ed25519.pub"
        pub_key_file.write_text(pub_key_line + "\n", encoding="utf-8")

        # 1. First run seeds ubuntu authorized_keys, clears sp_lstchg=0, writes key-only sshd drop-in
        run1 = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_seed_ext4_ssh_access "{debugfs_bin}" "{ext4_img}" "{pub_key_file}" ""'
        )
        assert run1.returncode == 0, run1.stderr
        assert "Pre-seeded SSH access: ubuntu@" in run1.stdout
        assert "authorized_keys" in run1.stdout
        assert "shadow-expiry-cleared" in run1.stdout
        assert "sshd-keyonly" in run1.stdout

        def dbg_cat(remote_path: str) -> str:
            r = subprocess.run([debugfs_bin, "-R", f"cat {remote_path}", str(ext4_img)], capture_output=True, text=True, check=True)
            return r.stdout

        def dbg_stat(remote_path: str) -> str:
            r = subprocess.run([debugfs_bin, "-R", f"stat {remote_path}", str(ext4_img)], capture_output=True, text=True, check=True)
            return r.stdout

        # Verify authorized_keys content, ownership, and 0600/0700 permissions
        ak_out = dbg_cat("/home/ubuntu/.ssh/authorized_keys")
        assert ak_out.strip().splitlines() == [pub_key_line]
        st_dir = dbg_stat("/home/ubuntu/.ssh")
        assert "Mode:  0700" in st_dir and "User:  1000" in st_dir and "Group:  1000" in st_dir
        st_ak = dbg_stat("/home/ubuntu/.ssh/authorized_keys")
        assert "Mode:  0600" in st_ak and "User:  1000" in st_ak and "Group:  1000" in st_ak

        # Verify /etc/shadow expiry cleared for ubuntu, hash & root untouched, 0:42 & 0640 preserved
        sh_lines = dbg_cat("/etc/shadow").strip().splitlines()
        assert sh_lines[0] == "root:*:19800:0:99999:7:::"
        ub_parts = sh_lines[1].split(":")
        assert ub_parts[0] == "ubuntu"
        assert ub_parts[1] == "$y$j9T$fakehashvalue$abcdef"
        assert ub_parts[2].isdigit() and int(ub_parts[2]) >= 20000
        st_sh = dbg_stat("/etc/shadow")
        assert "Mode:  0640" in st_sh and "User:     0" in st_sh and "Group:    42" in st_sh

        # Verify key-only sshd drop-in (no PermitRootLogin for non-root user)
        sshd_out = dbg_cat("/etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf")
        assert "PubkeyAuthentication yes" in sshd_out
        assert "PasswordAuthentication no" in sshd_out
        assert "KbdInteractiveAuthentication no" in sshd_out
        assert "PermitRootLogin" not in sshd_out
        assert "Mode:  0644" in dbg_stat("/etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf")

        # 2. Idempotent second run does not duplicate key and does not report shadow-expiry-cleared again
        run2 = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_seed_ext4_ssh_access "{debugfs_bin}" "{ext4_img}" "{pub_key_file}" ""'
        )
        assert run2.returncode == 0, run2.stderr
        assert "shadow-expiry-cleared" not in run2.stdout
        assert dbg_cat("/home/ubuntu/.ssh/authorized_keys").strip().splitlines() == [pub_key_line]

        # 3. Explicit --ssh-user root targets /root/.ssh and enables PermitRootLogin prohibit-password
        run_root = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_seed_ext4_ssh_access "{debugfs_bin}" "{ext4_img}" "{pub_key_file}" "root"'
        )
        assert run_root.returncode == 0, run_root.stderr
        assert dbg_cat("/root/.ssh/authorized_keys").strip().splitlines() == [pub_key_line]
        assert "PermitRootLogin prohibit-password" in dbg_cat("/etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf")

        # 4. Filesystem integrity check passes cleanly
        ck = subprocess.run([e2fsck_bin, "-fn", str(ext4_img)], capture_output=True, text=True, check=False)
        assert ck.returncode == 0, ck.stdout + ck.stderr

    def test_seed_ext4_ssh_access_cloud_init_unbooted_titan_image_layout(self, tmp_path: Path) -> None:
        e2fs_dirs = [
            Path("/opt/homebrew/opt/e2fsprogs/sbin"),
            Path("/usr/local/opt/e2fsprogs/sbin"),
            Path("/sbin"),
            Path("/usr/sbin"),
        ]
        mke2fs_bin = debugfs_bin = e2fsck_bin = None
        for d in e2fs_dirs:
            if (d / "mke2fs").is_file() and (d / "debugfs").is_file() and (d / "e2fsck").is_file():
                mke2fs_bin = str(d / "mke2fs")
                debugfs_bin = str(d / "debugfs")
                e2fsck_bin = str(d / "e2fsck")
                break
        if not (mke2fs_bin and debugfs_bin and e2fsck_bin):
            pytest.skip("e2fsprogs (mke2fs/debugfs/e2fsck) not installed on host")

        ext4_img = tmp_path / "titan_unbooted.ext4"
        ext4_img.write_bytes(b"\x00" * (8 * 1024 * 1024))
        subprocess.run([mke2fs_bin, "-t", "ext4", "-q", "-F", str(ext4_img)], check=True)

        # Unbooted Titan Ubuntu 24.04 image: only root in /etc/passwd, ubuntu created by cloud-init
        passwd_src = tmp_path / "passwd"
        passwd_src.write_text("root:x:0:0:root:/root:/bin/bash\n", encoding="utf-8")
        shadow_src = tmp_path / "shadow"
        shadow_src.write_text("root:*:20609:0:99999:7:::\n", encoding="utf-8")
        cloud_cfg_src = tmp_path / "cloud.cfg"
        cloud_cfg_src.write_text(
            "system_info:\n  distro: ubuntu\n  default_user:\n    name: ubuntu\n",
            encoding="utf-8",
        )
        init_cmds = tmp_path / "init_cmds"
        init_cmds.write_text(
            f"mkdir /etc\n"
            f"mkdir /etc/ssh\n"
            f"mkdir /etc/ssh/sshd_config.d\n"
            f"mkdir /etc/cloud\n"
            f"mkdir /etc/cloud/cloud.cfg.d\n"
            f"mkdir /etc/systemd\n"
            f"mkdir /etc/systemd/system\n"
            f"mkdir /root\n"
            f"write {passwd_src} /etc/passwd\n"
            f"write {shadow_src} /etc/shadow\n"
            f"write {cloud_cfg_src} /etc/cloud/cloud.cfg\n",
            encoding="utf-8",
        )
        subprocess.run([debugfs_bin, "-w", "-f", str(init_cmds), str(ext4_img)], check=True)

        pub_key_line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestKeyPayloadForRvdkFlasher1234567890 tester@host"
        pub_key_file = tmp_path / "id_ed25519.pub"
        pub_key_file.write_text(pub_key_line + "\n", encoding="utf-8")

        run = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_seed_ext4_ssh_access "{debugfs_bin}" "{ext4_img}" "{pub_key_file}" ""'
        )
        assert run.returncode == 0, run.stderr
        assert "cloud-init-ssh" in run.stdout
        assert "cloud-init-unexpire" in run.stdout

        def dbg_cat(remote_path: str) -> str:
            return subprocess.run(
                [debugfs_bin, "-R", f"cat {remote_path}", str(ext4_img)],
                capture_output=True,
                text=True,
                check=True,
            ).stdout

        # 1. cloud-init config injects key into default user (ubuntu)
        ci_cfg = dbg_cat("/etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg")
        assert "#cloud-config" in ci_cfg
        assert pub_key_line in ci_cfg
        assert "expire: false" in ci_cfg

        # 2. systemd drop-in clears CIDATA chpasswd forced-expiry right after cloud-config.service
        #    (where set-passwords runs), with zero systemd % or $ expansion hazards, on both
        #    normal completion (ExecStartPost) and degraded failure (ExecStopPost).
        dropin = dbg_cat("/etc/systemd/system/cloud-config.service.d/99-rvdk-ssh-unexpire.conf")
        assert "ExecStartPost=" in dropin
        assert "ExecStopPost=" in dropin
        assert "%" not in dropin, f"Unescaped systemd specifier in drop-in:\n{dropin}"
        assert "$" not in dropin, f"Unescaped systemd env var in drop-in:\n{dropin}"
        assert re.search(r'chage -d [2-9][0-9]{4} "ubuntu"', dropin), dropin
        assert "rm -f /etc/systemd/system/cloud-config.service.d/99-rvdk-ssh-unexpire.conf" in dropin

        # Execute the parsed ExecStartPost command under a real systemd specifier/env expander
        # to verify it clears sp_lstchg=0 after cloud-config.service and self-cleans.
        mock_root = tmp_path / "sysroot"
        mock_dropin = mock_root / "etc/systemd/system/cloud-config.service.d/99-rvdk-ssh-unexpire.conf"
        mock_dropin.parent.mkdir(parents=True)
        mock_dropin.write_text(dropin, encoding="utf-8")
        lstchg_file = tmp_path / "lstchg"
        lstchg_file.write_text("0", encoding="utf-8")
        mock_bin = tmp_path / "mock_bin"
        mock_bin.mkdir()
        _write_exe(mock_bin / "id", '#!/bin/sh\n[ "$1" = "ubuntu" ] && exit 0; exit 1\n')
        _write_exe(
            mock_bin / "chage",
            f'#!/bin/sh\n'
            f'if [ "$1" = "-d" ] && printf "%s" "$2" | grep -Eq "^[0-9]+$" && [ "$3" = "ubuntu" ]; then\n'
            f'  printf "%s" "$2" > "{lstchg_file}"\n'
            f'  exit 0\n'
            f'fi\n'
            f'exit 1\n',
        )
        exec_post_line = next(ln for ln in dropin.splitlines() if ln.startswith("ExecStartPost="))
        exec_cmd = exec_post_line.split("=", 1)[1].strip().lstrip("-+@!:")
        argv = [
            a.replace("/etc/systemd/system", str(mock_root / "etc/systemd/system"))
            for a in shlex.split(exec_cmd)
        ]
        env = os.environ.copy()
        env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"
        res = subprocess.run(argv, env=env, capture_output=True, text=True, check=False)
        assert res.returncode == 0, res.stderr
        assert int(lstchg_file.read_text(encoding="utf-8")) >= 20000
        assert not mock_dropin.exists()

        # Verify ExecStopPost is a clean no-op after ExecStartPost has self-cleaned
        lstchg_file.write_text("21999", encoding="utf-8")
        exec_stop_line = next(ln for ln in dropin.splitlines() if ln.startswith("ExecStopPost="))
        stop_cmd = exec_stop_line.split("=", 1)[1].strip().lstrip("-+@!:")
        stop_argv = [
            a.replace("/etc/systemd/system", str(mock_root / "etc/systemd/system"))
            for a in shlex.split(stop_cmd)
        ]
        res_stop = subprocess.run(stop_argv, env=env, capture_output=True, text=True, check=False)
        assert res_stop.returncode == 0, res_stop.stderr
        assert lstchg_file.read_text(encoding="utf-8") == "21999"

        # 3. root authorized_keys + key-only sshd drop-in also present
        assert dbg_cat("/root/.ssh/authorized_keys").strip() == pub_key_line
        assert "PasswordAuthentication no" in dbg_cat("/etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf")

        # 4. Filesystem passes e2fsck -fn cleanly
        ck = subprocess.run([e2fsck_bin, "-fn", str(ext4_img)], capture_output=True, text=True, check=False)
        assert ck.returncode == 0, ck.stdout + ck.stderr

    def test_cloud_init_userdata_expire_patcher_and_nocloud_seed_and_postprocess_parity(
        self, tmp_path: Path
    ) -> None:
        # 1. Verify _rvdk_patch_cloud_init_userdata_expire handles all canonical Ubuntu user-data shapes
        cases = [
            (
                "flow_true",
                "#cloud-config\npassword: ubuntu\nchpasswd: { expire: True }\nssh_pwauth: True\n",
                "expire: false",
            ),
            (
                "block_true",
                "#cloud-config\nchpasswd:\n  expire: True\n  list: |\n    ubuntu:ubuntu\n",
                "  expire: false",
            ),
            (
                "block_omitted_expire",
                "#cloud-config\nchpasswd:\n  list: |\n    ubuntu:ubuntu\n",
                "  expire: false",
            ),
            (
                "password_only",
                "#cloud-config\npassword: ubuntu\nssh_pwauth: True\n",
                "chpasswd:\n  expire: false",
            ),
        ]
        for name, raw, expected in cases:
            src = tmp_path / f"{name}_in"
            dst = tmp_path / f"{name}_out"
            src.write_text(raw, encoding="utf-8")
            r = _run_bash(
                f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
                f'_rvdk_patch_cloud_init_userdata_expire "{src}" "{dst}"'
            )
            assert r.returncode == 0, f"{name}: rc={r.returncode} stderr={r.stderr}"
            patched = dst.read_text(encoding="utf-8")
            assert expected in patched, f"{name}: got:\n{patched}"
            assert not re.search(r"expire\s*:\s*(?:true|yes|on)\b", patched, re.IGNORECASE), patched

            # Second pass must be idempotent (rc=3)
            dst2 = tmp_path / f"{name}_out2"
            r2 = _run_bash(
                f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
                f'rc=0; _rvdk_patch_cloud_init_userdata_expire "{dst}" "{dst2}" || rc=$?; echo "rc=$rc"'
            )
            assert "rc=3" in r2.stdout, f"{name} idempotency failed: {r2.stdout} {r2.stderr}"

        # Unrelated expire key outside chpasswd must NOT be touched
        unrelated = tmp_path / "unrelated_in"
        unrelated_out = tmp_path / "unrelated_out"
        unrelated.write_text("#cloud-config\npackage_update: true\nother:\n  expire: true\n", encoding="utf-8")
        ru = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'rc=0; _rvdk_patch_cloud_init_userdata_expire "{unrelated}" "{unrelated_out}" || rc=$?; echo "rc=$rc"'
        )
        assert "rc=3" in ru.stdout, ru.stdout + ru.stderr

        # 2. Verify ext4-embedded NoCloud seed is patched during _rvdk_seed_ext4_ssh_access
        e2fs_dirs = [
            Path("/opt/homebrew/opt/e2fsprogs/sbin"),
            Path("/usr/local/opt/e2fsprogs/sbin"),
            Path("/sbin"),
            Path("/usr/sbin"),
        ]
        mke2fs_bin = debugfs_bin = e2fsck_bin = None
        for d in e2fs_dirs:
            if (d / "mke2fs").is_file() and (d / "debugfs").is_file() and (d / "e2fsck").is_file():
                mke2fs_bin = str(d / "mke2fs")
                debugfs_bin = str(d / "debugfs")
                e2fsck_bin = str(d / "e2fsck")
                break
        if mke2fs_bin and debugfs_bin and e2fsck_bin:
            ext4_img = tmp_path / "nocloud.ext4"
            ext4_img.write_bytes(b"\x00" * (8 * 1024 * 1024))
            subprocess.run([mke2fs_bin, "-t", "ext4", "-q", "-F", str(ext4_img)], check=True)
            passwd_src = tmp_path / "passwd"
            passwd_src.write_text("root:x:0:0:root:/root:/bin/bash\n", encoding="utf-8")
            ud_src = tmp_path / "user-data"
            ud_src.write_text(
                "#cloud-config\npassword: ubuntu\nchpasswd: { expire: True }\nssh_pwauth: True\n",
                encoding="utf-8",
            )
            init_cmds = tmp_path / "nc_cmds"
            init_cmds.write_text(
                f"mkdir /etc\n"
                f"mkdir /etc/cloud\n"
                f"mkdir /etc/cloud/cloud.cfg.d\n"
                f"mkdir /etc/systemd\n"
                f"mkdir /etc/systemd/system\n"
                f"mkdir /var\n"
                f"mkdir /var/lib\n"
                f"mkdir /var/lib/cloud\n"
                f"mkdir /var/lib/cloud/seed\n"
                f"mkdir /var/lib/cloud/seed/nocloud\n"
                f"mkdir /root\n"
                f"write {passwd_src} /etc/passwd\n"
                f"write {ud_src} /var/lib/cloud/seed/nocloud/user-data\n",
                encoding="utf-8",
            )
            subprocess.run([debugfs_bin, "-w", "-f", str(init_cmds), str(ext4_img)], check=True)
            pub = tmp_path / "id_ed25519.pub"
            pub.write_text(
                "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestKeyPayloadForRvdkFlasher1234567890 tester@host\n",
                encoding="utf-8",
            )
            run_nc = _run_bash(
                f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
                f'_rvdk_seed_ext4_ssh_access "{debugfs_bin}" "{ext4_img}" "{pub}" ""'
            )
            assert run_nc.returncode == 0, run_nc.stderr
            assert "nocloud-unexpire" in run_nc.stdout
            patched_ud = subprocess.run(
                [debugfs_bin, "-R", "cat /var/lib/cloud/seed/nocloud/user-data", str(ext4_img)],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
            assert "expire: false" in patched_ud
            ck = subprocess.run([e2fsck_bin, "-fn", str(ext4_img)], capture_output=True, text=True, check=False)
            assert ck.returncode == 0, ck.stdout + ck.stderr

        # 3. Verify _rvdk_seed_cidata_unexpire patches a FAT CIDATA partition on both Darwin and Linux
        for os_kind in ("Darwin", "Linux"):
            cidata_dir = tmp_path / f"cidata_{os_kind.lower()}"
            cidata_dir.mkdir()
            fake_part = cidata_dir / "part2"
            fake_part.write_bytes(b"fake")
            backing_dir = cidata_dir / "fat_backing"
            backing_dir.mkdir()
            backing_ud = backing_dir / "user-data"
            backing_ud.write_text(
                "#cloud-config\npassword: ubuntu\nchpasswd: { expire: True }\nssh_pwauth: True\n",
                encoding="utf-8",
            )
            mock_bin = cidata_dir / "bin"
            mock_bin.mkdir()
            _write_exe(mock_bin / "sudo", '#!/bin/sh\nexec "$@"\n')
            if os_kind == "Darwin":
                _write_exe(
                    mock_bin / "diskutil",
                    f'#!/bin/sh\n'
                    f'if [ "$1" = "info" ]; then\n'
                    f'  printf "   Volume Name:               CIDATA\\n"\n'
                    f'  printf "   File System Personality:   MS-DOS FAT32\\n"\n'
                    f'  printf "   Type (Bundle):             msdos\\n"\n'
                    f'elif [ "$1" = "unmount" ] && [ -d "$2" ] && [ -f "$2/user-data" ]; then\n'
                    f'  cp "$2/user-data" "{backing_ud}"\n'
                    f'  rm -f "$2/user-data"\n'
                    f'fi\n'
                    f'exit 0\n',
                )
                _write_exe(
                    mock_bin / "mount_msdos",
                    f'#!/bin/sh\n'
                    f'# mount_msdos -o nobrowse <part> <mnt>\n'
                    f'mnt="$4"\n'
                    f'cp "{backing_ud}" "$mnt/user-data"\n'
                    f'exit 0\n',
                )
                _write_exe(
                    mock_bin / "umount",
                    f'#!/bin/sh\n'
                    f'if [ -f "$1/user-data" ]; then cp "$1/user-data" "{backing_ud}"; rm -f "$1/user-data"; fi\n'
                    f'exit 0\n',
                )
            else:
                _write_exe(
                    mock_bin / "blkid",
                    '#!/bin/sh\n'
                    'case "$*" in\n'
                    '  *LABEL*) printf "CIDATA\\n" ;;\n'
                    '  *TYPE*)  printf "vfat\\n" ;;\n'
                    'esac\n'
                    'exit 0\n',
                )
                _write_exe(
                    mock_bin / "mount",
                    f'#!/bin/sh\n'
                    f'cp "{backing_ud}" "$2/user-data"\n'
                    f'exit 0\n',
                )
                _write_exe(
                    mock_bin / "umount",
                    f'#!/bin/sh\n'
                    f'if [ -f "$1/user-data" ]; then cp "$1/user-data" "{backing_ud}"; rm -f "$1/user-data"; fi\n'
                    f'exit 0\n',
                )

            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"
            rc_ci = _run_bash(
                f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
                f'_rvdk_seed_cidata_unexpire "{os_kind}" "{cidata_dir}/disk" "{fake_part}"',
                env=env,
            )
            assert rc_ci.returncode == 0, f"{os_kind}: {rc_ci.stdout} {rc_ci.stderr}"
            assert "Cleared CIDATA chpasswd forced-expiry" in rc_ci.stdout, rc_ci.stdout
            assert "expire: false" in backing_ud.read_text(encoding="utf-8")

        # 4. Verify _rvdk_flash_postprocess_raw invokes SSH + CIDATA seeding exactly once on BOTH Darwin and Linux
        flash_txt = (REPO_ROOT / "src/lib/flash.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(?ms)^_rvdk_flash_postprocess_raw\(\)\s*\{.*?^\}", flash_txt)
        assert m_fn is not None
        darwin_part, linux_part = m_fn.group(0).split("# Linux post-flash processing", 1)
        assert len(re.findall(r"_rvdk_seed_ext4_ssh_access\b", darwin_part)) == 1
        assert len(re.findall(r"_rvdk_seed_ext4_ssh_access\b", linux_part)) == 1
        assert len(re.findall(r"_rvdk_seed_cidata_unexpire\b", darwin_part)) == 1
        assert len(re.findall(r"_rvdk_seed_cidata_unexpire\b", linux_part)) == 1


class TestDarwinRawDeviceQuiesceAndRetry:
    def test_darwin_stream_raw_retries_resource_busy_and_fails_fast_on_io_error(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        diskutil_log = tmp_path / "diskutil.log"
        _make_diskutil_shim(bin_dir, "", call_log=diskutil_log)
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "sudo",
            '#!/usr/bin/env bash\nif [[ "${1:-}" == "-v" ]]; then exit 0; fi\nexec "$@"\n',
        )

        # 1. Transient Resource busy on attempts 1-2, succeeds on attempt 3
        dd_count_file = tmp_path / "dd_count"
        dd_count_file.write_text("0\n", encoding="utf-8")
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
c="$(cat "{dd_count_file}")"
c=$(( c + 1 ))
printf '%s\\n' "$c" > "{dd_count_file}"
if (( c < 3 )); then
    printf 'dd: /dev/rdisk5: Resource busy\\n' >&2
    exit 1
fi
exit 0
""",
        )
        img = tmp_path / "titan.img"
        img.write_bytes(b"\x00" * 4096)
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        ok_retry = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_flash_stream_raw "Darwin" "/dev/disk5" "/dev/rdisk5" "{img}" "4m" "of=/dev/rdisk5" "bs=4m" "status=progress"',
            env=env,
        )
        assert ok_retry.returncode == 0, ok_retry.stderr
        assert int(dd_count_file.read_text(encoding="utf-8").strip()) == 3
        assert "Resource busy" in ok_retry.stdout
        assert "unmountDisk force /dev/disk5" in diskutil_log.read_text(encoding="utf-8")

        # 2. Non-EBUSY I/O error fails fast on attempt 1 without retrying
        dd_io_count = tmp_path / "dd_io_count"
        dd_io_count.write_text("0\n", encoding="utf-8")
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
c="$(cat "{dd_io_count}")"
c=$(( c + 1 ))
printf '%s\\n' "$c" > "{dd_io_count}"
printf 'dd: /dev/rdisk5: Input/output error\\n' >&2
exit 1
""",
        )
        fail_io = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_flash_stream_raw "Darwin" "/dev/disk5" "/dev/rdisk5" "{img}" "4m" "of=/dev/rdisk5" "bs=4m" "status=progress"',
            env=env,
        )
        assert fail_io.returncode != 0
        assert int(dd_io_count.read_text(encoding="utf-8").strip()) == 1

        # 3. Persistent Resource busy exhausts retries and prints lsof hint
        dd_busy_count = tmp_path / "dd_busy_count"
        dd_busy_count.write_text("0\n", encoding="utf-8")
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
c="$(cat "{dd_busy_count}")"
c=$(( c + 1 ))
printf '%s\\n' "$c" > "{dd_busy_count}"
printf 'dd: /dev/rdisk5: Resource busy\\n' >&2
exit 1
""",
        )
        fail_busy = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_flash_stream_raw "Darwin" "/dev/disk5" "/dev/rdisk5" "{img}" "4m" "of=/dev/rdisk5" "bs=4m" "status=progress"',
            env=env,
        )
        assert fail_busy.returncode != 0
        assert int(dd_busy_count.read_text(encoding="utf-8").strip()) == 8
        assert "sudo lsof /dev/disk5* /dev/rdisk5*" in fail_busy.stderr

    def test_darwin_gpt_fixup_skips_tail_wipe_and_mbr_uses_1m_tail_wipe(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        trace_log = tmp_path / "trace.log"

        disk_info = """   Device Identifier:         disk5
   Device Node:               /dev/disk5
   Device / Media Name:       SanDisk 3.2 Gen1
   Device Location:           External
   Removable Media:           Removable
   Virtual:                   No
   Protocol:                  USB
   Disk Size:                 129.2 GB (129151008768 Bytes) (exactly 252248064 512-Byte-Units)
   Device Block Size:         512 Bytes"""
        _write_exe(
            bin_dir / "diskutil",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "info" ]]; then
    cat <<'EOF'
{disk_info}
EOF
    exit 0
fi
printf 'diskutil %s\\n' "$*" >> "{trace_log}"
exit 0
""",
        )
        _write_exe(
            bin_dir / "sudo",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-v" ]]; then
    printf 'sudo -v\\n' >> "{trace_log}"
    exit 0
fi
exec "$@"
""",
        )
        _write_exe(
            bin_dir / "dd",
            f"""#!/usr/bin/env bash
printf 'dd %s\\n' "$*" >> "{trace_log}"
exit 0
""",
        )
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "brew", "#!/usr/bin/env bash\nexit 1\n")

        # 1. GPT board (gpt_fixup=true): sudo -v runs BEFORE unmountDisk force, and NO /dev/zero tail wipe occurs
        boards_gpt = tmp_path / "boards_gpt"
        titan_dir = boards_gpt / "milkv" / "titan"
        titan_dir.mkdir(parents=True)
        (titan_dir / "flash-usb.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        (titan_dir / "media.json").write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "board": "milkv/titan",
                    "tag": "titan",
                    "name": "Milk-V Titan (DP1000)",
                    "soc": "ultrarisc/dp1000",
                    "media": {
                        "usb": {
                            "mode": "raw",
                            "script": "flash-usb.sh",
                            "image": "titan.img",
                            "root_part": "auto",
                            "require_512b_sector": True,
                            "gpt_fixup": True,
                            "min_size_gib": 16,
                            "max_safe_gib": 256,
                            "min_image_mib": 1,
                        }
                    },
                }
            ),
            encoding="utf-8",
        )
        gpt_img = tmp_path / "titan_gpt.img"
        _build_synthetic_gpt_image(gpt_img, total_sectors=4096)

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_BOARDS_DIR": str(boards_gpt),
        }
        res_gpt = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'rvdk_flash_main titan usb 5 --image "{gpt_img}" -y',
            env=env,
        )
        assert res_gpt.returncode == 0, res_gpt.stderr
        lines_gpt = trace_log.read_text(encoding="utf-8").splitlines()
        sudo_idx = next(i for i, ln in enumerate(lines_gpt) if ln == "sudo -v")
        unmount_idx = next(i for i, ln in enumerate(lines_gpt) if ln == "diskutil unmountDisk force /dev/disk5")
        assert sudo_idx < unmount_idx, lines_gpt
        assert not any("if=/dev/zero of=/dev/rdisk5" in ln for ln in lines_gpt), lines_gpt
        assert any(f"if={gpt_img} of=/dev/rdisk5" in ln for ln in lines_gpt), lines_gpt

        # 2. MBR board (gpt_fixup=false): tail wipe uses 1 MiB block size (bs=1048576 count=1) + re-unmount before stream
        trace_log.unlink()
        boards_mbr = tmp_path / "boards_mbr"
        vf2_dir = boards_mbr / "starfive" / "vf2"
        vf2_dir.mkdir(parents=True)
        (vf2_dir / "flash-sd.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        (vf2_dir / "media.json").write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "board": "starfive/vf2",
                    "tag": "vf2",
                    "name": "StarFive VisionFive 2",
                    "soc": "starfive/jh7110",
                    "media": {
                        "sd": {
                            "mode": "raw",
                            "script": "flash-sd.sh",
                            "image": "vf2.img",
                            "root_part": "auto",
                            "gpt_fixup": False,
                            "min_size_gib": 8,
                            "max_safe_gib": 256,
                            "min_image_mib": 1,
                        }
                    },
                }
            ),
            encoding="utf-8",
        )
        mbr_img = tmp_path / "vf2_mbr.img"
        mbr_img.write_bytes(b"\x00" * (2 * 1024 * 1024))

        res_mbr = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'rvdk_flash_main vf2 sd 5 --image "{mbr_img}" -y',
            env={**env, "RVDK_BOARDS_DIR": str(boards_mbr)},
        )
        assert res_mbr.returncode == 0, res_mbr.stderr
        lines_mbr = trace_log.read_text(encoding="utf-8").splitlines()
        tail_idx = next(
            i for i, ln in enumerate(lines_mbr)
            if "if=/dev/zero of=/dev/rdisk5 bs=1048576 seek=123167 count=1" in ln
        )
        stream_idx = next(i for i, ln in enumerate(lines_mbr) if f"if={mbr_img} of=/dev/rdisk5" in ln)
        assert any(
            ln == "diskutil unmountDisk force /dev/disk5" for ln in lines_mbr[tail_idx + 1 : stream_idx]
        ), lines_mbr

    def test_darwin_gpt_fixup_retries_ebusy_open(self, tmp_path: Path) -> None:
        valid_img = tmp_path / "valid_gpt.img"
        img_bytes = _build_synthetic_gpt_image(valid_img, total_sectors=4096)
        target_sectors = 16384
        target_bytes = target_sectors * 512
        fake_disk = tmp_path / "fake_usb.bin"
        fake_disk.write_bytes(img_bytes + (b"\x00" * (target_bytes - len(img_bytes))))

        bin_dir = tmp_path / "bin"
        _make_darwin_uname_shim(bin_dir)
        diskutil_log = tmp_path / "diskutil.log"
        _make_diskutil_shim(bin_dir, "", call_log=diskutil_log)
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")

        real_python3 = shutil.which("python3") or "/usr/bin/python3"
        py_count_file = tmp_path / "py_count"
        py_count_file.write_text("0\n", encoding="utf-8")
        _write_exe(
            bin_dir / "python3",
            f"""#!/usr/bin/env bash
c="$(cat "{py_count_file}")"
c=$(( c + 1 ))
printf '%s\\n' "$c" > "{py_count_file}"
if (( c < 3 )); then
    exit 75
fi
exec "{real_python3}" "$@"
""",
        )

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        fix = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_flash_fixup_gpt_backup "Darwin" "{fake_disk}" "{fake_disk}" "{target_bytes}"',
            env=env,
        )
        assert fix.returncode == 0, fix.stderr
        assert int(py_count_file.read_text(encoding="utf-8").strip()) == 3
        assert f"Relocated backup GPT: {fake_disk} (backup LBA {target_sectors - 1}," in fix.stdout
        assert diskutil_log.read_text(encoding="utf-8").count(f"unmountDisk force {fake_disk}") >= 3

    def test_darwin_postprocess_uses_non_forced_e2fsck_p_with_status_log(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        e2fs_prefix = tmp_path / "mock_e2fs"
        e2fs_sbin = e2fs_prefix / "sbin"
        e2fs_sbin.mkdir(parents=True)

        _make_darwin_uname_shim(bin_dir)
        _make_diskutil_shim(bin_dir, "")
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "sync", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            bin_dir / "brew",
            f'#!/usr/bin/env bash\nif [[ "${{1:-}}" == "--prefix" && "${{2:-}}" == "e2fsprogs" ]]; then printf "%s\\n" "{e2fs_prefix}"; exit 0; fi\nexit 1\n',
        )
        _write_exe(
            bin_dir / "sudo",
            '#!/usr/bin/env bash\nif [[ "${1:-}" == "-v" ]]; then exit 0; fi\nexec "$@"\n',
        )

        e2fsck_log = tmp_path / "e2fsck.log"
        _write_exe(
            e2fs_sbin / "tune2fs",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "-l" ]]; then
    cat <<'EOF'
Filesystem volume name:   cloudimg-rootfs
Filesystem magic number:  0xEF53
Filesystem features:      has_journal ext_attr metadata_csum
Default mount options:    user_xattr acl
Block count:              4000000
Block size:               4096
EOF
fi
exit 0
""",
        )
        _write_exe(e2fs_sbin / "e2label", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(e2fs_sbin / "debugfs", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(
            e2fs_sbin / "e2fsck",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{e2fsck_log}"
exit 0
""",
        )

        fake_dev_dir = tmp_path / "dev"
        fake_dev_dir.mkdir()
        fake_disk = fake_dev_dir / "disk5"
        fake_slice = fake_dev_dir / "disk5s3"
        fake_disk.write_bytes(b"")
        fake_slice.write_bytes(b"")

        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        res = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'_rvdk_flash_postprocess_raw "Darwin" "{fake_disk}" "auto" "" "false" "false" "riscv64" "" ""',
            env=env,
        )
        assert res.returncode == 0, res.stderr
        assert f"Verifying ext4 rootfs ({fake_slice})..." in res.stdout
        assert e2fsck_log.read_text(encoding="utf-8").strip() == f"-p {fake_slice}"

    def test_require_7z_auto_installs_7zip_via_apt_on_linux(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        bin_dir.mkdir()
        apt_log = tmp_path / "apt.log"
        # Minimal isolated PATH containing only our mocks + core utilities (no host 7zz/7za/7z)
        _write_exe(
            bin_dir / "sudo",
            '#!/usr/bin/env bash\nexec "$@"\n',
        )
        _write_exe(
            bin_dir / "apt-get",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{apt_log}"
if [[ "$*" == *"install -y 7zip"* ]]; then
    cat > "{bin_dir}/7zz" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "{bin_dir}/7zz"
fi
exit 0
""",
        )
        # Build a hermetic PATH containing only our mocks + explicit POSIX utilities
        # (never raw /usr/bin, which ships preinstalled 7z/7za/7zz on Ubuntu CI runners).
        sys_bin = tmp_path / "sys_bin"
        sys_bin.mkdir()
        (sys_bin / "bash").symlink_to(BASH_BIN)
        for tool in ("env", "basename", "dirname", "cat", "chmod", "id", "uname", "tr", "awk", "sed", "grep"):
            resolved = shutil.which(tool)
            assert resolved is not None, f"Required POSIX utility missing from host PATH: {tool}"
            (sys_bin / tool).symlink_to(resolved)
        clean_path = f"{bin_dir}:{sys_bin}"
        res_ok = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'export PATH="{clean_path}"; hash -r; '
            f'_rvdk_require_7z "Linux" "ubuntu-24.04-titan.img.7z.001"',
            env={"PATH": clean_path},
        )
        assert res_ok.returncode == 0, res_ok.stderr
        assert "Installed 7-Zip (7zz)" in res_ok.stdout
        apt_calls = apt_log.read_text(encoding="utf-8")
        assert "install -y 7zip" in apt_calls

        # When apt-get fails, _rvdk_require_7z still fails cleanly with manual instructions
        (bin_dir / "7zz").unlink()
        apt_log.unlink()
        _write_exe(
            bin_dir / "apt-get",
            f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{apt_log}"\nexit 1\n',
        )
        res_fail = _run_bash(
            f'set -Eeuo pipefail; source "{REPO_ROOT}/src/lib/flash.sh"; '
            f'export PATH="{clean_path}"; hash -r; '
            f'_rvdk_require_7z "Linux" "ubuntu-24.04-titan.img.7z.001"',
            env={"PATH": clean_path},
        )
        assert res_fail.returncode != 0
        assert "sudo apt-get install 7zip (or p7zip-full)" in res_fail.stderr
        apt_fail_calls = apt_log.read_text(encoding="utf-8")
        assert "install -y 7zip" in apt_fail_calls
        assert "install -y p7zip-full" in apt_fail_calls
