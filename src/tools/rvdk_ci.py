#!/usr/bin/env python3
"""
DREW-V Labs // RVDK Integrity, Agnosticism & Static Bundler Tool
Path: riscv-data-kit/src/tools/rvdk_ci.py

Zero external dependencies (Python 3 standard library only).

Modes:
  python3 src/tools/rvdk_ci.py --check
      1. Validates all `src/boards/*/*/media.json` schemas (`schema_version == 1`),
         SoC BSP directory mappings, media flash scripts, and quirk scripts.
      2. Verifies every repository symlink resolves within the repository root.
      3. Runs `bash -n` syntax validation across all `.sh` scripts.
      4. Runs `shellcheck -x -S warning` across all `.sh` scripts.
      5. Scans repository files for downstream project bleed, PII/hostnames,
         and security anti-patterns (untrusted `.env` sourcing, `kptr_restrict=0`,
         unsigned HTTP APT repos, hardcoded `10.0.10.0/24`, etc.).
      6. Prohibits executable `sudo -E` invocations in source and bundled `.sh`
         scripts (enforcing `rvdk_sudo_preserve` allowlist escalation).
      7. Validates `src/lib/kit.sh` board aliases and SoC/tag mappings stay in sync
         with all `src/boards/*/*/media.json` manifests (and `src/lib/flash.sh` fallback).
      8. Stages a dry-run standalone bundle in a temporary directory and validates
         all rendered `.sh` endpoints (`bash -n`, `shellcheck`, `sudo -E` ban,
         and stub-clobber invariants).

  python3 src/tools/rvdk_ci.py --bundle-dist <out_dir>
      1. Stages static GitHub Pages tree (`rvdk.drewv-labs.dev`), dereferencing
         board/module symlinks.
      2. Expands `# @RVDK_WRAPPER_DISTRO:`, `# @RVDK_WRAPPER_FILE:`, and
         `# @RVDK_INLINE_LIBS:` directives so every `.sh` endpoint works 100%
         standalone via `curl -fsSL https://rvdk.drewv-labs.dev/<path>.sh | sudo bash`.
      3. Verifies `bash -n`, `shellcheck -S warning`, and stub-clobber absence
         on every bundled `.sh` artifact in `<out_dir>`.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Sequence
from pathlib import Path

IGNORED_DIRS = {
    ".git",
    ".venv",
    "_site",
    "dist",
    "__pycache__",
    ".pytest_cache",
    ".ruff_cache",
    "graphify-out",
    "skills",
}

IGNORED_FILES = {
    ".DS_Store",
}

BINARY_EXTENSIONS = {
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".webp",
    ".ico",
    ".pdf",
    ".zst",
    ".xz",
    ".gz",
    ".bz2",
    ".7z",
    ".img",
}

STAGE_ITEMS: Sequence[tuple[str, str]] = (
    ("bootstrap.sh", "bootstrap.sh"),
    ("install-cli.sh", "install-cli.sh"),
    ("src/catalog", "catalog"),
    ("src/lib", "lib"),
    ("src/os", "os"),
    ("src/bsp", "bsp"),
    ("src/boards", "boards"),
    ("src/mods", "mods"),
    ("src/mods/postgresql", "postgresql"),
    ("src/utils", "utils"),
    ("README.md", "README.md"),
    ("LICENSE", "LICENSE"),
)

def _build_personal_name_pattern() -> re.Pattern[str]:
    """Assemble personal-name PII regex from hex tokens without embedding raw PII."""
    given = bytes.fromhex("64726577").decode("ascii")
    family = bytes.fromhex("76616e64616772696666").decode("ascii")
    return re.compile(rf"(?<![A-Za-z0-9])(?:{given}[-._\s]*)?{family}(?![A-Za-z0-9])", re.IGNORECASE)


FORBIDDEN_BLEED_PATTERNS: Sequence[tuple[str, re.Pattern[str], bool]] = (
    ("Downstream project bleed (BrakerRak)", re.compile(r"\bbrakerrak\b", re.IGNORECASE), True),
    ("Downstream project bleed (BrakerBox)", re.compile(r"\bbrakerbox\b", re.IGNORECASE), False),
    ("Downstream project bleed (BrakerBench)", re.compile(r"\bbrakerbench\b", re.IGNORECASE), False),
    ("Downstream project bleed (LilSnitch)", re.compile(r"\blilsnitch\b", re.IGNORECASE), False),
    ("Downstream project bleed (SnitchBench)", re.compile(r"\bsnitchbench\b", re.IGNORECASE), False),
    ("Downstream node bleed (devbench-p4)", re.compile(r"\bdevbench-p4\b", re.IGNORECASE), False),
    ("Downstream VG bleed (vg_braker)", re.compile(r"\bvg_braker\b", re.IGNORECASE), False),
    ("Downstream project bleed (CarrierPigeons)", re.compile(r"\bcarrier[-_]?pigeons\b", re.IGNORECASE), True),
    ("Downstream project bleed (Pigeoneer)", re.compile(r"\bpigeoneer\b", re.IGNORECASE), False),
    ("Downstream project bleed (pygeons)", re.compile(r"\bpygeons\b", re.IGNORECASE), False),
    ("Downstream project bleed (HamStak)", re.compile(r"\bhamstak\b", re.IGNORECASE), False),
    ("Downstream project bleed (AdaLovespace)", re.compile(r"\bada[-_]?lovespace\b", re.IGNORECASE), True),
    ("Downstream project bleed (DarkSilicon)", re.compile(r"\bdark[-_]?silicon\b", re.IGNORECASE), False),
    ("Downstream project bleed (Poggerbox)", re.compile(r"\bpogger[-_]?box\b", re.IGNORECASE), False),
    ("Downstream project bleed (CodaBox)", re.compile(r"\bcoda[-_]?box\b", re.IGNORECASE), False),
    ("Downstream project bleed (CoffeeCan)", re.compile(r"\bcoffee[-_]?can\b", re.IGNORECASE), False),
    ("Personal workstation hostname (ZedBook)", re.compile(r"\bzedbook\b", re.IGNORECASE), False),
    ("Personal shipping note", re.compile(r"stuck in chicago", re.IGNORECASE), False),
    ("Downstream ADMIN_USER env bleed", re.compile(r"\bADMIN_USER\b"), False),
    ("Legacy LAB_SUBNET env bleed", re.compile(r"\bLAB_SUBNET\b"), False),
    ("Legacy nvme_pgdata mountpoint bleed", re.compile(r"nvme_pgdata"), False),
    ("Legacy PGDATA_NVME label bleed", re.compile(r"PGDATA_NVME"), False),
    ("Legacy lv_pgdata LV bleed", re.compile(r"\blv_pgdata\b"), False),
    ("Legacy DUAL_PG_PCT env bleed", re.compile(r"\bDUAL_PG_PCT\b"), False),
    ("Legacy .nfs_dirs JSON schema bleed", re.compile(r"\.nfs_dirs\b"), False),
    ("Hardcoded private subnet 10.0.10.0/24", re.compile(r"\b10\.0\.10\.0/24\b"), False),
    ("Legacy local PGDG path (drewv-pgdg-riscv64)", re.compile(r"drewv-pgdg-riscv64"), False),
    ("Legacy local PGDG list (drewv-local-pgdg)", re.compile(r"drewv-local-pgdg"), False),
    ("Personal username in CLI flags (--user drew)", re.compile(r"--user\s+drew\b"), False),
    ("Hardcoded personal home directory path", re.compile(r"(?:/Users|/home)/drew\b", re.IGNORECASE), False),
    (
        "Private email address outside drewv-labs.dev",
        re.compile(
            r"(?<![A-Za-z0-9._%+-])[A-Za-z0-9](?:[A-Za-z0-9._%+-]*[A-Za-z0-9])?@"
            r"(?!(?:[A-Za-z0-9-]+\.)*drewv-labs\.dev(?![A-Za-z0-9-]|\.[A-Za-z0-9-]))"
            r"(?!(?:[A-Za-z0-9-]+\.)+(?:service|socket|target|timer|mount|automount|swap|path|slice|scope|device)(?![A-Za-z0-9-]|\.[A-Za-z0-9-]))"
            r"(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(?![A-Za-z0-9-]|\.[A-Za-z0-9-])",
            re.IGNORECASE,
        ),
        False,
    ),
    ("Personal legal name PII bleed", _build_personal_name_pattern(), False),
    ("KASLR-defeating kptr_restrict=0 default", re.compile(r"kptr_restrict\s*=\s*0"), False),
    ("Unsigned APT --allow-unauthenticated", re.compile(r"--allow-unauthenticated"), False),
    ("Unsigned HTTP [trusted=yes] APT source", re.compile(r"\[trusted=yes\]\s*http://", re.IGNORECASE), False),
    (
        "Arbitrary code execution via source on env/cache file",
        re.compile(r"\bsource\s+\"?\$(?:\{)?(?:ENV_FILE|env_file|RVDK_KIT_CACHE_FILE)\b"),
        False,
    ),
    ("Unsafe eval tilde expansion", re.compile(r"\beval\s+echo\s+\"?~"), False),
)


def strip_readme_promo_block(text: str) -> str:
    """Mask lines inside `#### Related *DREW-V Labs* Projects` while preserving line numbers."""
    out_lines: list[str] = []
    in_promo = False
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("#### Related *DREW-V Labs* Projects"):
            in_promo = True
            out_lines.append("")
            continue
        if in_promo:
            if stripped.startswith("#") or stripped == "---":
                in_promo = False
            else:
                out_lines.append("")
                continue
        out_lines.append(line)
    return "\n".join(out_lines)


def check_manifests(repo_root: Path) -> list[str]:
    errors: list[str] = []
    manifest_paths = sorted(glob.glob(str(repo_root / "src" / "boards" / "*" / "*" / "media.json")))
    if not manifest_paths:
        errors.append("No board manifests found at src/boards/*/*/media.json")
        return errors

    required_keys = {"schema_version", "board", "tag", "name", "soc", "default_os", "media", "quirks"}
    seen_tags: dict[str, str] = {}
    sha256_re = re.compile(r"^[0-9a-f]{64}$")
    md5_re = re.compile(r"^[0-9a-f]{32}$")

    for m_str in manifest_paths:
        m_path = Path(m_str)
        rel = m_path.relative_to(repo_root)
        expected_board = f"{m_path.parent.parent.name}/{m_path.parent.name}"
        try:
            data = json.loads(m_path.read_text(encoding="utf-8"))
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{rel}: invalid JSON ({exc})")
            continue
        if not isinstance(data, dict):
            errors.append(f"{rel}: manifest root must be a JSON object")
            continue

        missing = required_keys - set(data.keys())
        if missing:
            errors.append(f"{rel}: missing required keys: {sorted(missing)}")
            continue

        if data.get("schema_version") != 1:
            errors.append(f"{rel}: expected schema_version == 1, got {data.get('schema_version')!r}")

        if data.get("board") != expected_board:
            errors.append(f"{rel}: board={data.get('board')!r} does not match directory {expected_board!r}")

        tag = data.get("tag")
        if not isinstance(tag, str) or not tag:
            errors.append(f"{rel}: 'tag' must be a non-empty string")
        elif tag in seen_tags:
            errors.append(f"{rel}: duplicate board tag {tag!r} (already used in {seen_tags[tag]})")
        else:
            seen_tags[tag] = str(rel)

        soc = data.get("soc")
        if not isinstance(soc, str) or not (repo_root / "src" / "bsp" / soc).is_dir():
            errors.append(f"{rel}: soc={soc!r} does not resolve to an existing src/bsp/<vendor>/<soc> directory")

        arch = data.get("arch")
        if arch is not None and arch not in ("riscv64", "riscv32"):
            errors.append(f"{rel}: optional 'arch'={arch!r} must be 'riscv64' or 'riscv32'")

        media = data.get("media")
        if not isinstance(media, dict):
            errors.append(f"{rel}: 'media' must be an object")
        else:
            for med_key, spec in media.items():
                if not isinstance(spec, dict):
                    errors.append(f"{rel}: media.{med_key} must be an object")
                    continue
                for int_field in ("min_image_mib", "min_size_gib", "max_safe_gib"):
                    int_val = spec.get(int_field)
                    if int_val is not None and (
                        not isinstance(int_val, int)
                        or isinstance(int_val, bool)
                        or int_val <= 0
                    ):
                        errors.append(
                            f"{rel}: media.{med_key}.{int_field}={int_val!r} must be a positive integer"
                        )
                for bool_field in ("require_512b_sector", "require_4kn_sector", "gpt_fixup", "regenerate_root_uuid", "emmc_uboot_boot0"):
                    bool_val = spec.get(bool_field)
                    if bool_val is not None and not isinstance(bool_val, bool):
                        errors.append(
                            f"{rel}: media.{med_key}.{bool_field}={bool_val!r} must be a boolean"
                        )
                if spec.get("require_512b_sector") is True and spec.get("require_4kn_sector") is True:
                    errors.append(
                        f"{rel}: media.{med_key} cannot set both require_512b_sector and require_4kn_sector"
                    )
                extracted_md5 = spec.get("extracted_md5")
                if extracted_md5 is not None and (
                    not isinstance(extracted_md5, str) or not md5_re.match(extracted_md5)
                ):
                    errors.append(
                        f"{rel}: media.{med_key}.extracted_md5 must be a 32-character lowercase hex MD5 digest"
                    )
                script_rel = spec.get("script")
                if script_rel and not (m_path.parent / script_rel).is_file():
                    errors.append(f"{rel}: media.{med_key}.script={script_rel!r} does not exist")
                mode = spec.get("mode")
                if mode is not None and mode not in ("raw", "uboot_ext4", "sd_bootstrap", "fastboot"):
                    errors.append(
                        f"{rel}: media.{med_key}.mode={mode!r} must be 'raw', 'uboot_ext4', 'sd_bootstrap', or 'fastboot'"
                    )
                if mode in ("sd_bootstrap", "fastboot") and not script_rel:
                    errors.append(f"{rel}: media.{med_key} with mode={mode!r} requires 'script'")
                eff_mode = mode or ("uboot_ext4" if spec.get("uboot_payload") else "raw")
                for sha_field in ("sha256", "fallback_sha256"):
                    sha_val = spec.get(sha_field)
                    if sha_val is not None and (not isinstance(sha_val, str) or not sha256_re.match(sha_val)):
                        errors.append(
                            f"{rel}: media.{med_key}.{sha_field} must be a 64-character lowercase hex SHA-256 digest"
                        )
                has_parts = "parts" in spec
                parts_valid = False
                if has_parts:
                    parts = spec.get("parts")
                    if not isinstance(parts, list) or not parts:
                        errors.append(f"{rel}: media.{med_key}.parts must be a non-empty array")
                    else:
                        part_errs_before = len(errors)
                        for idx, part in enumerate(parts):
                            p_pfx = f"{rel}: media.{med_key}.parts[{idx}]"
                            if not isinstance(part, dict):
                                errors.append(f"{p_pfx} must be an object")
                                continue
                            p_name = part.get("name")
                            if (
                                not isinstance(p_name, str)
                                or not p_name.strip()
                                or "/" in p_name
                                or "\\" in p_name
                                or p_name in (".", "..")
                                or ".." in p_name
                            ):
                                errors.append(f"{p_pfx}.name={p_name!r} must be a safe non-empty filename")
                            p_url = part.get("url")
                            if not isinstance(p_url, str) or not p_url.startswith("https://"):
                                errors.append(f"{p_pfx}.url must be an https:// URL")
                            p_sha = part.get("sha256")
                            if not isinstance(p_sha, str) or not sha256_re.match(p_sha):
                                errors.append(
                                    f"{p_pfx}.sha256 must be a 64-character lowercase hex SHA-256 digest"
                                )
                        parts_valid = len(errors) == part_errs_before
                if eff_mode in ("raw", "uboot_ext4", "fastboot"):
                    if spec.get("fallback_url") and not spec.get("fallback_sha256"):
                        errors.append(f"{rel}: media.{med_key} defines 'fallback_url' without 'fallback_sha256'")
                    has_image = "image" in spec
                    if has_image:
                        if not isinstance(spec.get("image"), str) or not spec["image"].strip():
                            errors.append(f"{rel}: media.{med_key}.image must be a non-empty string")
                        if not spec.get("sha256") and not has_parts:
                            errors.append(
                                f"{rel}: media.{med_key} ({eff_mode}) declares 'image' without pinned 'sha256'"
                            )
                    elif has_parts:
                        errors.append(
                            f"{rel}: media.{med_key} ({eff_mode}) declares 'parts' without target 'image' filename"
                        )
                    if eff_mode in ("raw", "uboot_ext4") and not has_image and not has_parts and not spec.get("sha256") and not spec.get("fallback_sha256"):
                        errors.append(
                            f"{rel}: media.{med_key} ({eff_mode}) requires pinned 'sha256' (or 'fallback_sha256')"
                        )
                    elif has_parts and not parts_valid and not spec.get("sha256"):
                        pass

        quirks = data.get("quirks")
        if not isinstance(quirks, list):
            errors.append(f"{rel}: 'quirks' must be an array")
        else:
            for q_name in quirks:
                q_file = m_path.parent / "quirks" / f"{q_name}.sh"
                if not q_file.is_file():
                    errors.append(f"{rel}: quirk {q_name!r} missing script {q_file.relative_to(repo_root)}")

    return errors


def check_symlinks(repo_root: Path) -> list[str]:
    errors: list[str] = []
    root_real = repo_root.resolve()

    for dirpath, dirnames, filenames in os.walk(repo_root, followlinks=False):
        dirnames[:] = [d for d in dirnames if d not in IGNORED_DIRS]
        cur_dir = Path(dirpath)
        for entry in list(dirnames) + list(filenames):
            p = cur_dir / entry
            if p.is_symlink():
                rel = p.relative_to(repo_root)
                target = p.resolve()
                if not p.exists():
                    errors.append(f"{rel}: broken symlink (-> {os.readlink(p)})")
                    continue
                if not target.is_relative_to(root_real):
                    errors.append(f"{rel}: symlink escapes repository root (-> {target})")

    return errors


def collect_sh_files(root_dir: Path) -> list[Path]:
    sh_files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root_dir, followlinks=False):
        dirnames[:] = [d for d in dirnames if d not in IGNORED_DIRS]
        for fn in sorted(filenames):
            if fn.endswith(".sh"):
                sh_files.append(Path(dirpath) / fn)
    return sorted(sh_files)


def check_bash_syntax(root_dir: Path, label_root: Path) -> list[str]:
    errors: list[str] = []
    for sh in collect_sh_files(root_dir):
        proc = subprocess.run(
            ["bash", "-n", str(sh)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            rel = sh.relative_to(label_root)
            errors.append(f"{rel}: bash -n failed:\n{proc.stderr.strip()}")
    return errors


def check_shellcheck(root_dir: Path, label_root: Path, external_sources: bool = False) -> list[str]:
    sc_bin = shutil.which("shellcheck")
    if not sc_bin:
        return [
            "shellcheck binary not found on PATH (install with `brew install shellcheck` or `apt-get install shellcheck`)"
        ]

    sh_files = collect_sh_files(root_dir)
    if not sh_files:
        return []

    cmd = [sc_bin]
    if external_sources:
        cmd.append("-x")
    cmd.extend(["-S", "warning"])
    cmd.extend(str(sh.relative_to(label_root)) for sh in sh_files)

    proc = subprocess.run(
        cmd,
        cwd=str(label_root),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        details = (proc.stdout or proc.stderr).strip()
        return [f"shellcheck failed:\n{details}"]
    return []


SUDO_DASH_E_RE = re.compile(
    r"(?<![A-Za-z0-9_/-])sudo\s+"
    r"(?:(?:--[A-Za-z0-9][A-Za-z0-9-]*(?:=\S+)?|-[A-Za-z]+)(?:\s+[^-\s]\S*)?\s+)*"
    r"-[A-Za-z]*E\b"
)


def check_sudo_dash_e(root_dir: Path, label_root: Path) -> list[str]:
    """Reject executable `sudo -E` invocations in shell scripts."""
    errors: list[str] = []
    for sh in collect_sh_files(root_dir):
        if sh.is_symlink():
            continue
        try:
            text = sh.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        rel = sh.relative_to(label_root)
        for lineno, line in enumerate(text.splitlines(), start=1):
            if line.lstrip().startswith("#"):
                continue
            if SUDO_DASH_E_RE.search(line):
                errors.append(
                    f"{rel}:{lineno}: Forbidden 'sudo -E' (use rvdk_sudo_preserve allowlist): {line.strip()}"
                )
    return errors


def check_kit_board_aliases(repo_root: Path) -> list[str]:
    """Verify src/lib/kit.sh (and src/lib/flash.sh) board aliases stay in sync with all src/boards/*/*/media.json manifests."""
    errors: list[str] = []
    kit_path = repo_root / "src" / "lib" / "kit.sh"
    if not kit_path.is_file():
        return ["src/lib/kit.sh not found; cannot validate board alias parity"]

    manifest_paths = sorted(glob.glob(str(repo_root / "src" / "boards" / "*" / "*" / "media.json")))
    if not manifest_paths:
        return ["No board manifests found at src/boards/*/*/media.json"]

    kit_text = kit_path.read_text(encoding="utf-8")

    norm_fn_match = re.search(
        r"^rvdk_normalize_board_id\(\)\s*\{(.*?)^\}",
        kit_text,
        flags=re.MULTILINE | re.DOTALL,
    )
    if norm_fn_match is None:
        return ["lib/kit.sh: missing rvdk_normalize_board_id() definition"]

    norm_aliases: dict[str, str] = {}
    for pat_raw, target in re.findall(
        r"^\s*([^)\n]+)\)\s*\n\s*echo\s+\"([^\"]+)\"\s*;;",
        norm_fn_match.group(1),
        flags=re.MULTILINE,
    ):
        for raw_alias in pat_raw.split("|"):
            alias = raw_alias.strip().lower()
            if alias in ("*/*", "*"):
                continue
            if alias in norm_aliases and norm_aliases[alias] != target:
                errors.append(
                    f"lib/kit.sh: conflicting rvdk_normalize_board_id alias {alias!r}: "
                    f"{norm_aliases[alias]!r} vs {target!r}"
                )
            else:
                norm_aliases[alias] = target

    tag_case_match = re.search(
        r'if \[\[ -n "\$cli_board" \]\]; then.*?case "\$board" in(.*?)^\s*esac',
        kit_text,
        flags=re.MULTILINE | re.DOTALL,
    )
    kit_tag_map: dict[str, str] = {}
    if tag_case_match is None:
        errors.append("lib/kit.sh: missing cli_board -> tag case block in rvdk_kit_resolve()")
    else:
        for line in tag_case_match.group(1).splitlines():
            m_arm = re.match(r"^\s*([^)\n]+)\)\s*(.*?)\s*;;", line)
            if not m_arm:
                continue
            pat_raw, body = m_arm.group(1), m_arm.group(2)
            m_lit = re.search(r'tag="([^"$]+)"', body)
            is_slug_default = 'tag="${board##*/}"' in body
            for raw_b in pat_raw.split("|"):
                b_pat = raw_b.strip().lower()
                if b_pat == "*":
                    continue
                if m_lit:
                    kit_tag_map[b_pat] = m_lit.group(1)
                elif is_slug_default and "/" in b_pat:
                    kit_tag_map[b_pat] = b_pat.split("/", 1)[1]

    soc_case_match = re.search(
        r'elif \[\[ -z "\$soc" && -n "\$board" \]\]; then\s*\n\s*case "\$board" in(.*?)^\s*esac',
        kit_text,
        flags=re.MULTILINE | re.DOTALL,
    )
    kit_soc_map: dict[str, str] = {}
    if soc_case_match is None:
        errors.append("lib/kit.sh: missing board -> soc case block in rvdk_kit_resolve()")
    else:
        for pat_raw, soc_val in re.findall(
            r'^\s*([^)\n]+)\)\s*soc="([^"]+)"\s*;;',
            soc_case_match.group(1),
            flags=re.MULTILINE,
        ):
            for raw_b in pat_raw.split("|"):
                b_pat = raw_b.strip().lower()
                if b_pat != "*":
                    kit_soc_map[b_pat] = soc_val

    dt_fn_match = re.search(
        r"^_rvdk_infer_from_dt_model\(\)\s*\{(.*?)^\}",
        kit_text,
        flags=re.MULTILINE | re.DOTALL,
    )
    dt_triples: set[tuple[str, str, str]] = set()
    if dt_fn_match is None:
        errors.append("lib/kit.sh: missing _rvdk_infer_from_dt_model() definition")
    else:
        for soc_val, board_val, tag_val, _ in re.findall(
            r'echo\s+"([^|"]*)\|([^|"]*)\|([^|"]*)\|([^"]*)"',
            dt_fn_match.group(1),
        ):
            if board_val:
                dt_triples.add((board_val.lower(), tag_val.lower(), soc_val.lower()))

    flash_path = repo_root / "src" / "lib" / "flash.sh"
    flash_aliases: dict[str, str] | None = None
    if flash_path.is_file():
        flash_text = flash_path.read_text(encoding="utf-8")
        m_flash = re.search(r"aliases\s*=\s*\{(.*?)\}", flash_text, flags=re.DOTALL)
        if m_flash is None:
            errors.append("lib/flash.sh: missing aliases dict in _rvdk_flash_resolve_manifest()")
        else:
            flash_aliases = dict(re.findall(r'"([^"]+)"\s*:\s*"([^"]+)"', m_flash.group(1)))
            if flash_aliases != norm_aliases:
                only_kit = sorted(set(norm_aliases.items()) - set(flash_aliases.items()))
                only_flash = sorted(set(flash_aliases.items()) - set(norm_aliases.items()))
                if only_kit:
                    errors.append(
                        f"lib/flash.sh: _rvdk_flash_resolve_manifest aliases missing/mismatched entries from lib/kit.sh: {only_kit}"
                    )
                if only_flash:
                    errors.append(
                        f"lib/flash.sh: _rvdk_flash_resolve_manifest has extra/mismatched aliases absent in lib/kit.sh: {only_flash}"
                    )

    for m_str in manifest_paths:
        m_path = Path(m_str)
        rel = m_path.relative_to(repo_root)
        try:
            data = json.loads(m_path.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001
            continue
        if not isinstance(data, dict):
            continue
        board = str(data.get("board", "")).strip().lower()
        tag = str(data.get("tag", "")).strip().lower()
        soc = str(data.get("soc", "")).strip().lower()
        if not board or not tag or not soc:
            continue

        if norm_aliases.get(board) != board:
            errors.append(
                f"{rel}: board {board!r} is missing or mismatched in lib/kit.sh rvdk_normalize_board_id() "
                f"(got {norm_aliases.get(board)!r})"
            )
        if norm_aliases.get(tag) != board:
            errors.append(
                f"{rel}: tag {tag!r} is missing or mismatched in lib/kit.sh rvdk_normalize_board_id() "
                f"(expected {board!r}, got {norm_aliases.get(tag)!r})"
            )

        if tag_case_match is not None and "/" in board:
            resolved_tag = kit_tag_map.get(board, board.split("/", 1)[1])
            if resolved_tag != tag:
                errors.append(
                    f"{rel}: lib/kit.sh rvdk_kit_resolve() maps {board!r} to tag {resolved_tag!r}, "
                    f"expected {tag!r}"
                )

        if soc_case_match is not None and kit_soc_map.get(board) != soc:
            errors.append(
                f"{rel}: lib/kit.sh rvdk_kit_resolve() maps {board!r} to soc {kit_soc_map.get(board)!r}, "
                f"expected {soc!r}"
            )

        if dt_fn_match is not None and (board, tag, soc) not in dt_triples:
            errors.append(
                f"{rel}: ({board}, {tag}, {soc}) missing from lib/kit.sh _rvdk_infer_from_dt_model()"
            )

        if flash_aliases is not None and (
            flash_aliases.get(board) != board or flash_aliases.get(tag) != board
        ):
            errors.append(
                f"{rel}: board/tag ({board!r}, {tag!r}) out of sync in lib/flash.sh aliases"
            )

    return errors


FORBIDDEN_SUDO_PRESERVE_VARS: frozenset[str] = frozenset(
    {
        "RVDK_ENGINE_DIR",
        "RVDK_BASE_URL",
        "RVDK_REPO_URL",
        "RVDK_BOARDS_DIR",
        "RVDK_ENV_FILE",
        "RVDK_SYSTEMD_UNIT_DIR",
        "RVDK_RELEASE_BASE",
        "RVDK_MIRROR_URL",
        "RVDK_STATE_DIR",
        "RVDK_BACKUP_ROOT",
        "RVDK_KIT_CACHE_FILE",
        "RVDK_MIRRORS_ENV",
        "RVDK_APT_SOURCES_LIST",
        "RVDK_APT_SOURCES_DIR",
        "RVDK_APT_LISTS_DIR",
        "RVDK_OS_RELEASE_FILE",
        "RVDK_CA_BUNDLE",
        "RVDK_P550_PLAT_DRV_BASE",
        "RVDK_PROGBAR_LIB",
        "RVDK_APT_LIB",
        "XDG_CACHE_HOME",
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "BASH_ENV",
        "ENV",
        "PATH",
    }
)


def check_bundle_catalog(repo_root: Path) -> list[str]:
    """Validate src/catalog/bundles.json schema and SHA-256 entries."""
    errors: list[str] = []
    catalog_path = repo_root / "src" / "catalog" / "bundles.json"
    if not catalog_path.is_file():
        errors.append("catalog/bundles.json: missing declarative bundle catalog")
        return errors

    try:
        data = json.loads(catalog_path.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"catalog/bundles.json: invalid JSON ({exc})")
        return errors

    if not isinstance(data, dict):
        errors.append("catalog/bundles.json: root must be a JSON object")
        return errors

    if data.get("schema_version") != 1:
        errors.append(f"catalog/bundles.json: schema_version must be 1, got {data.get('schema_version')!r}")

    release_tag = data.get("release_tag")
    tag_re = re.compile(r"^[A-Za-z0-9._-]+$")
    if not isinstance(release_tag, str) or not tag_re.match(release_tag):
        errors.append(f"catalog/bundles.json: invalid top-level release_tag {release_tag!r}")

    bundles = data.get("bundles")
    if not isinstance(bundles, dict):
        errors.append("catalog/bundles.json: bundles must be a JSON object")
        return errors

    sha256_re = re.compile(r"^[0-9a-f]{64}$")
    for mod_name, versions in bundles.items():
        if not isinstance(mod_name, str) or not mod_name or not isinstance(versions, dict):
            errors.append(f"catalog/bundles.json: module {mod_name!r} must map to an object of versions")
            continue
        for ver, targets in versions.items():
            if not isinstance(ver, str) or not ver or not isinstance(targets, dict):
                errors.append(f"catalog/bundles.json: {mod_name}.{ver} must map to an object of target slugs")
                continue
            for slug, entry in targets.items():
                prefix = f"catalog/bundles.json: bundles.{mod_name}.{ver}.{slug}"
                if not isinstance(slug, str) or not slug or not isinstance(entry, dict):
                    errors.append(f"{prefix} must be a JSON object")
                    continue
                bundle_file = entry.get("bundle")
                if not isinstance(bundle_file, str) or not bundle_file.strip():
                    errors.append(f"{prefix}.bundle must be a non-empty string")
                sha = entry.get("sha256")
                if not isinstance(sha, str) or not sha256_re.match(sha):
                    errors.append(f"{prefix}.sha256 must be a 64-character lowercase hex digest")
                entry_tag = entry.get("release_tag")
                if not isinstance(entry_tag, str) or not tag_re.match(entry_tag):
                    errors.append(f"{prefix}.release_tag must be a valid release tag string")

    return errors


def _extract_allowlist_entries(text: str, pattern: re.Pattern[str]) -> list[str] | None:
    match = pattern.search(text)
    if match is None:
        return None
    tokens: list[str] = []
    for raw_line in match.group(1).splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        tokens.extend(line.split())
    return tokens


def check_sudo_preserve_allowlists(repo_root: Path) -> list[str]:
    """Enforce exact parity across all rvdk_sudo_preserve allowlists and ban steering vars."""
    errors: list[str] = []
    common_path = repo_root / "src" / "lib" / "common.sh"
    if not common_path.is_file():
        errors.append("lib/common.sh: missing canonical _RVDK_SUDO_PRESERVE_ALLOWLIST")
        return errors

    canonical_re = re.compile(
        r"^_RVDK_SUDO_PRESERVE_ALLOWLIST=\(\n(.*?)\n\)",
        flags=re.MULTILINE | re.DOTALL,
    )
    common_entries = _extract_allowlist_entries(common_path.read_text(encoding="utf-8"), canonical_re)
    if common_entries is None or not common_entries:
        errors.append("lib/common.sh: missing or empty _RVDK_SUDO_PRESERVE_ALLOWLIST")
        return errors

    canonical_set = set(common_entries)
    if len(canonical_set) != len(common_entries):
        errors.append("lib/common.sh: _RVDK_SUDO_PRESERVE_ALLOWLIST contains duplicate entries")

    bad_canonical = sorted(canonical_set & FORBIDDEN_SUDO_PRESERVE_VARS)
    if bad_canonical:
        errors.append(
            f"lib/common.sh: _RVDK_SUDO_PRESERVE_ALLOWLIST contains forbidden steering/injection var(s): {bad_canonical}"
        )

    inline_re = re.compile(
        r"^[ \t]*local -a (?:_allow|_allowlist)=\(\n(.*?)\n[ \t]*\)",
        flags=re.MULTILINE | re.DOTALL,
    )
    for sh in collect_sh_files(repo_root):
        rel = sh.relative_to(repo_root)
        if str(rel) == "src/lib/common.sh":
            continue
        text = sh.read_text(encoding="utf-8")
        if "rvdk_sudo_preserve()" not in text:
            continue
        entries = _extract_allowlist_entries(text, inline_re)
        if entries is None:
            if "--preserve-env" in text:
                errors.append(
                    f"{rel}: defines rvdk_sudo_preserve() with --preserve-env but no parsable inline allowlist array"
                )
            continue
        entry_set = set(entries)
        if len(entry_set) != len(entries):
            errors.append(f"{rel}: inline rvdk_sudo_preserve allowlist contains duplicate entries")
        bad_inline = sorted(entry_set & FORBIDDEN_SUDO_PRESERVE_VARS)
        if bad_inline:
            errors.append(
                f"{rel}: inline rvdk_sudo_preserve allowlist contains forbidden steering/injection var(s): {bad_inline}"
            )
        if entry_set != canonical_set:
            missing = sorted(canonical_set - entry_set)
            extra = sorted(entry_set - canonical_set)
            errors.append(
                f"{rel}: inline rvdk_sudo_preserve allowlist out of sync with lib/common.sh "
                f"(missing={missing}, extra={extra})"
            )

    return errors


def check_forbidden_patterns(repo_root: Path) -> list[str]:
    errors: list[str] = []
    self_path = (repo_root / "src" / "tools" / "rvdk_ci.py").resolve()

    for dirpath, dirnames, filenames in os.walk(repo_root, followlinks=False):
        dirnames[:] = [d for d in dirnames if d not in IGNORED_DIRS]
        for fn in sorted(filenames):
            if fn in IGNORED_FILES:
                continue
            p = Path(dirpath) / fn
            if p.is_symlink() or p.suffix.lower() in BINARY_EXTENSIONS:
                continue
            if p.resolve() == self_path:
                continue

            try:
                raw_text = p.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue

            rel = p.relative_to(repo_root)
            promo_masked_text = strip_readme_promo_block(raw_text) if str(rel) == "README.md" else raw_text

            for desc, regex, allow_in_readme_promo in FORBIDDEN_BLEED_PATTERNS:
                haystack = promo_masked_text if allow_in_readme_promo else raw_text
                for lineno, line in enumerate(haystack.splitlines(), start=1):
                    if regex.search(line):
                        errors.append(f"{rel}:{lineno}: {desc}: {line.strip()}")

    return errors


def strip_shebang(content: str) -> str:
    lines = content.splitlines()
    if lines and lines[0].startswith("#!"):
        lines = lines[1:]
    return "\n".join(lines).strip() + "\n"


def render_standalone_script(script_text: str, repo_root: Path) -> str:
    # 1. Expand `# @RVDK_WRAPPER_DISTRO: <distro>` -> `src/os/bootstrap-apt.sh` with default distro baked in
    m_distro = re.search(r"^#\s*@RVDK_WRAPPER_DISTRO:\s*([a-z0-9_-]+)\s*$", script_text, flags=re.MULTILINE)
    if m_distro:
        distro = m_distro.group(1)
        apt_base = (repo_root / "src" / "os" / "bootstrap-apt.sh").read_text(encoding="utf-8")
        script_text = apt_base.replace(
            'DISTRO_FLAVOR="${RVDK_APT_DISTRO_DEFAULT:-auto}"',
            f'DISTRO_FLAVOR="${{RVDK_APT_DISTRO_DEFAULT:-{distro}}}"',
            1,
        )

    # 2. Expand `# @RVDK_WRAPPER_FILE: <rel_path>` -> target script contents
    m_wrap = re.search(r"^#\s*@RVDK_WRAPPER_FILE:\s*(\S+)\s*$", script_text, flags=re.MULTILINE)
    if m_wrap:
        target_rel = m_wrap.group(1)
        target_file = (repo_root / target_rel).resolve()
        if not target_file.is_relative_to(repo_root.resolve()):
            raise ValueError(f"Wrapper target escapes repository root: {target_rel}")
        script_text = target_file.read_text(encoding="utf-8")

    inlined_libs: list[str] = []

    # 3. Expand `# @RVDK_INLINE_LIBS: lib1 lib2 ...`
    def _replace_libs(match: re.Match[str]) -> str:
        libs = match.group(1).split()
        inlined_libs.extend(libs)
        chunks: list[str] = [f"# @RVDK_BUNDLED_LIBS: {' '.join(libs)}"]
        for lib_name in libs:
            lib_file = repo_root / "src" / "lib" / f"{lib_name}.sh"
            if not lib_file.is_file():
                raise FileNotFoundError(f"Missing inline library: {lib_file}")
            body = strip_shebang(lib_file.read_text(encoding="utf-8"))
            chunks.append(f"# --- BEGIN INLINED lib/{lib_name}.sh ---\n{body}# --- END INLINED lib/{lib_name}.sh ---")
        return "\n".join(chunks)

    rendered = re.sub(r"^#\s*@RVDK_INLINE_LIBS:\s*(.+)$", _replace_libs, script_text, flags=re.MULTILINE)

    # 4. Strip dead guarded fallback loader/stub blocks for libraries already inlined above
    for lib_name in inlined_libs:
        guard_var = f"_RVDK_{lib_name.upper()}_SH_LOADED"
        guard_re = re.compile(
            rf'^if \[\[ -z "\$\{{{guard_var}:-\}}" \]\]; then\n(?:^(?!fi[ \t]*$).*$\n)*^fi[ \t]*\n?',
            flags=re.MULTILINE,
        )
        rendered = guard_re.sub("", rendered)

    return rendered


def check_bundled_invariants(out_dir: Path) -> list[str]:
    errors: list[str] = []
    marker = "# --- BEGIN INLINED lib/common.sh ---"
    stub_sig = "rvdk_sync_cold_clock() { :; }"
    for sh in collect_sh_files(out_dir):
        text = sh.read_text(encoding="utf-8")
        if marker in text:
            tail = text.split(marker, 1)[1]
            if stub_sig in tail:
                rel = sh.relative_to(out_dir)
                errors.append(
                    f"{rel}: standalone bundle still defines stub `{stub_sig}` after `{marker}`"
                )
    return errors


def bundle_dist(
    repo_root: Path,
    out_dir: Path,
    skip_shellcheck: bool = False,
    quiet: bool = False,
) -> list[str]:
    out_abs = Path(os.path.abspath(os.path.expanduser(str(out_dir))))
    repo_real = repo_root.resolve()
    out_real = out_abs.resolve()
    home_real = Path.home().resolve()
    forbidden_roots = {
        Path("/private/tmp"),
        Path("/private/var"),
        Path("/private/etc"),
        Path("/var/tmp"),
        Path(tempfile.gettempdir()).resolve(),
    }

    if (
        out_real in (repo_real, home_real)
        or repo_real.is_relative_to(out_real)
        or len(out_abs.parts) <= 2
        or len(out_real.parts) <= 2
        or out_real in forbidden_roots
    ):
        raise ValueError(
            f"Unsafe bundle output directory '{out_real}': refuses repository root, "
            "parent of repository root, $HOME, or top-level/shared system directories."
        )

    if out_real.exists():
        shutil.rmtree(out_real)
    out_real.mkdir(parents=True, exist_ok=True)

    for src_rel, dst_rel in STAGE_ITEMS:
        src = repo_real / src_rel
        if not src.exists():
            continue
        dst = out_real / dst_rel
        if src.is_dir():
            shutil.copytree(src, dst, symlinks=False)
        else:
            shutil.copy2(src, dst, follow_symlinks=True)

    (out_real / "CNAME").write_text("rvdk.drewv-labs.dev\n", encoding="utf-8")
    (out_real / ".nojekyll").write_text("", encoding="utf-8")

    bundled_count = 0
    for dirpath, _, filenames in os.walk(out_real):
        for fn in sorted(filenames):
            if not fn.endswith(".sh"):
                continue
            sh_path = Path(dirpath) / fn
            orig = sh_path.read_text(encoding="utf-8")
            rendered = render_standalone_script(orig, repo_real)
            if rendered != orig:
                sh_path.write_text(rendered, encoding="utf-8")
                bundled_count += 1

    sha_lines: list[str] = []
    for sh_file in collect_sh_files(out_real):
        rel_sh = sh_file.relative_to(out_real).as_posix()
        digest = hashlib.sha256(sh_file.read_bytes()).hexdigest()
        sha_lines.append(f"{digest}  {rel_sh}")
    if sha_lines:
        (out_real / "SHA256SUMS").write_text("\n".join(sha_lines) + "\n", encoding="utf-8")

    if not quiet:
        print(f"[RVDK:BUNDLE] Staged static site in {out_real} ({bundled_count} standalone scripts inlined).")
    errors = check_bundled_invariants(out_real)
    errors.extend(check_sudo_dash_e(out_real, out_real))
    errors.extend(check_bash_syntax(out_real, out_real))
    if not skip_shellcheck:
        errors.extend(check_shellcheck(out_real, out_real, external_sources=False))
    return errors


def run_checks(repo_root: Path, skip_shellcheck: bool = False) -> int:
    all_errors: list[str] = []
    all_errors.extend(check_manifests(repo_root))
    all_errors.extend(check_bundle_catalog(repo_root))
    all_errors.extend(check_kit_board_aliases(repo_root))
    all_errors.extend(check_symlinks(repo_root))
    all_errors.extend(check_bash_syntax(repo_root, repo_root))
    if not skip_shellcheck:
        all_errors.extend(check_shellcheck(repo_root, repo_root, external_sources=True))
    all_errors.extend(check_forbidden_patterns(repo_root))
    all_errors.extend(check_sudo_dash_e(repo_root, repo_root))
    all_errors.extend(check_sudo_preserve_allowlists(repo_root))

    with tempfile.TemporaryDirectory(prefix="rvdk_ci_bundle_") as tmp_dir:
        bundle_errs = bundle_dist(
            repo_root,
            Path(tmp_dir) / "dist",
            skip_shellcheck=skip_shellcheck,
            quiet=True,
        )
        all_errors.extend(f"[bundle] {e}" for e in bundle_errs)

    if all_errors:
        print(f"[RVDK:CI] FAILED with {len(all_errors)} issue(s):", file=sys.stderr)
        for err in all_errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    manifest_cnt = len(glob.glob(str(repo_root / "src" / "boards" / "*" / "*" / "media.json")))
    sc_note = " (ShellCheck skipped)" if skip_shellcheck else ", ShellCheck"
    print(
        f"[RVDK:CI] OK — {manifest_cnt} board manifests, symlinks, source & bundled bash syntax{sc_note}, "
        "and security/agnosticism checks passed."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="RVDK CI validator & static standalone bundler")
    parser.add_argument("--check", action="store_true", help="Run manifest, symlink, syntax, ShellCheck, and security checks")
    parser.add_argument("--bundle-dist", metavar="OUT_DIR", help="Build standalone dereferenced static site into OUT_DIR")
    parser.add_argument("--skip-shellcheck", action="store_true", help="Skip ShellCheck verification")
    args = parser.parse_args()

    if not args.check and not args.bundle_dist:
        parser.print_help()
        return 1

    repo_root = Path(__file__).resolve().parent.parent.parent

    if args.check:
        rc = run_checks(repo_root, skip_shellcheck=args.skip_shellcheck)
        if rc != 0:
            return rc

    if args.bundle_dist:
        out_dir = Path(args.bundle_dist).resolve()
        bundle_errors = bundle_dist(repo_root, out_dir, skip_shellcheck=args.skip_shellcheck)
        if bundle_errors:
            print(f"[RVDK:BUNDLE] FAILED verification with {len(bundle_errors)} issue(s):", file=sys.stderr)
            for err in bundle_errors:
                print(f"  - {err}", file=sys.stderr)
            return 1
        sc_note = "" if args.skip_shellcheck else " and ShellCheck"
        print(f"[RVDK:BUNDLE] OK — all bundled standalone scripts passed bash -n{sc_note}.")

    return 0


if __name__ == "__main__":
    sys.exit(main())
