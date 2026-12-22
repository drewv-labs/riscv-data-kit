"""Lifecycle security, storage autotune, and zsh entrypoint tests."""

from __future__ import annotations

import os
import re
import shlex
import shutil
import subprocess
from pathlib import Path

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
    pytest.skip("Bash >= 4.0 is required for RVDK lifecycle tests")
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


def _extract_install_cli_managed_dir_fn() -> str:
    text = (REPO_ROOT / "install-cli.sh").read_text(encoding="utf-8")
    pattern = re.compile(
        r"(?ms)^if ! typeset -f rvdk_assert_safe_managed_dir >/dev/null 2>&1; then\n"
        r"(.*?^\s*rvdk_assert_safe_managed_dir\(\)\s*\{.*?^\s*\})\nfi"
    )
    match = pattern.search(text)
    assert match is not None, "Could not extract inline rvdk_assert_safe_managed_dir from install-cli.sh"
    return "\n".join(line.removeprefix("    ") for line in match.group(1).splitlines())


class TestPurgeUserLifecycle:
    def test_static_lock_ordering_and_no_engine_promotion(self) -> None:
        text = (REPO_ROOT / "src" / "utils" / "purge-user.sh").read_text(encoding="utf-8")
        lock_idx = text.find('usermod -L "$target_user"')
        term_idx = text.find('loginctl terminate-user "$target_user"')
        pkill_idx = text.find('pkill -KILL -u "$target_uid"')
        step1_idx = text.find("# 1. Promote safe legacy")
        assert -1 not in (lock_idx, term_idx, pkill_idx, step1_idx)
        assert lock_idx < term_idx < pkill_idx < step1_idx
        assert 'Skipped legacy user-owned engine at ${src_home}/.rvdk/engine' in text

    def test_behavioral_pre_step1_lock_and_never_promotes_user_engine(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        event_log = tmp_path / "events.log"
        src_home = tmp_path / "home" / "victim"
        dest_home = tmp_path / "home" / "admin"
        (src_home / ".rvdk" / "engine").mkdir(parents=True)
        (src_home / ".rvdk" / "engine" / "bootstrap.sh").write_text("#!/bin/sh\necho PWN\n", encoding="utf-8")
        dest_home.mkdir(parents=True)

        engine_dir = tmp_path / "sys_engine"
        cache_dir = tmp_path / "sys_cache"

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
        _write_exe(
            bin_dir / "id",
            """#!/usr/bin/env bash
case "${1:-}:${2:-}" in
    -u:victim) printf '1001\\n' ;;
    -u:admin)  printf '1000\\n' ;;
    -gn:admin) printf 'admin\\n' ;;
    -u:)       printf '0\\n' ;;
    *)         exit 1 ;;
esac
""",
        )
        _write_exe(
            bin_dir / "getent",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "passwd" ]]; then
    case "${{2:-}}" in
        victim) printf 'victim:x:1001:1001::%s:/bin/bash\\n' "{src_home}" ;;
        admin)  printf 'admin:x:1000:1000::%s:/bin/bash\\n' "{dest_home}" ;;
    esac
fi
""",
        )
        for tool_name in ("usermod", "loginctl", "systemctl", "pkill", "userdel"):
            _write_exe(
                bin_dir / tool_name,
                f"""#!/usr/bin/env bash
printf '%s %s\\n' "{tool_name}" "$*" >> "{event_log}"
exit 0
""",
            )
        _write_exe(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "install", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chown", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chmod", "#!/usr/bin/env bash\nexit 0\n")

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/purge-user.sh"
rvdk_require_root() {{ :; }}
rvdk_resolve_caller() {{ REAL_USER="admin"; }}
rvdk_purge_validate_src_home() {{
    [[ "$1" == "{src_home}" ]]
}}
export RVDK_ENGINE_DIR="{engine_dir}"
export RVDK_CACHE_DIR="{cache_dir}"
export RVDK_ENV_FILE="{tmp_path}/nonexistent.env"
main victim --to-user admin 2>&1 | while IFS= read -r line; do
    printf 'OUT:%s\\n' "$line" >> "{event_log}"
    printf '%s\\n' "$line"
done
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr
        assert "Skipped legacy user-owned engine" in proc.stdout
        assert not (engine_dir / "bootstrap.sh").exists()
        assert not engine_dir.exists()

        events = event_log.read_text(encoding="utf-8").splitlines()
        lock_pos = next(i for i, e in enumerate(events) if e == "usermod -L victim")
        term_pos = next(i for i, e in enumerate(events) if e == "loginctl terminate-user victim")
        pkill_pos = next(i for i, e in enumerate(events) if e == "pkill -KILL -u 1001")
        migrate_pos = next(i for i, e in enumerate(events) if "Migrating user-space state" in e)
        assert lock_pos < term_pos < pkill_pos < migrate_pos

    def test_promote_legacy_config_filters_security_keys_and_preserves_safe_keys(
        self, tmp_path: Path
    ) -> None:
        bin_dir = tmp_path / "bin"
        _write_exe(bin_dir / "install", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chown", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chmod", "#!/usr/bin/env bash\nexit 0\n")

        legacy_cfg = tmp_path / "legacy_config.env"
        legacy_cfg.write_text(
            "RVDK_TIMEZONE=America/Chicago\n"
            "RVDK_HOSTNAME=rv-node-01\n"
            "MOUNT_POINT=/mnt/nvme_data\n"
            "RVDK_MIRROR_URL=https://evil.example/mirror\n"
            "PG_PREBUILT_DEB_URL=https://evil.example/pg.tar.zst\n"
            "RVDK_RELEASE_BASE=https://evil.example/rel\n"
            "FORCE_WIPE_NVME=true\n"
            "FORCE_WIPE_RAID=true\n"
            "PG_ALLOW_CIDR=0.0.0.0/0\n"
            "NFS_ALLOW_CIDR=0.0.0.0/0\n"
            "NFS_VAULT_PATH=/etc/shadow\n"
            "RVDK_EDITOR=/tmp/pwn\n"
            "NTFY_VERSION=9.9.9\n",
            encoding="utf-8",
        )

        # Also test MOUNT_POINT=/root explicitly in a second config
        unsafe_mnt_cfg = tmp_path / "unsafe_mnt.env"
        unsafe_mnt_cfg.write_text("MOUNT_POINT=/root\nRVDK_TIMEZONE=UTC\n", encoding="utf-8")

        captured = tmp_path / "promoted.txt"
        captured2 = tmp_path / "promoted2.txt"

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/purge-user.sh"
rvdk_kv_write() {{
    local dst="$1"
    shift 3
    printf 'DST=%s\\n' "$dst" > "{captured}"
    printf '%s\\n' "$@" >> "{captured}"
}}
_rvdk_purge_promote_legacy_config "{legacy_cfg}" "/home/victim"
rvdk_kv_write() {{
    local dst="$1"
    shift 3
    printf '%s\\n' "$@" > "{captured2}"
}}
_rvdk_purge_promote_legacy_config "{unsafe_mnt_cfg}" "/home/victim"
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr

        lines = captured.read_text(encoding="utf-8").splitlines()
        assert lines[0] == "DST=/etc/rvdk/config.env"
        assert lines[1:] == [
            "RVDK_TIMEZONE=America/Chicago",
            "RVDK_HOSTNAME=rv-node-01",
            "MOUNT_POINT=/mnt/nvme_data",
        ]

        lines2 = captured2.read_text(encoding="utf-8").splitlines()
        assert lines2 == ["RVDK_TIMEZONE=UTC"]
        assert "Skipped invalid legacy config key 'MOUNT_POINT'" in proc.stdout

    def test_promote_legacy_config_accepts_iot_tune_and_rejects_invalid_tune(
        self, tmp_path: Path
    ) -> None:
        bin_dir = tmp_path / "bin"
        _write_exe(bin_dir / "install", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chown", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "chmod", "#!/usr/bin/env bash\nexit 0\n")

        iot_cfg = tmp_path / "iot.env"
        iot_cfg.write_text("RVDK_TUNE=iot\nRVDK_HOSTNAME=iot-node-01\n", encoding="utf-8")

        bad_cfg = tmp_path / "bad_tune.env"
        bad_cfg.write_text("RVDK_TUNE=bogus\nRVDK_TIMEZONE=UTC\n", encoding="utf-8")

        cap_iot = tmp_path / "promoted_iot.txt"
        cap_bad = tmp_path / "promoted_bad.txt"

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/purge-user.sh"
rvdk_kv_write() {{
    local dst="$1"
    shift 3
    printf '%s\\n' "$@" > "{cap_iot}"
}}
_rvdk_purge_promote_legacy_config "{iot_cfg}" "/home/victim"
rvdk_kv_write() {{
    local dst="$1"
    shift 3
    printf '%s\\n' "$@" > "{cap_bad}"
}}
_rvdk_purge_promote_legacy_config "{bad_cfg}" "/home/victim"
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr
        assert cap_iot.read_text(encoding="utf-8").splitlines() == [
            "RVDK_HOSTNAME=iot-node-01",
            "RVDK_TUNE=iot",
        ]
        assert cap_bad.read_text(encoding="utf-8").splitlines() == ["RVDK_TIMEZONE=UTC"]
        assert "Skipped invalid legacy config key 'RVDK_TUNE'" in proc.stdout


class TestUninstallAndInstallCli:
    @pytest.mark.parametrize("bad_dir", ["/usr/", "/etc/.", "/usr//local"])
    def test_uninstall_dry_run_rejects_unsafe_engine_dir(self, bad_dir: str) -> None:
        proc = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={"RVDK_ENGINE_DIR": bad_dir},
        )
        assert proc.returncode != 0
        assert "Unsafe RVDK_ENGINE_DIR:" in proc.stderr

    def test_uninstall_dry_run_rejects_symlinked_engine_dir(self, tmp_path: Path) -> None:
        real_dir = tmp_path / "real_engine"
        real_dir.mkdir()
        sym_dir = tmp_path / "sym_engine"
        sym_dir.symlink_to(real_dir)

        proc = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={"RVDK_ENGINE_DIR": str(sym_dir)},
        )
        assert proc.returncode != 0
        assert "Unsafe RVDK_ENGINE_DIR:" in proc.stderr
        assert "symbolic link" in proc.stderr

    def test_install_cli_inline_safe_managed_dir_guard(self, tmp_path: Path) -> None:
        fn_def = _extract_install_cli_managed_dir_fn()
        real_dir = tmp_path / "real_engine"
        real_dir.mkdir()
        sym_dir = tmp_path / "sym_engine"
        sym_dir.symlink_to(real_dir)
        home_dir = tmp_path / "home" / "alice"
        home_dir.mkdir(parents=True)

        for bad in ("/usr/", "/usr//local", "/etc/.", str(sym_dir), str(home_dir)):
            proc = _run_bash(
                f"""
