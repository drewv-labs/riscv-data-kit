"""Unit tests for Milk-V Jupiter 2 (SpacemiT K3) bring-up in RVDK."""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import struct
import subprocess
import sys
import zlib
from pathlib import Path
from types import ModuleType

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
VALID_SHA256 = "a" * 64


def _load_rvdk_ci() -> ModuleType:
    ci_path = REPO_ROOT / "src" / "tools" / "rvdk_ci.py"
    spec = importlib.util.spec_from_file_location("rvdk_ci_jupiter2", ci_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rvdk_ci = _load_rvdk_ci()


def _find_bash() -> str:
    for candidate in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"):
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
    return shutil.which("bash") or "/bin/bash"


BASH_BIN = _find_bash()


def _build_gpt_image(path: Path, *, sector_size: int, total_sectors: int) -> None:
    """Create a synthetic raw disk image with valid Primary & Backup GPT at sector_size LBA."""
    assert sector_size in (512, 4096)
    num_entries = 128
    entry_size = 128
    part_bytes = num_entries * entry_size
    part_sectors = (part_bytes + sector_size - 1) // sector_size

    buf = bytearray(total_sectors * sector_size)

    # Single partition entry (ESP)
    part_array = bytearray(part_sectors * sector_size)
    first_usable = 2 + part_sectors
    last_usable = total_sectors - 1 - part_sectors - 1
    assert last_usable > first_usable + 16
    part_type = b"\x28\x73\x2a\xc1\x1f\xf8\xd2\x11\xba\x4b\x00\xa0\xc9\x3e\xc9\x3b"
    part_guid = b"\x01" * 16
    part_name = "EFI System".encode("utf-16le").ljust(72, b"\x00")
    struct.pack_into("<16s16sQQQ72s", part_array, 0, part_type, part_guid, first_usable, first_usable + 8, 0, part_name)
    part_crc = zlib.crc32(bytes(part_array[:part_bytes])) & 0xFFFFFFFF

    def _make_hdr(my_lba: int, alt_lba: int, pe_lba: int) -> bytes:
        hdr = bytearray(sector_size)
        struct.pack_into(
            "<8sIIIIQQQQ16sQIII",
            hdr,
            0,
            b"EFI PART",
            0x00010000,
            92,
            0,
            0,
            my_lba,
            alt_lba,
            first_usable,
            last_usable,
            b"\x02" * 16,
            pe_lba,
            num_entries,
            entry_size,
            part_crc,
        )
        crc = zlib.crc32(bytes(hdr[:92])) & 0xFFFFFFFF
        struct.pack_into("<I", hdr, 16, crc)
        return bytes(hdr)

    bak_lba = total_sectors - 1
    bak_pe_lba = bak_lba - part_sectors

    pri_hdr = _make_hdr(1, bak_lba, 2)
    bak_hdr = _make_hdr(bak_lba, 1, bak_pe_lba)

    buf[sector_size : 2 * sector_size] = pri_hdr
    buf[2 * sector_size : (2 + part_sectors) * sector_size] = part_array
    buf[bak_pe_lba * sector_size : (bak_pe_lba + part_sectors) * sector_size] = part_array
    buf[bak_lba * sector_size : (bak_lba + 1) * sector_size] = bak_hdr

    path.write_bytes(bytes(buf))


class TestJupiter2KitAndManifest:
    @pytest.mark.parametrize(
        "dt_model",
        [
            "Milk-V Jupiter2",
            "Milk-V Jupiter 2",
            "Milk-V Jupiter-2",
            "SpacemiT K3 Pico-ITX",
            "spacemit k3-pico-itx",
        ],
    )
    def test_kit_dt_model_maps_to_jupiter2_not_jupiter1(self, dt_model: str) -> None:
        kit_sh = REPO_ROOT / "src" / "lib" / "kit.sh"
        proc = subprocess.run(
            [
                BASH_BIN,
                "-c",
                f'source "{kit_sh}" && _rvdk_infer_from_dt_model "$1"',
                "--",
                dt_model,
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == "spacemit/k3|milkv/jupiter2|jupiter2|"

    def test_kit_dt_model_jupiter1_remains_k1(self) -> None:
        kit_sh = REPO_ROOT / "src" / "lib" / "kit.sh"
        proc = subprocess.run(
            [
                BASH_BIN,
                "-c",
                f'source "{kit_sh}" && _rvdk_infer_from_dt_model "Milk-V Jupiter"',
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == "spacemit/k1|milkv/jupiter|jptr1|"

    @pytest.mark.parametrize(
        "alias",
        ["jupiter2", "jupiter-2", "milkv-jupiter2", "milkv-jupiter-2", "milkv/jupiter2", "milk-v/jupiter2", "milk-v/jupiter-2"],
    )
    def test_kit_and_flash_aliases_resolve_jupiter2(self, alias: str) -> None:
        kit_sh = REPO_ROOT / "src" / "lib" / "kit.sh"
        flash_sh = REPO_ROOT / "src" / "lib" / "flash.sh"
        p_kit = subprocess.run(
            [BASH_BIN, "-c", f'source "{kit_sh}" && rvdk_normalize_board_id "$1"', "--", alias],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_kit.returncode == 0
        assert p_kit.stdout.strip() == "milkv/jupiter2"

        p_flash = subprocess.run(
            [BASH_BIN, "-c", f'source "{flash_sh}" && _rvdk_flash_resolve_manifest "$1"', "--", alias],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_flash.returncode == 0
        assert p_flash.stdout.strip().endswith("src/boards/milkv/jupiter2/media.json")

    def test_deeptune_chain_includes_k3_and_jupiter2(self) -> None:
        kit_sh = REPO_ROOT / "src" / "lib" / "kit.sh"
        proc = subprocess.run(
            [
                BASH_BIN,
                "-c",
                f'source "{kit_sh}" && RVDK_OS_ID=ubuntu RVDK_SOC=spacemit/k3 RVDK_BOARD=milkv/jupiter2 '
                f'rvdk_collect_deeptune_scripts "{REPO_ROOT / "src"}"',
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        rels = [str(Path(line).relative_to(REPO_ROOT / "src")) for line in proc.stdout.strip().splitlines()]
        assert rels == [
            "os/deeptune.sh",
            "bsp/spacemit/k3/deeptune.sh",
            "boards/milkv/jupiter2/deeptune.sh",
        ]

    def test_jupiter2_manifest_has_ubuntu2604_ufs_and_nvme_and_passes_ci(self) -> None:
        manifest_path = REPO_ROOT / "src" / "boards" / "milkv" / "jupiter2" / "media.json"
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        assert data["default_os"] == "ubuntu-26.04"
        assert set(data["media"].keys()) == {"ufs", "nvme"}
        assert data["media"]["ufs"]["mode"] == "fastboot"
        assert len(data["media"]["ufs"]["sha256"]) == 64
        assert data["media"]["nvme"]["mode"] == "raw"
        assert data["media"]["nvme"]["require_4kn_sector"] is True
        assert data["media"]["nvme"]["gpt_fixup"] is True
        assert len(data["media"]["nvme"]["sha256"]) == 64

        assert rvdk_ci.check_manifests(REPO_ROOT) == []
        assert rvdk_ci.check_kit_board_aliases(REPO_ROOT) == []
        assert rvdk_ci.check_sudo_preserve_allowlists(REPO_ROOT) == []
        assert rvdk_ci.check_forbidden_patterns(REPO_ROOT) == []

    def test_flash_dispatcher_routes_jupiter2_ufs_dry_run(self) -> None:
        flash_sh = REPO_ROOT / "src" / "lib" / "flash.sh"
        proc = subprocess.run(
            [BASH_BIN, str(flash_sh), "jupiter2", "ufs", "--dry-run"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert "[DRY-RUN] Preflight passed for milkv/jupiter2 (ufs | fastboot" in proc.stdout

    def test_ci_rejects_conflicting_512b_and_4kn_flags(self, tmp_path: Path) -> None:
        (tmp_path / "src" / "bsp" / "demo" / "soc1").mkdir(parents=True)
        bdir = tmp_path / "src" / "boards" / "demo" / "board1"
        bdir.mkdir(parents=True)
        (bdir / "flash-nvme.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        manifest = {
            "schema_version": 1,
            "board": "demo/board1",
            "tag": "board1",
            "name": "Demo",
            "soc": "demo/soc1",
            "default_os": "ubuntu-26.04",
            "media": {
                "nvme": {
                    "mode": "raw",
                    "script": "flash-nvme.sh",
                    "image": "demo.img.zst",
                    "sha256": VALID_SHA256,
                    "require_512b_sector": True,
                    "require_4kn_sector": True,
                }
            },
            "quirks": [],
        }
        (bdir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")
        errs = rvdk_ci.check_manifests(tmp_path)
        assert any("cannot set both require_512b_sector and require_4kn_sector" in e for e in errs)

    def test_ci_fastboot_mode_requires_script_and_pinned_sha256(self, tmp_path: Path) -> None:
        (tmp_path / "src" / "bsp" / "demo" / "soc1").mkdir(parents=True)
        bdir = tmp_path / "src" / "boards" / "demo" / "board1"
        bdir.mkdir(parents=True)
        manifest = {
            "schema_version": 1,
            "board": "demo/board1",
            "tag": "board1",
            "name": "Demo",
            "soc": "demo/soc1",
            "default_os": "ubuntu-26.04",
            "media": {
                "ufs": {
                    "mode": "fastboot",
                    "image": "demo.tar.gz",
                }
            },
            "quirks": [],
        }
        (bdir / "media.json").write_text(json.dumps(manifest), encoding="utf-8")
        errs = rvdk_ci.check_manifests(tmp_path)
        assert any("requires 'script'" in e for e in errs)
        assert any("declares 'image' without pinned 'sha256'" in e for e in errs)


class TestJupiter24KnGptSupport:
    def test_verify_gpt_image_4096b_passes_4096_and_rejects_512(self, tmp_path: Path) -> None:
        img = tmp_path / "k3-4kn.img"
        _build_gpt_image(img, sector_size=4096, total_sectors=512)
        flash_sh = REPO_ROOT / "src" / "lib" / "flash.sh"

        p_ok = subprocess.run(
            [BASH_BIN, "-c", f'source "{flash_sh}" && _rvdk_flash_verify_gpt_image "$1" 4096', "--", str(img)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_ok.returncode == 0, p_ok.stderr
        assert "4096B LBA" in p_ok.stdout

        p_auto = subprocess.run(
            [BASH_BIN, "-c", f'source "{flash_sh}" && _rvdk_flash_verify_gpt_image "$1"', "--", str(img)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_auto.returncode == 0, p_auto.stderr

        p_512 = subprocess.run(
            [BASH_BIN, "-c", f'source "{flash_sh}" && _rvdk_flash_verify_gpt_image "$1" 512', "--", str(img)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_512.returncode != 0

    def test_fixup_gpt_backup_relocates_4096b_gpt_to_larger_disk_tail(self, tmp_path: Path) -> None:
        img = tmp_path / "k3-4kn-disk.img"
        _build_gpt_image(img, sector_size=4096, total_sectors=512)
        # Simulate streaming a 2 MiB 4Kn image onto a 4 MiB 4Kn disk
        larger_sectors = 1024
        larger_bytes = larger_sectors * 4096
        with open(img, "r+b") as fh:
            fh.truncate(larger_bytes)

        flash_sh = REPO_ROOT / "src" / "lib" / "flash.sh"
        # Use fake PATH without sgdisk so built-in Python relocator runs deterministically
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        for tool in ("python3", "awk", "sed", "tr", "basename", "dirname", "mktemp", "rm", "uname", "sleep"):
            found = shutil.which(tool)
            if found:
                (fake_bin / tool).symlink_to(found)
        env = dict(os.environ)
        env["PATH"] = str(fake_bin)

        proc = subprocess.run(
            [
                BASH_BIN,
                "-c",
                f'source "{flash_sh}" && _rvdk_dev_priv() {{ shift; "$@"; }} && '
                '_rvdk_run_priv() { "$@"; } && '
                '_rvdk_flash_fixup_gpt_backup "Linux" "$1" "$1" "$2" 4096',
                "--",
                str(img),
                str(larger_bytes),
            ],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert "Relocated backup GPT" in proc.stdout

        data = img.read_bytes()
        pri = data[4096 : 2 * 4096]
        bak = data[(larger_sectors - 1) * 4096 : larger_sectors * 4096]
        assert pri[:8] == b"EFI PART"
        assert bak[:8] == b"EFI PART"
        pri_alt_lba = struct.unpack_from("<Q", pri, 32)[0]
        bak_my_lba = struct.unpack_from("<Q", bak, 24)[0]
        assert pri_alt_lba == larger_sectors - 1
        assert bak_my_lba == larger_sectors - 1
        assert (zlib.crc32(pri[:16] + b"\x00\x00\x00\x00" + pri[20:92]) & 0xFFFFFFFF) == struct.unpack_from("<I", pri, 16)[0]
        assert (zlib.crc32(bak[:16] + b"\x00\x00\x00\x00" + bak[20:92]) & 0xFFFFFFFF) == struct.unpack_from("<I", bak, 16)[0]


class TestJupiter2FastbootFlasher:
    def test_flash_ufs_dry_run_and_flag_validation(self) -> None:
        script = REPO_ROOT / "src" / "boards" / "milkv" / "jupiter2" / "flash-ufs.sh"
        p_dry = subprocess.run([BASH_BIN, str(script), "--dry-run"], capture_output=True, text=True, check=False)
        assert p_dry.returncode == 0, p_dry.stderr
        assert "[DRY-RUN] Preflight passed for milkv/jupiter2 (ufs | fastboot" in p_dry.stdout

        p_conflict = subprocess.run(
            [BASH_BIN, str(script), "--nor-only", "--blk-only", "--dry-run"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_conflict.returncode != 0
        assert "Cannot combine --nor-only with --blk-only" in p_conflict.stderr

    def test_flash_ufs_mocked_fastboot_sequence(self, tmp_path: Path) -> None:
        stage = tmp_path / "stage"
        (stage / "factory").mkdir(parents=True)
        (stage / "u-boot.itb").write_bytes(b"uboot")
        (stage / "ec.bin").write_bytes(b"ec")
        (stage / "factory" / "FSBL.bin").write_bytes(b"fsbl")
        (stage / "factory" / "bootinfo_spinor.bin").write_bytes(b"bootinfo")
        (stage / "env.bin").write_bytes(b"env")
        (stage / "esos.itb").write_bytes(b"esos")
        (stage / "fw_dynamic.itb").write_bytes(b"sbi")
        (stage / "edk2.itb").write_bytes(b"edk2")
        (stage / "esp.vfat").write_bytes(b"esp")
        (stage / "cidata.vfat").write_bytes(b"cidata")
        (stage / "writable.ext4").write_bytes(b"writable")
        (stage / "partition_4M.json").write_text(
            json.dumps(
                {
                    "version": "1.0",
                    "format": "mtd",
                    "partitions": [
                        {"name": "bootinfo", "image": "factory/bootinfo_spinor.bin"},
                        {"name": "fsbl", "image": "factory/FSBL.bin"},
                        {"name": "uboot", "image": "edk2.itb"},
                    ],
                }
            ),
            encoding="utf-8",
        )
        (stage / "partition_universal.json").write_text(
            json.dumps(
                {
                    "version": "1.0",
                    "format": "gpt",
                    "partitions": [
                        {"name": "esp", "image": "esp.vfat"},
                        {"name": "writable", "image": "writable.ext4"},
                    ],
                }
            ),
            encoding="utf-8",
        )

        fb_log = tmp_path / "fastboot.log"
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        fake_fb = fake_bin / "fastboot"
        fake_fb.write_text(
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{fb_log}"
if [[ "$1" == "devices" ]]; then
    echo "k3-0001\tfastboot"
elif [[ "$1" == "getvar" && "$2" == "version-brom" ]]; then
    echo "version-brom: 1.0" >&2
elif [[ "$1" == "getvar" && "$2" == "mtd-size" ]]; then
    echo "mtd-size: 4M" >&2
elif [[ "$1" == "getvar" && "$2" == "blk-size" ]]; then
    echo "blk-size: universal" >&2
fi
exit 0
""",
            encoding="utf-8",
        )
        fake_fb.chmod(0o755)
        fake_sleep = fake_bin / "sleep"
        fake_sleep.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        fake_sleep.chmod(0o755)

        env = dict(os.environ)
        env["PATH"] = f"{fake_bin}:{env['PATH']}"
        env["RVDK_JUPITER2_FASTBOOT_TRANSPORT"] = "cli"

        script = REPO_ROOT / "src" / "boards" / "milkv" / "jupiter2" / "flash-ufs.sh"
        proc = subprocess.run(
            [BASH_BIN, str(script), "--image", str(stage), "--yes"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        calls = fb_log.read_text(encoding="utf-8").splitlines()
        assert "devices" in calls
        assert any(c.startswith("stage ") and c.endswith("FSBL.bin") for c in calls)
        assert any(c.startswith("stage ") and c.endswith("u-boot.itb") for c in calls)
        assert "oem ec:flash" in calls
        assert any(c.startswith("flash mtd ") and c.endswith("partition_4M.json") for c in calls)
        assert any(c.startswith("flash gpt ") and c.endswith("partition_universal.json") for c in calls)
        assert any(c.startswith("flash writable ") for c in calls)
        assert "reboot" in calls

    def test_k3_fastboot_sparse_slicing_roundtrips_bit_exact(self, tmp_path: Path) -> None:
        mod_path = REPO_ROOT / "src" / "boards" / "milkv" / "jupiter2" / "k3_fastboot.py"
        spec = importlib.util.spec_from_file_location("k3_fastboot", mod_path)
        assert spec is not None and spec.loader is not None
        k3_fb = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = k3_fb
        spec.loader.exec_module(k3_fb)

        blk_sz = 4096
        # Mix non-zero blocks, zero runs, and a non-aligned tail across 48 blocks (192 KiB)
        blocks = [
            (bytes([i & 0xFF]) * blk_sz) if (i % 5 in (0, 1)) else (b"\x00" * blk_sz)
            for i in range(48)
        ]
        src_data = b"".join(blocks)
        src_file = tmp_path / "writable.ext4"
        src_file.write_bytes(src_data)

        # Simulate dirty UFS pre-filled with 0xAA to prove FILL(0) zeroes stale blocks while DONT_CARE preserves prior slices
        disk = bytearray(b"\xaa" * len(src_data))
        max_dl = 64 * 1024
        slices = list(k3_fb.iter_sparse_slices(src_file, max_download_bytes=max_dl))
        assert len(slices) >= 2

        for _idx, _start, _end, total_blks, buf in slices:
            assert len(buf) <= max_dl
            magic, maj, min_, fh_sz, ch_sz, s_blk_sz, s_total_blks, s_chunks, _ck = struct.unpack_from("<I4H4I", buf, 0)
            assert (magic, maj, min_, fh_sz, ch_sz, s_blk_sz, s_total_blks) == (
                0xED26FF3A,
                1,
                0,
                28,
                12,
                blk_sz,
                total_blks,
            )
            pos = fh_sz
            disk_blk = 0
            for _ in range(s_chunks):
                ctype, _res, c_blks, c_total = struct.unpack_from("<2H2I", buf, pos)
                pos += ch_sz
                data_len = c_total - ch_sz
                if ctype == 0xCAC1:  # RAW
                    assert data_len == c_blks * blk_sz
                    disk[disk_blk * blk_sz : (disk_blk + c_blks) * blk_sz] = buf[pos : pos + data_len]
                elif ctype == 0xCAC2:  # FILL
                    assert data_len == 4
                    pat = buf[pos : pos + 4]
                    disk[disk_blk * blk_sz : (disk_blk + c_blks) * blk_sz] = pat * ((c_blks * blk_sz) // 4)
                elif ctype == 0xCAC3:  # DONT_CARE
                    assert data_len == 0
                else:
                    raise AssertionError(f"Unknown chunk type {ctype:#x}")
                pos += data_len
                disk_blk += c_blks
            assert pos == len(buf)
            assert disk_blk == total_blks

        assert bytes(disk) == src_data

    def test_k3_fastboot_session_protocol_and_fail_handling(self, tmp_path: Path) -> None:
        mod_path = REPO_ROOT / "src" / "boards" / "milkv" / "jupiter2" / "k3_fastboot.py"
        spec = importlib.util.spec_from_file_location("k3_fastboot_proto", mod_path)
        assert spec is not None and spec.loader is not None
        k3_fb = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = k3_fb
        spec.loader.exec_module(k3_fb)

        class FakeTransport:
            label = "fake:0x361c:0x1001"
            max_packet_size = 512

            def __init__(self, replies: list[bytes]) -> None:
                self.replies = list(replies)
                self.writes: list[bytes] = []

            def write(self, data: bytes | memoryview, timeout_ms: int = 30000) -> None:
                _ = timeout_ms
                self.writes.append(bytes(data))

            def read(self, length: int = 4096, timeout_ms: int = 10000) -> bytes:
                _ = (length, timeout_ms)
                return self.replies.pop(0)

            def close(self) -> None:
                return

        tr = FakeTransport([
            b"INFOwarming up",
            b"OKAY1.0",
            b"DATA00000004",
            b"OKAY",
            b"OKAY",
            b"FAILunknown variable",
        ])
        sess = k3_fb.FastbootSession(tr)
        assert sess.getvar("version-brom") == "1.0"
        payload = tmp_path / "env.bin"
        payload.write_bytes(b"ABCD")
        sess.flash_file("env", payload, max_download_bytes=1024 * 1024)
        assert sess.getvar("nonexistent") is None
        assert tr.writes == [b"getvar:version-brom", b"download:00000004", b"ABCD", b"flash:env", b"getvar:nonexistent"]


class TestJupiter2DeepTuneScripts:
    @pytest.mark.parametrize(
        "script_rel",
        [
            "src/bsp/spacemit/k3/deeptune.sh",
            "src/boards/milkv/jupiter2/deeptune.sh",
        ],
    )
    def test_deeptune_help_status_and_invalid_tune(self, script_rel: str) -> None:
        script = REPO_ROOT / script_rel
        assert script.is_file()

        p_help = subprocess.run([BASH_BIN, str(script), "--help"], capture_output=True, text=True, check=False)
        assert p_help.returncode == 0
        assert "--tune" in p_help.stdout

        env = dict(os.environ)
        env["RVDK_DT_MODEL"] = "Milk-V Jupiter2"
        p_status = subprocess.run([BASH_BIN, str(script), "status"], env=env, capture_output=True, text=True, check=False)
        assert p_status.returncode == 0, p_status.stderr

        p_bad = subprocess.run([BASH_BIN, str(script), "--tune", "bogus"], env=env, capture_output=True, text=True, check=False)
        assert p_bad.returncode != 0
        assert "Invalid --tune" in p_bad.stderr