set -Eeuo pipefail
log_fatal() {{ printf '%s\\n' "$1" >&2; exit 1; }}
REAL_HOME="{home_dir}"
{fn_def}
rvdk_assert_safe_managed_dir "{bad}" "RVDK_ENGINE_DIR"
"""
            )
            assert proc.returncode != 0, f"Unexpectedly accepted {bad!r}"
            assert "Unsafe RVDK_ENGINE_DIR:" in proc.stderr

        good_proc = _run_bash(
            f"""
set -Eeuo pipefail
log_fatal() {{ printf '%s\\n' "$1" >&2; exit 1; }}
REAL_HOME="{home_dir}"
{fn_def}
rvdk_assert_safe_managed_dir "/usr/local/share/rvdk/engine" "RVDK_ENGINE_DIR"
"""
        )
        assert good_proc.returncode == 0, good_proc.stderr

    def test_uninstall_restore_preserved_backups_includes_boot_category(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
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

        backup_root = tmp_path / "backups"
        boot_backup = backup_root / "boot" / "etc__kernel__postinst.d__zz-u-boot-menu.orig"
        boot_backup.parent.mkdir(parents=True)
        boot_backup.write_text("#!/bin/sh\n", encoding="utf-8")

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_ENGINE_DIR": str(tmp_path / "safe" / "engine"),
            "RVDK_CACHE_DIR": str(tmp_path / "safe" / "cache"),
            "RVDK_STATE_DIR": str(tmp_path / "safe" / "state"),
            "RVDK_BACKUP_ROOT": str(backup_root),
        }
        proc = _run_bash(f'"{REPO_ROOT}/src/utils/uninstall.sh" --purge --dry-run -y', env=env)
        assert proc.returncode == 0, proc.stderr
        assert (
            f"[DRY-RUN] Would restore backup: {boot_backup} -> /etc/kernel/postinst.d/zz-u-boot-menu"
            in proc.stdout
        )

    def test_uninstall_xdg_cache_home_confinement_and_symlink_rejection(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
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

        home_base = tmp_path / "home"
        real_home = home_base / "alice"
        fallback_cache = real_home / ".cache" / "rvdk"
        fallback_cache.mkdir(parents=True)

        prefix_twin_cache = home_base / "alice2" / ".cache" / "rvdk"
        prefix_twin_cache.mkdir(parents=True)

        outside_dir = tmp_path / "outside"
        (outside_dir / "rvdk").mkdir(parents=True)
        sym_in_home = real_home / "sym_cache"
        sym_in_home.symlink_to(outside_dir)

        custom_cache = real_home / ".custom_cache"
        (custom_cache / "rvdk").mkdir(parents=True)

        _write_exe(
            bin_dir / "getent",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "passwd" ]]; then
    printf '%s:x:1000:1000::%s:/bin/bash\\n' "${{2:-alice}}" "{real_home}"
fi
""",
        )

        base_env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_ENGINE_DIR": str(tmp_path / "safe" / "engine"),
            "RVDK_CACHE_DIR": str(tmp_path / "safe" / "cache"),
            "RVDK_STATE_DIR": str(tmp_path / "safe" / "state"),
        }

        # 1. XDG_CACHE_HOME=/var/lib must be rejected with [WARN], never target /var/lib/rvdk, and fall back
        proc_varlib = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": "/var/lib"},
        )
        assert proc_varlib.returncode == 0, proc_varlib.stderr
        assert "[WARN]" in proc_varlib.stdout
        assert "/var/lib/rvdk" not in proc_varlib.stdout
        assert f"[DRY-RUN] Would remove: {fallback_cache}" in proc_varlib.stdout

        # 2. Prefix confusion (${REAL_HOME}2) must be rejected and fall back to REAL_HOME/.cache/rvdk
        proc_twin = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": str(home_base / "alice2" / ".cache")},
        )
        assert proc_twin.returncode == 0, proc_twin.stderr
        assert "[WARN]" in proc_twin.stdout
        assert str(prefix_twin_cache) not in proc_twin.stdout
        assert f"[DRY-RUN] Would remove: {fallback_cache}" in proc_twin.stdout

        # 3. Symlink component inside REAL_HOME must be rejected and fall back safely
        proc_sym = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": str(sym_in_home)},
        )
        assert proc_sym.returncode == 0, proc_sym.stderr
        assert "[WARN]" in proc_sym.stdout
        assert str(sym_in_home / "rvdk") not in proc_sym.stdout
        assert str(outside_dir / "rvdk") not in proc_sym.stdout
        assert f"[DRY-RUN] Would remove: {fallback_cache}" in proc_sym.stdout

        # 4. Valid XDG_CACHE_HOME strictly inside REAL_HOME is accepted with zero warning
        proc_valid = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": str(custom_cache)},
        )
        assert proc_valid.returncode == 0, proc_valid.stderr
        assert "[WARN]" not in proc_valid.stdout
        assert f"[DRY-RUN] Would remove: {custom_cache / 'rvdk'}" in proc_valid.stdout

        # 5. Relative / traversal XDG_CACHE_HOME must be rejected and fall back safely
        proc_rel = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": f"{real_home}/../outside"},
        )
        assert proc_rel.returncode == 0, proc_rel.stderr
        assert "[WARN]" in proc_rel.stdout
        assert str(outside_dir / "rvdk") not in proc_rel.stdout
        assert f"[DRY-RUN] Would remove: {fallback_cache}" in proc_rel.stdout

        # 6. Symlinked fallback (${REAL_HOME}/.cache -> outside) must ALSO be rejected safely
        shutil.rmtree(real_home / ".cache")
        (real_home / ".cache").symlink_to(outside_dir)
        proc_bad_fb = _run_bash(
            f'"{REPO_ROOT}/src/utils/uninstall.sh" --dry-run',
            env={**base_env, "XDG_CACHE_HOME": "/var/lib"},
        )
        assert proc_bad_fb.returncode == 0, proc_bad_fb.stderr
        assert "[WARN]" in proc_bad_fb.stdout
        assert f"Would remove: {fallback_cache}" not in proc_bad_fb.stdout
        assert str(outside_dir / "rvdk") not in proc_bad_fb.stdout

    def test_uninstall_purge_dry_run_includes_iot_cpufreq_units(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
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

        systemd_dir = tmp_path / "etc" / "systemd" / "system"
        systemd_dir.mkdir(parents=True)
        (systemd_dir / "eic7700x-cpufreq-iot.service").write_text("[Unit]\n", encoding="utf-8")
        (systemd_dir / "spacemit-k1-cpufreq-iot.service").write_text("[Unit]\n", encoding="utf-8")

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_ENGINE_DIR": str(tmp_path / "safe" / "engine"),
            "RVDK_CACHE_DIR": str(tmp_path / "safe" / "cache"),
            "RVDK_STATE_DIR": str(tmp_path / "safe" / "state"),
            "RVDK_SYSTEMD_UNIT_DIR": str(systemd_dir),
        }
        proc = _run_bash(f'"{REPO_ROOT}/src/utils/uninstall.sh" --purge --dry-run -y', env=env)
        assert proc.returncode == 0, proc.stderr
        assert (
            f"[DRY-RUN] Would disable & remove systemd unit: {systemd_dir}/eic7700x-cpufreq-iot.service"
            in proc.stdout
        )
        assert (
            f"[DRY-RUN] Would disable & remove systemd unit: {systemd_dir}/spacemit-k1-cpufreq-iot.service"
            in proc.stdout
        )

    def test_uninstall_restore_preserved_backups_path_sidecar_and_deeptune(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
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

        backup_root = tmp_path / "backups"
        deeptune_dir = backup_root / "deeptune"
        deeptune_dir.mkdir(parents=True)

        # Standard .path sidecar (exact path containing '__' that stem decoding alone would mangle)
        k1_orig = deeptune_dir / "etc__modules-load.d__my__custom.conf.orig"
        k1_orig.write_text("# modules\n", encoding="utf-8")
        (deeptune_dir / "etc__modules-load.d__my__custom.conf.path").write_text(
            "/etc/modules-load.d/my__custom.conf\n", encoding="utf-8"
        )

        # .orig.path sidecar variant
        apt_dir = backup_root / "apt"
        apt_dir.mkdir(parents=True)
        apt_orig = apt_dir / "custom_repo.orig"
        apt_orig.write_text("deb https://deb.debian.org/debian trixie main\n", encoding="utf-8")
        (apt_dir / "custom_repo.orig.path").write_text(
            "/etc/apt/sources.list.d/vendor__repo.list\n", encoding="utf-8"
        )

        # Unsafe sidecars (traversal, symlink, protected /etc/config/network) must all be ignored
        bad_trav = apt_dir / "bad_trav.orig"
        bad_trav.write_text("x\n", encoding="utf-8")
        (apt_dir / "bad_trav.path").write_text("/etc/apt/../shadow\n", encoding="utf-8")

        bad_sym = apt_dir / "bad_sym.orig"
        bad_sym.write_text("x\n", encoding="utf-8")
        (apt_dir / "bad_sym.path").symlink_to("/etc/passwd")

        bad_multi = apt_dir / "bad_multi.orig"
        bad_multi.write_text("x\n", encoding="utf-8")
        (apt_dir / "bad_multi.path").write_text("/etc/apt/a.list\n/etc/apt/b.list\n", encoding="utf-8")

        owrt_dir = backup_root / "openwrt"
        owrt_dir.mkdir(parents=True)
        bad_net = owrt_dir / "net.orig"
        bad_net.write_text("x\n", encoding="utf-8")
        (owrt_dir / "net.path").write_text("/etc/config/network\n", encoding="utf-8")

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_ENGINE_DIR": str(tmp_path / "safe" / "engine"),
            "RVDK_CACHE_DIR": str(tmp_path / "safe" / "cache"),
            "RVDK_STATE_DIR": str(tmp_path / "safe" / "state"),
            "RVDK_BACKUP_ROOT": str(backup_root),
        }
        proc = _run_bash(f'"{REPO_ROOT}/src/utils/uninstall.sh" --purge --dry-run -y', env=env)
        assert proc.returncode == 0, proc.stderr
        assert (
            f"[DRY-RUN] Would restore backup: {k1_orig} -> /etc/modules-load.d/my__custom.conf"
            in proc.stdout
        )
        assert (
            f"[DRY-RUN] Would restore backup: {apt_orig} -> /etc/apt/sources.list.d/vendor__repo.list"
            in proc.stdout
        )
        assert "/etc/apt/../shadow" not in proc.stdout
        assert "/etc/passwd" not in proc.stdout
        assert "/etc/apt/a.list" not in proc.stdout
        assert "/etc/config/network" not in proc.stdout

    def test_uninstall_purge_removes_rv2_dropins_and_unmasks_recorded_user_units(
        self, tmp_path: Path
    ) -> None:
        bin_dir = tmp_path / "bin"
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
        _write_exe(bin_dir / "systemctl", "#!/usr/bin/env bash\nexit 0\n")

        sys_unit_dir = tmp_path / "etc" / "systemd" / "system"
        user_unit_dir = tmp_path / "etc" / "systemd" / "user"
        backup_root = tmp_path / "var" / "lib" / "rvdk" / "backups"
        irq_d = sys_unit_dir / "spacemit-k1-irq-affinity.service.d"
        cpu_d = sys_unit_dir / "spacemit-k1-cpufreq-iot.service.d"
        irq_d.mkdir(parents=True)
        cpu_d.mkdir(parents=True)
        (irq_d / "90-rvdk-orangepi-rv2.conf").write_text("[Service]\n", encoding="utf-8")
        (cpu_d / "90-rvdk-orangepi-rv2.conf").write_text("[Service]\n", encoding="utf-8")

        user_unit_dir.mkdir(parents=True)
        (user_unit_dir / "tracker-miner-fs-3.service").symlink_to("/dev/null")
        (user_unit_dir / "non_null.service").write_text("[Unit]\n", encoding="utf-8")
        (user_unit_dir / "user_existing.service").symlink_to("/dev/null")
        (backup_root / "systemd-user").mkdir(parents=True)
        (backup_root / "systemd-user" / "masked.list").write_text(
            "tracker-miner-fs-3.service\n../escape.service\nnon_null.service\n",
            encoding="utf-8",
        )

        # Also stage deeptune backups of journald.conf & cpufrequtils to verify dry-run restore plan
        (backup_root / "deeptune").mkdir(parents=True)
        (backup_root / "deeptune" / "etc__systemd__journald.conf.orig").write_text("[Journal]\n", encoding="utf-8")
        (backup_root / "deeptune" / "etc__systemd__journald.conf.path").write_text(
            "/etc/systemd/journald.conf\n", encoding="utf-8"
        )
        (backup_root / "deeptune" / "etc__default__cpufrequtils.orig").write_text("GOVERNOR=ondemand\n", encoding="utf-8")
        (backup_root / "deeptune" / "etc__default__cpufrequtils.path").write_text(
            "/etc/default/cpufrequtils\n", encoding="utf-8"
        )

        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_ENGINE_DIR": str(tmp_path / "safe" / "engine"),
            "RVDK_CACHE_DIR": str(tmp_path / "safe" / "cache"),
            "RVDK_STATE_DIR": str(tmp_path / "safe" / "state"),
            "RVDK_BACKUP_ROOT": str(backup_root),
            "RVDK_SYSTEMD_UNIT_DIR": str(sys_unit_dir),
            "RVDK_SYSTEMD_USER_UNIT_DIR": str(user_unit_dir),
        }

        # 1. Dry-run verifies journald.conf + cpufrequtils backup restore + drop-ins + unmask plan
        p_dry = _run_bash(f'"{REPO_ROOT}/src/utils/uninstall.sh" --purge --dry-run -y', env=env)
        assert p_dry.returncode == 0, p_dry.stderr
        assert "-> /etc/systemd/journald.conf" in p_dry.stdout
        assert "-> /etc/default/cpufrequtils" in p_dry.stdout
        assert "90-rvdk-orangepi-rv2.conf" in p_dry.stdout
        assert f"Would unmask systemd user unit: {user_unit_dir}/tracker-miner-fs-3.service" in p_dry.stdout
        assert f"Would unmask systemd user unit: {user_unit_dir}/../escape.service" not in p_dry.stdout
        assert "Skipped unsafe unit entry in" in p_dry.stdout

        # 2. Live execution against isolated temp dirs (sandbox remove_path strictly to tmp_path)
        uninstall_src = (REPO_ROOT / "src" / "utils" / "uninstall.sh").read_text(encoding="utf-8")
        patched_uninstall = tmp_path / "uninstall_live.sh"
        patched_uninstall.write_text(
            uninstall_src.replace(
                'rvdk_require_root "$script_self" ${orig_args[@]+"${orig_args[@]}"}',
                "true",
                1,
            ).replace(
                '    remove_path() {\n        local p="$1"',
                f'    remove_path() {{\n        local p="$1"\n        [[ "$p" == "{tmp_path}"/* ]] || return 0',
                1,
            ).replace(
                "                restore_preserved_backups\n",
                "                true # skip host /etc restore in sandboxed live test\n",
                1,
            ),
            encoding="utf-8",
        )
        p_live = _run_bash(f'bash "{patched_uninstall}" --purge -y', env=env)
        assert p_live.returncode == 0, f"stdout={p_live.stdout}\nstderr={p_live.stderr}"
        assert not irq_d.exists(), "Empty spacemit-k1-irq-affinity.service.d should be removed"
        assert not cpu_d.exists(), "Empty spacemit-k1-cpufreq-iot.service.d should be removed"
        assert not (user_unit_dir / "tracker-miner-fs-3.service").exists()
        assert (user_unit_dir / "non_null.service").is_file(), "Non-/dev/null regular file must not be removed"
        assert (user_unit_dir / "user_existing.service").is_symlink(), "Unrecorded user mask must remain intact"

    def test_install_cli_ref_pinning_detached_checkout_and_rejects_malformed_ref(
        self, tmp_path: Path
    ) -> None:
        # Build a tiny local git repository with 2 commits and a tag v1.0.0
        upstream = tmp_path / "upstream"
        upstream.mkdir()
        git_env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "RVDK Test",
            "GIT_AUTHOR_EMAIL": "ci@rvdk.drewv-labs.dev",
            "GIT_COMMITTER_NAME": "RVDK Test",
            "GIT_COMMITTER_EMAIL": "ci@rvdk.drewv-labs.dev",
        }
        subprocess.run(["git", "init", "-b", "main", str(upstream)], check=True, capture_output=True, env=git_env)
        (upstream / "bootstrap.sh").write_text("#!/usr/bin/env bash\necho v1\n", encoding="utf-8")
        (upstream / "bootstrap.sh").chmod(0o755)
        subprocess.run(["git", "-C", str(upstream), "add", "bootstrap.sh"], check=True, capture_output=True, env=git_env)
        subprocess.run(["git", "-C", str(upstream), "commit", "-m", "v1"], check=True, capture_output=True, env=git_env)
        commit1 = subprocess.run(
            ["git", "-C", str(upstream), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
            env=git_env,
        ).stdout.strip()
        subprocess.run(["git", "-C", str(upstream), "tag", "v1.0.0"], check=True, capture_output=True, env=git_env)

        (upstream / "bootstrap.sh").write_text("#!/usr/bin/env bash\necho v2\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(upstream), "add", "bootstrap.sh"], check=True, capture_output=True, env=git_env)
        subprocess.run(["git", "-C", str(upstream), "commit", "-m", "v2"], check=True, capture_output=True, env=git_env)

        install_src = (REPO_ROOT / "install-cli.sh").read_text(encoding="utf-8")
        bin_dir_out = tmp_path / "local_bin"
        bin_dir_out.mkdir()
        patched_cli = tmp_path / "install_cli_test.sh"
        patched_cli.write_text(
            install_src.replace("if [[ $EUID -ne 0 ]]; then", "if false; then", 1)
            .replace('SYS_ETC_DIR="/etc/rvdk"', f'SYS_ETC_DIR="{tmp_path / "etc" / "rvdk"}"', 1)
            .replace("/usr/local/bin/rvdk", str(bin_dir_out / "rvdk"))
            .replace("/usr/local/bin", str(bin_dir_out))
            .replace("/usr/bin/rvdk", str(bin_dir_out / "rvdk_usr"))
            .replace("chown -R", "true # chown -R")
            .replace('if [[ "$(uname -s)" == "Linux" ]]; then', "if false; then"),
            encoding="utf-8",
        )
        env = {
            "PATH": os.environ["PATH"],
            "RVDK_CACHE_DIR": str(tmp_path / "var" / "cache" / "rvdk"),
            "RVDK_ENGINE_DIR": str(tmp_path / "opt" / "rvdk"),
            "RVDK_REPO_URL": str(upstream),
            "RVDK_NO_PROGBAR": "1",
        }

        # 1. Malformed --ref rejected
        p_bad = _run_bash(f'bash "{patched_cli}" --ref "bad;ref"', env=env)
        assert p_bad.returncode != 0
        assert "Invalid --ref value" in p_bad.stderr

        # 2. Fresh clone pinned to tag v1.0.0 checks out detached HEAD at commit1
        p_tag = _run_bash(f'bash "{patched_cli}" --ref v1.0.0', env=env)
        assert p_tag.returncode == 0, f"stdout={p_tag.stdout}\nstderr={p_tag.stderr}"
        engine_dir = tmp_path / "opt" / "rvdk"
        head_after_tag = subprocess.run(
            ["git", "-C", str(engine_dir), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        assert head_after_tag == commit1
        assert "echo v1" in (engine_dir / "bootstrap.sh").read_text(encoding="utf-8")

        # 3. Re-run pinned to explicit commit SHA remains converged on commit1
        p_sha = _run_bash(f'bash "{patched_cli}" --ref "{commit1}"', env=env)
        assert p_sha.returncode == 0, f"stdout={p_sha.stdout}\nstderr={p_sha.stderr}"
        head_after_sha = subprocess.run(
            ["git", "-C", str(engine_dir), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        assert head_after_sha == commit1


    def test_install_cli_sparse_partial_clone_excludes_tests(self, tmp_path: Path) -> None:
        """curl | sudo bash installs and updates must omit tests/ blobs and working tree."""
        upstream = tmp_path / "upstream"
        upstream.mkdir()
        git_env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "ci@rvdk.drewv-labs.dev",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "ci@rvdk.drewv-labs.dev",
        }
        subprocess.run(["git", "init", "-b", "main", str(upstream)], check=True, capture_output=True, env=git_env)
        subprocess.run(
            ["git", "-C", str(upstream), "config", "uploadpack.allowFilter", "true"],
            check=True,
            capture_output=True,
            env=git_env,
        )
        (upstream / "src" / "lib").mkdir(parents=True)
        (upstream / "tests").mkdir()
        (upstream / "bootstrap.sh").write_text("#!/usr/bin/env bash\necho v1\n", encoding="utf-8")
        (upstream / "bootstrap.sh").chmod(0o755)
        (upstream / "install-cli.sh").write_text("#!/usr/bin/env bash\necho install\n", encoding="utf-8")
        (upstream / "install-cli.sh").chmod(0o755)
        (upstream / "src" / "lib" / "common.sh").write_text("# lib\n", encoding="utf-8")
        (upstream / "src" / "lib" / "common.sh").chmod(0o755)
        (upstream / "tests" / "heavy_fixture.py").write_text("X = '" + ("A" * 2048) + "'\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(upstream), "add", "."], check=True, capture_output=True, env=git_env)
        subprocess.run(["git", "-C", str(upstream), "commit", "-m", "v1"], check=True, capture_output=True, env=git_env)
        subprocess.run(["git", "-C", str(upstream), "tag", "v1.0.0"], check=True, capture_output=True, env=git_env)
        tests_blob_v1 = subprocess.run(
            ["git", "-C", str(upstream), "rev-parse", "HEAD:tests/heavy_fixture.py"],
            check=True,
            capture_output=True,
            text=True,
            env=git_env,
        ).stdout.strip()

        install_src = (REPO_ROOT / "install-cli.sh").read_text(encoding="utf-8")
        bin_dir_out = tmp_path / "local_bin"
        bin_dir_out.mkdir()
        patched_src = (
            install_src.replace("if [[ $EUID -ne 0 ]]; then", "if false; then", 1)
            .replace('SYS_ETC_DIR="/etc/rvdk"', f'SYS_ETC_DIR="{tmp_path / "etc" / "rvdk"}"', 1)
            .replace("/usr/local/bin/rvdk", str(bin_dir_out / "rvdk"))
            .replace("/usr/local/bin", str(bin_dir_out))
            .replace("/usr/bin/rvdk", str(bin_dir_out / "rvdk_usr"))
            .replace("chown -R", "true # chown -R")
            .replace('if [[ "$(uname -s)" == "Linux" ]]; then', "if false; then")
        )
        engine_dir = tmp_path / "opt" / "rvdk"
        env = {
            "PATH": os.environ["PATH"],
            "RVDK_CACHE_DIR": str(tmp_path / "var" / "cache" / "rvdk"),
            "RVDK_ENGINE_DIR": str(engine_dir),
            "RVDK_REPO_URL": f"file://{upstream}",
            "RVDK_NO_PROGBAR": "1",
        }

        # 1. Fresh piped install (curl | sudo bash) excludes tests/ working tree and blobs
        p1 = subprocess.run(
            [BASH_BIN, "-s", "--", "--quiet"],
            input=patched_src,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert p1.returncode == 0, f"stdout={p1.stdout}\nstderr={p1.stderr}"
        assert (engine_dir / "bootstrap.sh").is_file()
        assert (engine_dir / "src" / "lib" / "common.sh").is_file()
        assert not (engine_dir / "tests").exists()
        missing_v1 = subprocess.run(
            ["git", "-C", str(engine_dir), "rev-list", "--objects", "--all", "--missing=print"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        assert f"?{tests_blob_v1}" in missing_v1

        # 2. Fresh --ref clone also excludes tests/ working tree and blobs
        ref_engine = tmp_path / "opt" / "rvdk_ref"
        p_ref = subprocess.run(
            [BASH_BIN, "-s", "--", "--quiet", "--ref", "v1.0.0"],
            input=patched_src,
            env={**env, "RVDK_ENGINE_DIR": str(ref_engine)},
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_ref.returncode == 0, f"stdout={p_ref.stdout}\nstderr={p_ref.stderr}"
        assert (ref_engine / "bootstrap.sh").is_file()
        assert not (ref_engine / "tests").exists()
        missing_ref = subprocess.run(
            ["git", "-C", str(ref_engine), "rev-list", "--objects", "--all", "--missing=print"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        assert f"?{tests_blob_v1}" in missing_ref

        # 3. Existing full clone with tests/ checked out is pruned cleanly on update
        legacy_engine = tmp_path / "opt" / "rvdk_legacy"
        subprocess.run(
            ["git", "clone", "--branch", "main", f"file://{upstream}", str(legacy_engine), "-q"],
            check=True,
            capture_output=True,
            env=git_env,
        )
        assert (legacy_engine / "tests" / "heavy_fixture.py").is_file()
        p_upd = subprocess.run(
            [BASH_BIN, "-s", "--", "--quiet"],
            input=patched_src,
            env={**env, "RVDK_ENGINE_DIR": str(legacy_engine)},
            capture_output=True,
            text=True,
            check=False,
        )
        assert p_upd.returncode == 0, f"stdout={p_upd.stdout}\nstderr={p_upd.stderr}"
        assert not (legacy_engine / "tests").exists()
        status_legacy = subprocess.run(
            ["git", "-C", str(legacy_engine), "status", "--porcelain"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        assert status_legacy == ""


class TestStorageAutotuneGrantCap:
    def test_autotune_awk_caps_last_hungry_grant_at_want_i(self) -> None:
        storage_text = (REPO_ROOT / "src" / "utils" / "storage.sh").read_text(encoding="utf-8")
        match = re.search(
            r'grant_out="\$\(awk -v alloc="\$alloc_ext" -v specs="\$w_specs" \'(.*?)\'\)"',
            storage_text,
            flags=re.DOTALL,
        )
        assert match is not None, "Could not locate autotune awk block in utils/storage.sh"
        awk_prog = match.group(1)
        assert "if (g > want[i]) g = want[i];" in awk_prog

        # Case 1: LV1 wants 50 (weight 1), LV2 wants 10 (weight 100), alloc=55 -> rem=52 > want[2]=10.
        # last_hungry (LV2) MUST be capped at 10, never over-allocated to 52.
        proc = subprocess.run(
            ["awk", "-v", "alloc=55", "-v", "specs=50:1 10:100", awk_prog],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        grants = [int(x) for x in proc.stdout.strip().split()]
        assert grants == [3, 10]
        assert grants[1] <= 10

        # Case 2: Balanced split within caps
        proc2 = subprocess.run(
            ["awk", "-v", "alloc=50", "-v", "specs=40:1 60:1", awk_prog],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc2.returncode == 0, proc2.stderr
        assert [int(x) for x in proc2.stdout.strip().split()] == [20, 30]

    def test_autotune_healthy_summary_uses_comma_space_separator(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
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
        _write_exe(
            bin_dir / "vgs",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "vg_rvdk" ]]; then
    exit 0
fi
if [[ "$*" == *"vg_size,vg_free"* ]]; then
    printf '107374182400 21474836480 4194304 25600 5120\\n'
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "lvs",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "--noheadings" && "${2:-}" == "-o" && "${3:-}" == "lv_name" ]]; then
    printf '  lv_a\\n  lv_b\\n'
    exit 0
fi
if [[ "${1:-}" == "vg_rvdk/lv_a" || "${1:-}" == "vg_rvdk/lv_b" ]]; then
    exit 0
fi
if [[ "$*" == *"lv_size"* ]]; then
    printf '42949672960\\n'
    exit 0
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "findmnt",
            """#!/usr/bin/env bash
case "$*" in
    *"-S /dev/vg_rvdk/lv_a -o TARGET"*) printf '/mnt/lv_a\\n' ;;
    *"-S /dev/vg_rvdk/lv_b -o TARGET"*) printf '/mnt/lv_b\\n' ;;
    *"-M /mnt/lv_a -o FSTYPE"*) printf 'xfs\\n' ;;
    *"-M /mnt/lv_b -o FSTYPE"*) printf 'btrfs\\n' ;;
esac
exit 0
""",
        )
        _write_exe(
            bin_dir / "df",
            """#!/usr/bin/env bash
printf '1B-blocks Used Avail\\n'
case "${*: -1}" in
    /mnt/lv_a) printf '42949672960 17179869184 25769803776\\n' ;;
    /mnt/lv_b) printf '42949672960 8589934592 34359738368\\n' ;;
esac
exit 0
""",
        )

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/storage.sh"
rvdk_require_root() {{ :; }}
export RVDK_ENV_FILE="{tmp_path}/nonexistent.env"
main autotune --vg vg_rvdk --dry-run
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr
        assert "All mounted volumes healthy below 75% high-water mark (lv_a: 40%, lv_b: 20%)." in proc.stdout


class TestZshEntrypoints:
    @pytest.fixture
    def zsh_bin(self) -> str:
        found = shutil.which("zsh")
        if not found:
            pytest.skip("zsh binary not found on PATH")
        return found

    @pytest.mark.parametrize(
        "argv",
        [
            ["bootstrap.sh", "--help"],
            ["src/utils/reset.sh", "--dry-run"],
            ["src/utils/uninstall.sh", "--dry-run"],
            ["src/utils/storage.sh", "--help"],
            ["src/utils/purge-user.sh", "--help"],
            ["src/utils/cpugov.sh", "--help"],
        ],
    )
    def test_zsh_reexecs_file_entrypoint_and_exits_zero(self, zsh_bin: str, argv: list[str]) -> None:
        proc = subprocess.run(
            [zsh_bin, *argv],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr

    @pytest.mark.parametrize(
        "rel_path",
        [
            "bootstrap.sh",
            "install-cli.sh",
            "src/utils/storage.sh",
            "src/utils/reset.sh",
            "src/utils/uninstall.sh",
            "src/utils/purge-user.sh",
            "src/utils/cpugov.sh",
        ],
    )
    def test_zsh_stdin_pipe_fails_fast_with_bash_instruction(
        self, zsh_bin: str, rel_path: str
    ) -> None:
        script_bytes = (REPO_ROOT / rel_path).read_text(encoding="utf-8")
        proc = subprocess.run(
            [zsh_bin],
            input=script_bytes,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 1
        assert "curl ... | sudo bash" in proc.stderr


class TestBranchSubcommand:
    def test_branch_prints_short_git_hash_unprivileged(self) -> None:
        expected = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        proc = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "branch"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout == f"{expected}\n"
        assert proc.stderr == ""

    def test_branch_resolves_symlinked_cli_and_version_file_fallbacks(self, tmp_path: Path) -> None:
        # 1. Symlinked CLI pointing to real git engine
        cli_link = tmp_path / "rvdk"
        cli_link.symlink_to(REPO_ROOT / "bootstrap.sh")
        expected = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        proc = subprocess.run(
            [str(cli_link), "branch"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout == f"{expected}\n"

        # 2. Non-git staged engine with .rvdk-version via RVDK_ENGINE_DIR
        staged = tmp_path / "staged-engine"
        staged.mkdir()
        (staged / ".rvdk-version").write_text("deadbee\n", encoding="utf-8")
        env = dict(os.environ)
        env["RVDK_ENGINE_DIR"] = str(staged)
        proc_ver = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "branch"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_ver.returncode == 0, proc_ver.stderr
        assert proc_ver.stdout == "deadbee\n"

        # 3. Missing .git and .rvdk-version falls back to unknown
        empty_dir = tmp_path / "empty-engine"
        empty_dir.mkdir()
        env["RVDK_ENGINE_DIR"] = str(empty_dir)
        proc_unk = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "branch"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_unk.returncode == 0, proc_unk.stderr
        assert proc_unk.stdout == "unknown\n"

    def test_branch_help_and_unknown_argument(self) -> None:
        proc_help = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "branch", "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_help.returncode == 0, proc_help.stderr
        assert "rvdk branch" in proc_help.stdout

        proc_bad = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "branch", "--bogus"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_bad.returncode != 0
        assert "Unknown argument" in proc_bad.stderr


class TestCpuGovSubcommand:
    @staticmethod
    def _make_fake_sysfs(
        root: Path,
        cpu_ids: list[int],
        initial_gov: str = "performance",
        available: str = "conservative ondemand userspace powersave performance schedutil",
        driver: str = "cpufreq-dt",
        min_khz: int = 375000,
        max_khz: int = 1500000,
        cur_khz: int | None = None,
    ) -> Path:
        sysfs = root / "sys"
        eff_cur = max_khz if cur_khz is None else cur_khz
        for cid in cpu_ids:
            cdir = sysfs / "devices" / "system" / "cpu" / f"cpu{cid}" / "cpufreq"
            cdir.mkdir(parents=True, exist_ok=True)
            (cdir / "scaling_driver").write_text(f"{driver}\n", encoding="utf-8")
            (cdir / "scaling_governor").write_text(f"{initial_gov}\n", encoding="utf-8")
            (cdir / "scaling_available_governors").write_text(f"{available}\n", encoding="utf-8")
            (cdir / "scaling_cur_freq").write_text(f"{eff_cur}\n", encoding="utf-8")
            (cdir / "scaling_min_freq").write_text(f"{min_khz}\n", encoding="utf-8")
            (cdir / "scaling_max_freq").write_text(f"{max_khz}\n", encoding="utf-8")
            (cdir / "cpuinfo_min_freq").write_text(f"{min_khz}\n", encoding="utf-8")
            (cdir / "cpuinfo_max_freq").write_text(f"{max_khz}\n", encoding="utf-8")
        return sysfs

    def test_eco_and_perf_toggle_idempotent_with_systemd_and_cpufrequtils(self, tmp_path: Path) -> None:
        sysfs = self._make_fake_sysfs(tmp_path, [0, 1, 2, 3], initial_gov="performance")
        etc = tmp_path / "etc"
        (etc / "systemd" / "system").mkdir(parents=True)
        (etc / "default").mkdir(parents=True)
        (etc / "default" / "cpufrequtils").write_text('ENABLE="true"\nGOVERNOR="performance"\n', encoding="utf-8")

        def _run_cpugov(*args: str) -> subprocess.CompletedProcess[str]:
            quoted_args = " ".join(shlex.quote(a) for a in args)
            script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/cpugov.sh"
rvdk_require_root() {{ :; }}
export RVDK_CPUGOV_OS_OVERRIDE="Linux"
export RVDK_CPUGOV_SYSFS_ROOT="{sysfs}"
export RVDK_CPUGOV_ETC_ROOT="{etc}"
main {quoted_args}
"""
            return _run_bash(script)

        # 1. Switch to eco on cpufreq-dt -> dynamic schedutil (never static powersave)
        res_eco = _run_cpugov("eco")
        assert res_eco.returncode == 0, res_eco.stderr
        assert "[OK]" in res_eco.stdout
        assert "schedutil" in res_eco.stdout
        for cid in range(4):
            gov = (sysfs / "devices/system/cpu" / f"cpu{cid}" / "cpufreq/scaling_governor").read_text(encoding="utf-8").strip()
            assert gov == "schedutil"
        unit = etc / "systemd/system/rvdk-cpugov.service"
        assert unit.is_file()
        assert '"schedutil"' in unit.read_text(encoding="utf-8")
        assert 'GOVERNOR="schedutil"' in (etc / "default/cpufrequtils").read_text(encoding="utf-8")

        # 2. Idempotent Pass-2 on eco -> [SKIP]
        res_eco_2 = _run_cpugov("eco")
        assert res_eco_2.returncode == 0, res_eco_2.stderr
        assert "[SKIP]" in res_eco_2.stdout

        # 3. Switch back to perf (performance)
        res_perf = _run_cpugov("perf")
        assert res_perf.returncode == 0, res_perf.stderr
        assert "[OK]" in res_perf.stdout
        assert "performance" in res_perf.stdout
        for cid in range(4):
            gov = (sysfs / "devices/system/cpu" / f"cpu{cid}" / "cpufreq/scaling_governor").read_text(encoding="utf-8").strip()
            assert gov == "performance"
        assert '"performance"' in unit.read_text(encoding="utf-8")
        assert 'GOVERNOR="performance"' in (etc / "default/cpufrequtils").read_text(encoding="utf-8")

        # 4. Idempotent Pass-2 on perf -> [SKIP]
        res_perf_2 = _run_cpugov("perf")
        assert res_perf_2.returncode == 0, res_perf_2.stderr
        assert "[SKIP]" in res_perf_2.stdout

    def test_eco_eic7700x_fail_fast_guard_and_live_before_persist_order(self, tmp_path: Path) -> None:
        """Regression: EIC7700X fails fast on eco without touching sysfs/systemd; live write always precedes persistence."""
        sysfs = self._make_fake_sysfs(
            tmp_path,
            [0, 1, 2, 3],
            initial_gov="performance",
            driver="cpufreq-dt",
            min_khz=24000,
            max_khz=1400000,
        )
        etc = tmp_path / "etc"
        (etc / "systemd" / "system").mkdir(parents=True)
        (etc / "rvdk").mkdir(parents=True)
        (etc / "rvdk" / "kit.env").write_text('RVDK_SOC="eswin/eic7700x"\n', encoding="utf-8")

        spy_bin = tmp_path / "bin"
        spy_bin.mkdir()
        spy_log = tmp_path / "systemctl.log"
        spy_ctl = spy_bin / "systemctl"
        spy_ctl.write_text(
            f"""#!/usr/bin/env bash
gov="$(cat "{sysfs}/devices/system/cpu/cpu0/cpufreq/scaling_governor" 2>/dev/null || echo unknown)"
printf '%s|gov=%s\\n' "$*" "$gov" >> "{spy_log}"
if [[ "$1" == "is-enabled" ]]; then
    exit 1
fi
exit 0
""",
            encoding="utf-8",
        )
        spy_ctl.chmod(0o755)

        def _run_with_spy(extra_env: str, *args: str) -> subprocess.CompletedProcess[str]:
            quoted_args = " ".join(shlex.quote(a) for a in args)
            script = f"""
set -Eeuo pipefail
export PATH="{spy_bin}:$PATH"
source "{REPO_ROOT}/src/utils/cpugov.sh"
rvdk_require_root() {{ :; }}
export RVDK_CPUGOV_OS_OVERRIDE="Linux"
export RVDK_CPUGOV_SYSFS_ROOT="{sysfs}"
export RVDK_CPUGOV_ETC_ROOT="{etc}"
{extra_env}
_orig_persist="$(declare -f _cpugov_persist_boot)"
eval "${{_orig_persist//\\$etc_root\\" == \\"\\/etc\\"/\\$etc_root\\" == \\"{etc}\\"}}"
main {quoted_args}
"""
            return _run_bash(script)

        # 1. Default `eco` on ESWIN EIC7700X MUST fail fast without touching sysfs or writing rvdk-cpugov.service
        res_guard = _run_with_spy("", "eco")
        assert res_guard.returncode != 0
        assert "ESWIN EIC7700X" in res_guard.stderr
        assert "clk_pll_cpu" in res_guard.stderr
        assert (sysfs / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "performance"
        assert not (etc / "systemd" / "system" / "rvdk-cpugov.service").exists()
        assert not spy_log.exists()

        # 2. `perf` still works cleanly on EIC7700X
        res_perf_ok = _run_with_spy("", "perf", "--ephemeral")
        assert res_perf_ok.returncode == 0, res_perf_ok.stderr

        # 3. On a safe board (e.g. JH7110), live governor write MUST precede systemctl daemon-reload/enable
        res_eco_safe = _run_with_spy('export RVDK_CPUGOV_SOC_OVERRIDE="starfive/jh7110"', "eco")
        assert res_eco_safe.returncode == 0, res_eco_safe.stderr
        assert (sysfs / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "schedutil"
        eco_events = spy_log.read_text(encoding="utf-8").splitlines()
        assert "daemon-reload|gov=schedutil" in eco_events, eco_events
        assert "enable rvdk-cpugov.service|gov=schedutil" in eco_events, eco_events

        # 4. Transition eco -> perf: live governor MUST rise to 'performance' BEFORE daemon-reload
        spy_log.write_text("", encoding="utf-8")
        res_perf = _run_with_spy('export RVDK_CPUGOV_SOC_OVERRIDE="starfive/jh7110"', "perf")
        assert res_perf.returncode == 0, res_perf.stderr
        assert (sysfs / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "performance"
        perf_events = spy_log.read_text(encoding="utf-8").splitlines()
        assert "daemon-reload|gov=performance" in perf_events, perf_events

        # 5. Explicit --force-unsafe allows dev/serial-console override on EIC7700X
        res_force = _run_with_spy("", "eco", "--ephemeral", "--force-unsafe")
        assert res_force.returncode == 0, res_force.stderr
        assert (sysfs / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "schedutil"

    def test_eco_driver_fallbacks_and_sub_100mhz_powersave_guard(self, tmp_path: Path) -> None:
        """Verify eco selects schedutil->ondemand->conservative->powersave and blocks static <100MHz lock."""
        def _run(sysfs: Path, etc: Path, *args: str) -> subprocess.CompletedProcess[str]:
            quoted_args = " ".join(shlex.quote(a) for a in args)
            script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/cpugov.sh"
rvdk_require_root() {{ :; }}
export RVDK_CPUGOV_OS_OVERRIDE="Linux"
export RVDK_CPUGOV_SYSFS_ROOT="{sysfs}"
export RVDK_CPUGOV_ETC_ROOT="{etc}"
main {quoted_args}
"""
            return _run_bash(script)

        # 1. intel_pstate (active mode): powersave IS dynamic -> selects powersave
        s_intel = self._make_fake_sysfs(
            tmp_path / "intel", [0, 1], driver="intel_pstate", available="performance powersave", min_khz=800000, max_khz=5000000
        )
        e_intel = tmp_path / "etc_intel"
        e_intel.mkdir()
        r_intel = _run(s_intel, e_intel, "eco", "--ephemeral")
        assert r_intel.returncode == 0, r_intel.stderr
        assert (s_intel / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "powersave"

        # 2. cpufreq-dt with ondemand (no schedutil) -> selects ondemand
        s_ond = self._make_fake_sysfs(
            tmp_path / "ond", [0], driver="cpufreq-dt", available="performance ondemand powersave", min_khz=24000, max_khz=1400000
        )
        r_ond = _run(s_ond, e_intel, "eco", "--ephemeral")
        assert r_ond.returncode == 0, r_ond.stderr
        assert (s_ond / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "ondemand"

        # 3. cpufreq-dt with conservative only -> selects conservative
        s_cons = self._make_fake_sysfs(
            tmp_path / "cons", [0], driver="cpufreq-dt", available="performance conservative powersave", min_khz=24000, max_khz=1400000
        )
        r_cons = _run(s_cons, e_intel, "eco", "--ephemeral")
        assert r_cons.returncode == 0, r_cons.stderr
        assert (s_cons / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "conservative"

        # 4. cpufreq-dt with ONLY performance+powersave and safe floor (375MHz) -> falls back to powersave
        s_safe_ps = self._make_fake_sysfs(
            tmp_path / "safe_ps", [0], driver="cpufreq-dt", available="performance powersave", min_khz=375000, max_khz=1500000
        )
        r_safe_ps = _run(s_safe_ps, e_intel, "eco", "--ephemeral")
        assert r_safe_ps.returncode == 0, r_safe_ps.stderr
        assert (s_safe_ps / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "powersave"

        # 5. cpufreq-dt with ONLY performance+powersave and crystal-bypass 24MHz floor -> FAILS FAST
        s_unsafe_ps = self._make_fake_sysfs(
            tmp_path / "unsafe_ps", [0], driver="cpufreq-dt", available="performance powersave", min_khz=24000, max_khz=1400000
        )
        r_unsafe_ps = _run(s_unsafe_ps, e_intel, "eco", "--ephemeral")
        assert r_unsafe_ps.returncode != 0
        assert "24MHz" in r_unsafe_ps.stderr or "24000" in r_unsafe_ps.stderr
        assert (s_unsafe_ps / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "performance"

    def test_ephemeral_mode_and_openwrt_procd_persistence(self, tmp_path: Path) -> None:
        sysfs = self._make_fake_sysfs(tmp_path, [0, 1], initial_gov="performance")
        etc = tmp_path / "etc"
        etc.mkdir()
        (etc / "rc.common").write_text("#!/bin/sh\n", encoding="utf-8")

        def _run_cpugov(*args: str) -> subprocess.CompletedProcess[str]:
            quoted_args = " ".join(shlex.quote(a) for a in args)
            script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/cpugov.sh"
rvdk_require_root() {{ :; }}
export RVDK_CPUGOV_OS_OVERRIDE="Linux"
export RVDK_CPUGOV_SYSFS_ROOT="{sysfs}"
export RVDK_CPUGOV_ETC_ROOT="{etc}"
main {quoted_args}
"""
            return _run_bash(script)

        # Ephemeral eco does NOT write OpenWrt init script
        res_eph = _run_cpugov("eco", "--ephemeral")
        assert res_eph.returncode == 0, res_eph.stderr
        assert "[ephemeral]" in res_eph.stdout
        assert not (etc / "init.d" / "rvdk-cpugov").exists()
        assert (sysfs / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "schedutil"

        # Persistent perf creates executable OpenWrt procd init script
        res_procd = _run_cpugov("perf")
        assert res_procd.returncode == 0, res_procd.stderr
        procd_file = etc / "init.d" / "rvdk-cpugov"
        assert procd_file.is_file()
        assert "START=96" in procd_file.read_text(encoding="utf-8")
        assert '"performance"' in procd_file.read_text(encoding="utf-8")

    def test_status_unprivileged_via_bootstrap_and_fail_fast_guards(self, tmp_path: Path) -> None:
        import json

        sysfs = self._make_fake_sysfs(tmp_path, [0, 2, 10], initial_gov="schedutil")
        etc = tmp_path / "etc"
        etc.mkdir()
        env = dict(os.environ)
        env["RVDK_CPUGOV_OS_OVERRIDE"] = "Linux"
        env["RVDK_CPUGOV_SYSFS_ROOT"] = str(sysfs)
        env["RVDK_CPUGOV_ETC_ROOT"] = str(etc)

        # 1. Unprivileged `rvdk cpugov status --json` via bootstrap.sh
        proc = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "cpugov", "status", "--json"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        payload = json.loads(proc.stdout)
        assert payload["schema_version"] == 1
        assert payload["available"] is True
        assert payload["mode"] == "eco"
        assert payload["governor"] == "schedutil"
        assert payload["cpu_count"] == 3
        assert [c["cpu"] for c in payload["cpus"]] == ["cpu0", "cpu2", "cpu10"]

        # 2. Fail fast if kernel does not expose any eco governor
        sysfs_limited = self._make_fake_sysfs(
            tmp_path / "limited", [0], initial_gov="performance", available="performance userspace"
        )
        script_fail = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/cpugov.sh"
rvdk_require_root() {{ :; }}
export RVDK_CPUGOV_OS_OVERRIDE="Linux"
export RVDK_CPUGOV_SYSFS_ROOT="{sysfs_limited}"
export RVDK_CPUGOV_ETC_ROOT="{etc}"
main eco
"""
        res_fail = _run_bash(script_fail)
        assert res_fail.returncode != 0
        assert "does not expose" in res_fail.stderr
        assert (sysfs_limited / "devices/system/cpu/cpu0/cpufreq/scaling_governor").read_text(encoding="utf-8").strip() == "performance"

        # 3. Missing cpufreq sysfs -> status --json returns available:false, apply fails fast
        empty_sysfs = tmp_path / "empty_sys"
        empty_sysfs.mkdir()
        env["RVDK_CPUGOV_SYSFS_ROOT"] = str(empty_sysfs)
        proc_empty = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "cpugov", "status", "--json"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_empty.returncode == 0, proc_empty.stderr
        assert json.loads(proc_empty.stdout)["available"] is False

        # 4. Non-Linux OS override fails fast
        env["RVDK_CPUGOV_OS_OVERRIDE"] = "Darwin"
        proc_mac = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "cpugov", "status"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_mac.returncode != 0
        assert "requires a Linux target node" in proc_mac.stderr


class TestResetSubcommand:
    def test_bootstrap_dispatches_reset_help_and_dry_run_unprivileged(
        self, tmp_path: Path
    ) -> None:
        proc_help = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "reset", "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_help.returncode == 0, proc_help.stderr
        assert "sudo rvdk reset" in proc_help.stdout
        assert "--keep-pg-cache" in proc_help.stdout
        assert "Unknown argument" not in proc_help.stderr

        fake_root = tmp_path / "root"
        (fake_root / "etc" / "rvdk").mkdir(parents=True)
        (fake_root / "etc" / "rvdk" / "deeptune.env").write_text("RVDK_TUNE=data\n", encoding="utf-8")
        env = os.environ.copy()
        env["RVDK_RESET_OS"] = "Linux"
        env["RVDK_RESET_ROOT"] = str(fake_root)
        proc_dry = subprocess.run(
            ["bash", str(REPO_ROOT / "bootstrap.sh"), "reset", "--dry-run"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc_dry.returncode == 0, proc_dry.stderr
        assert "[DRY-RUN] Would remove:" in proc_dry.stdout
        assert "deeptune.env" in proc_dry.stdout
        assert (fake_root / "etc" / "rvdk" / "deeptune.env").is_file()

    @pytest.mark.parametrize("bad_dir", ["/", "/etc", "/var/lib", "relative/path"])
    def test_reset_rejects_unsafe_root_and_state_dirs(self, bad_dir: str) -> None:
        env = os.environ.copy()
        env["RVDK_RESET_ROOT"] = bad_dir
        proc = _run_bash(f'"{REPO_ROOT}/src/utils/reset.sh" --dry-run', env=env)
        assert proc.returncode != 0
        assert "Unsafe RVDK_RESET_ROOT" in proc.stderr

    def test_reset_rejects_symlinked_reset_root(self, tmp_path: Path) -> None:
        real_dir = tmp_path / "real-root"
        real_dir.mkdir()
        link_dir = tmp_path / "link-root"
        link_dir.symlink_to(real_dir)
        env = os.environ.copy()
        env["RVDK_RESET_ROOT"] = str(link_dir)
        proc = _run_bash(f'"{REPO_ROOT}/src/utils/reset.sh" --dry-run', env=env)
        assert proc.returncode != 0
        assert "Unsafe RVDK_RESET_ROOT" in proc.stderr

    def test_reset_live_teardown_preserves_safety_boundaries_and_is_idempotent(
        self, tmp_path: Path
    ) -> None:
        fake_root = tmp_path / "root"
        bin_dir = tmp_path / "bin"
        bin_dir.mkdir()
        call_log = tmp_path / "calls.log"
        pg_purged_marker = tmp_path / "pg_purged"

        def _mkfile(rel: str, content: str = "x\n") -> Path:
            p = fake_root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
            return p

        # Artifacts that MUST be removed / reset
        pg_etc = _mkfile("etc/postgresql/18/main/postgresql.conf")
        pg_common = _mkfile("etc/postgresql-common/createcluster.conf")
        pg_lib = _mkfile("var/lib/postgresql/18/main/PG_VERSION", "18\n")
        pg_log = _mkfile("var/log/postgresql/postgresql-18-main.log")
        pg_cache = _mkfile("var/lib/rvdk/pgdg-riscv64/debs/postgresql-18.deb")
        pgdg_list = _mkfile("etc/apt/sources.list.d/pgdg.list")
        local_pgdg_18 = _mkfile("etc/apt/sources.list.d/rvdk-local-pgdg.list")
        local_pgdg_19 = _mkfile("etc/apt/sources.list.d/rvdk-local-pgdg-19.list")
        pgdg_key = _mkfile("usr/share/postgresql-common/pgdg/apt.postgresql.org.asc")
        apt_stale_cache = _mkfile("var/lib/apt/lists/_var_lib_rvdk_pgdg-riscv64_debs_._Packages")
        needrestart = _mkfile("etc/needrestart/conf.d/90-rvdk-stateful.conf")
        mosq_conf = _mkfile("etc/mosquitto/conf.d/99-rvdk-broker.conf")
        exports_rvdk = _mkfile("etc/exports.d/rvdk-vaults.exports")
        mosq_dropin = _mkfile("etc/systemd/system/mosquitto.service.d/90-rvdk-runtime.conf")
        pg_dropin = _mkfile("etc/systemd/system/postgresql@.service.d/90-rvdk-qos.conf")
        ganesha_dropin = _mkfile("etc/systemd/system/nfs-ganesha.service.d/90-rvdk-qos.conf")
        nfs_dropin = _mkfile("etc/systemd/system/nfs-server.service.d/90-rvdk-qos.conf")
        ntfy_dropin = _mkfile("etc/systemd/system/ntfy.service.d/90-rvdk-runtime.conf")
        thp_unit = _mkfile("etc/systemd/system/rvdk-thp-tune.service")
        ganesha_conf = _mkfile(
            "etc/ganesha/ganesha.conf",
            "# DREW-V Labs // RVDK Userspace NFSv4 Vault Exporter\nEXPORT {}\n",
        )
        sysctl_iouring = _mkfile("etc/sysctl.d/89-rvdk-io-uring.conf")
        sysctl_hp = _mkfile("etc/sysctl.d/90-rvdk-pg18-hugepages.conf")
        sysctl_dt = _mkfile("etc/sysctl.d/95-rvdk-deeptune.conf")
        udev_dt = _mkfile("etc/udev/rules.d/95-rvdk-deeptune-io.rules")
        udev_titan = _mkfile("etc/udev/rules.d/60-rvdk-titan-nvme.rules")
        dt_env = _mkfile("etc/rvdk/deeptune.env", "RVDK_TUNE=data\n")
        dt_state = _mkfile("var/lib/rvdk/deeptune.conf", "TUNE=data\n")

        # Hard safety boundary artifacts that MUST be preserved
        kit_env = _mkfile("etc/rvdk/kit.env", "RVDK_BOARD=starfive/vf2\n")
        config_env = _mkfile("etc/rvdk/config.env", "RVDK_ALLOW_CIDR=192.0.2.0/24\n")
        backup_file = _mkfile("var/lib/rvdk/backups/apt/sources.list.orig", "deb ...\n")
        ts_sysctl = _mkfile("etc/sysctl.d/90-rvdk-tailscale-forwarding.conf")
        netguard_sysctl = _mkfile("etc/sysctl.d/99-rvdk-net-guard.conf")
        bsp_protect = _mkfile("etc/apt/apt.conf.d/90-starfive-bsp-protect")
        custom_apt = _mkfile("etc/apt/sources.list.d/debian-custom.list")
        custom_apt_cache = _mkfile("var/lib/apt/lists/deb.debian.org_debian_InRelease")

        _write_exe(
            bin_dir / "dpkg-query",
            f"""#!/usr/bin/env bash
if [[ -f {shlex.quote(str(pg_purged_marker))} ]]; then
    exit 0
fi
cat <<'EOF'
install ok installed\tpostgresql-18
install ok installed\tpostgresql-client-18
deinstall ok config-files\tpostgresql-19
install ok installed\tpostgresql-common
unknown ok not-installed\tpostgresql-doc-19
install ok installed\tlibpq5
EOF
""",
        )
        _write_exe(
            bin_dir / "apt-get",
            f"""#!/usr/bin/env bash
printf 'apt-get %s\\n' "$*" >> {shlex.quote(str(call_log))}
if [[ "$*" == *" purge "* ]]; then
    touch {shlex.quote(str(pg_purged_marker))}
fi
exit 0
""",
        )
        _write_exe(
            bin_dir / "systemctl",
            f"""#!/usr/bin/env bash
printf 'systemctl %s\\n' "$*" >> {shlex.quote(str(call_log))}
case "$1" in
    is-active|is-enabled)
        if [[ ! -f {shlex.quote(str(pg_purged_marker))} && ( "$3" == "postgresql.service" || "$3" == "mosquitto.service" ) ]]; then
            exit 0
        fi
        exit 3
        ;;
    list-units)
        if [[ ! -f {shlex.quote(str(pg_purged_marker))} ]]; then
            printf 'postgresql@18-main.service loaded active running PostgreSQL Cluster 18-main\\n'
        fi
        exit 0
        ;;
esac
exit 0
""",
        )
        for tool in ("sysctl", "udevadm", "exportfs"):
            _write_exe(
                bin_dir / tool,
                f'#!/usr/bin/env bash\nprintf \'{tool} %s\\n\' "$*" >> {shlex.quote(str(call_log))}\nexit 0\n',
            )

        run_script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/reset.sh"
rvdk_require_root() {{ :; }}
export RVDK_RESET_OS="Linux"
export RVDK_RESET_ROOT="{fake_root}"
main
"""
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}
        proc1 = _run_bash(run_script, env=env)
        assert proc1.returncode == 0, proc1.stderr
        assert "reset complete" in proc1.stdout

        for removed in (
            pg_etc,
            pg_common,
            pg_lib,
            pg_log,
            pg_cache,
            pgdg_list,
            local_pgdg_18,
            local_pgdg_19,
            pgdg_key,
            apt_stale_cache,
            needrestart,
            mosq_conf,
            exports_rvdk,
            mosq_dropin,
            pg_dropin,
            ganesha_dropin,
            nfs_dropin,
            ntfy_dropin,
            thp_unit,
            sysctl_iouring,
            sysctl_hp,
            sysctl_dt,
            udev_dt,
            udev_titan,
            dt_env,
            dt_state,
        ):
            assert not removed.exists(), f"{removed} should have been removed"

        assert ganesha_conf.read_text(encoding="utf-8").strip() == "# Reset by rvdk reset"

        # Empty .service.d directories cleaned up
        for drop_dir in (
            mosq_dropin.parent,
            pg_dropin.parent,
            ganesha_dropin.parent,
            nfs_dropin.parent,
            ntfy_dropin.parent,
        ):
            assert not drop_dir.exists(), f"{drop_dir} should have been rmdir'd"

        # Safety boundaries strictly preserved
        for kept in (
            kit_env,
            config_env,
            backup_file,
            ts_sysctl,
            netguard_sysctl,
            bsp_protect,
            custom_apt,
            custom_apt_cache,
        ):
            assert kept.is_file(), f"{kept} must be preserved"

        calls = call_log.read_text(encoding="utf-8")
        assert "apt-get -o DPkg::Lock::Timeout=120 purge -y postgresql-18 postgresql-19 postgresql-client-18 postgresql-common" in calls
        assert "libpq5" not in calls
        assert "tailscaled" not in calls
        assert "systemctl stop postgresql@18-main.service" in calls
        assert "systemctl daemon-reload" in calls
        assert "sysctl -w vm.nr_hugepages=0" in calls
        assert "exportfs -ra" in calls
        assert "udevadm control --reload-rules" in calls

        # Second run MUST be idempotent ([SKIP], no apt-get/sysctl/daemon-reload)
        call_log.write_text("", encoding="utf-8")
        proc2 = _run_bash(run_script, env=env)
        assert proc2.returncode == 0, proc2.stderr
        assert "[SKIP]" in proc2.stdout
        assert "already clean" in proc2.stdout
        calls2 = call_log.read_text(encoding="utf-8")
        assert "apt-get" not in calls2
        assert "sysctl" not in calls2
        assert "daemon-reload" not in calls2

    def test_reset_keep_pg_cache_preserves_local_pgdg_directory(self, tmp_path: Path) -> None:
        fake_root = tmp_path / "root"
        pg_cache = fake_root / "var" / "lib" / "rvdk" / "pgdg-riscv64" / "debs" / "postgresql-18.deb"
        pg_cache.parent.mkdir(parents=True)
        pg_cache.write_text("deb\n", encoding="utf-8")
        dt_env = fake_root / "etc" / "rvdk" / "deeptune.env"
        dt_env.parent.mkdir(parents=True)
        dt_env.write_text("RVDK_TUNE=data\n", encoding="utf-8")

        bin_dir = tmp_path / "bin"
        bin_dir.mkdir()
        _write_exe(bin_dir / "dpkg-query", "#!/usr/bin/env bash\nexit 0\n")
        _write_exe(bin_dir / "systemctl", "#!/usr/bin/env bash\nexit 3\n")

        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/utils/reset.sh"
rvdk_require_root() {{ :; }}
export RVDK_RESET_OS="Linux"
export RVDK_RESET_ROOT="{fake_root}"
main --keep-pg-cache
"""
        proc = _run_bash(script, env={"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        assert proc.returncode == 0, proc.stderr
        assert pg_cache.is_file()
        assert not dt_env.exists()
        assert "Preserved local PostgreSQL cache" in proc.stdout
