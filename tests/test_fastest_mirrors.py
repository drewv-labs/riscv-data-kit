"""Unit and behavioral tests for RVDK first-run fastest-mirror probing and GeoDNS NTP."""

from __future__ import annotations

import os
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
            [candidate, "-c", 'printf "%s" "${BASH_VERSINFO[0]}"'],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.isdigit() and int(proc.stdout) >= 4:
            return candidate
    pytest.skip("Bash >= 4.0 is required for RVDK mirror tests")
    raise AssertionError("unreachable")


BASH_BIN = _find_bash()


def _write_exe(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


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


def _install_fake_linux_apt_tools(bin_dir: Path, arch: str = "riscv64") -> None:
    real_uname = shutil.which("uname") or "/usr/bin/uname"
    _write_exe(
        bin_dir / "uname",
        f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-s" ]]; then
    printf 'Linux\\n'
    exit 0
fi
if [[ "${{1:-}}" == "-m" ]]; then
    printf '%s\\n' {shlex.quote(arch)}
    exit 0
fi
exec {shlex.quote(real_uname)} "$@"
""",
    )
    _write_exe(
        bin_dir / "dpkg",
        f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "--print-architecture" ]]; then
    printf '%s\\n' {shlex.quote(arch)}
    exit 0
fi
exit 0
""",
    )
    _write_exe(bin_dir / "apt-get", "#!/usr/bin/env bash\nexit 0\n")


class TestFastestMirrorProbing:
    def test_probe_selects_lowest_latency_valid_signed_inrelease_matching_arch(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _write_exe(
            bin_dir / "curl",
            """#!/usr/bin/env bash
out_file=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out_file="$2"; shift 2 ;;
        -w|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
case "$url" in
    *"mirrors.edge.kernel.org/debian/dists/trixie/InRelease")
        # Fast captive portal HTML (must be rejected despite HTTP 200)
        printf '<html><body>Captive Portal</body></html>\\n' > "$out_file"
        printf '200 0.012000'
        ;;
    *"mirrors.mit.edu/debian/dists/trixie/InRelease")
        # Fast PGP InRelease missing riscv64 architecture (must be rejected for riscv64)
        printf '%s\\n%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Origin: Debian' 'Architectures: amd64 arm64' > "$out_file"
        printf '200 0.020000'
        ;;
    *"ftp.fau.de/debian/dists/trixie/InRelease")
        # Fastest valid signed InRelease supporting riscv64 (expected winner)
        printf '%s\\n%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Origin: Debian' 'Architectures: all amd64 arm64 riscv64' > "$out_file"
        printf '200 0.041000'
        ;;
    *"deb.debian.org/debian/dists/trixie/InRelease")
        printf '%s\\n%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Origin: Debian' 'Architectures: all amd64 arm64 riscv64' > "$out_file"
        printf '200 0.135000'
        ;;
    *)
        printf '404 0.250000'
        exit 22
        ;;
esac
""",
        )

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
rvdk_probe_fastest_mirror debian https dists/trixie/InRelease riscv64
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == "ftp.fau.de/debian 41"

    def test_probe_openwrt_selects_fastest_200(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _write_exe(
            bin_dir / "curl",
            """#!/usr/bin/env bash
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|-w|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
case "$url" in
    *"mirrors.xtom.de/openwrt/releases/")
        printf '200 0.032000'
        ;;
    *"downloads.openwrt.org/releases/")
        printf '200 0.145000'
        ;;
    *)
        exit 28
        ;;
esac
""",
        )

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
rvdk_probe_fastest_mirror openwrt https releases/
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == "mirrors.xtom.de/openwrt 32"

    def test_probe_offline_returns_nonzero(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _write_exe(bin_dir / "curl", "#!/usr/bin/env bash\nexit 7\n")

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
rvdk_probe_fastest_mirror debian https dists/trixie/InRelease riscv64
""",
            env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
        )
        assert proc.returncode != 0
        assert proc.stdout.strip() == ""

    def test_apt_normalize_first_run_probes_caches_pass2_skips_and_reprobe_switches(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _install_fake_linux_apt_tools(bin_dir, arch="riscv64")
        curl_log = tmp_path / "curl.log"
        mode_file = tmp_path / "probe_mode"
        mode_file.write_text("eu\n", encoding="utf-8")

        _write_exe(
            bin_dir / "curl",
            f"""#!/usr/bin/env bash
out_file=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out_file="$2"; shift 2 ;;
        -w|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
printf '%s\\n' "$url" >> {shlex.quote(str(curl_log))}
mode="$(cat {shlex.quote(str(mode_file))})"
if [[ "$mode" == "eu" ]]; then
    case "$url" in
        *"ftp.fau.de/debian/dists/trixie/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.028000'
            exit 0
            ;;
        *"deb.debian.org/debian/dists/trixie/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.140000'
            exit 0
            ;;
        *"mirror.init7.net/debian-security/dists/trixie-security/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.031000'
            exit 0
            ;;
        *"security.debian.org/debian-security/dists/trixie-security/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.160000'
            exit 0
            ;;
    esac
elif [[ "$mode" == "jp" ]]; then
    case "$url" in
        *"ftp.udx.icscoe.jp/Linux/debian/dists/trixie/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.019000'
            exit 0
            ;;
        *"mirrors.xtom.jp/debian-security/dists/trixie-security/InRelease")
            printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: all riscv64' > "$out_file"
            printf '200 0.024000'
            exit 0
            ;;
    esac
fi
exit 22
""",
        )

        apt_dir = tmp_path / "etc" / "apt"
        sources_d = apt_dir / "sources.list.d"
        sources_d.mkdir(parents=True)
        sources_list = apt_dir / "sources.list"
        sources_list.write_text(
            "deb http://mirrors.tuna.tsinghua.edu.cn/debian trixie main contrib non-free non-free-firmware\n"
            "deb https://mirror.iscas.ac.cn/rockos/20250630/rockos-gles/ trixie main\n",
            encoding="utf-8",
        )
        apt_lists = tmp_path / "var" / "lib" / "apt" / "lists"
        apt_lists.mkdir(parents=True)
        (apt_lists / "mirrors.tuna.tsinghua.edu.cn_debian_InRelease").write_text("stale\n", encoding="utf-8")

        os_release = tmp_path / "etc" / "os-release"
        os_release.write_text('ID=debian\nVERSION_CODENAME=trixie\n', encoding="utf-8")
        ca_bundle = tmp_path / "ca.crt"
        ca_bundle.write_text("-----BEGIN CERTIFICATE-----\n", encoding="utf-8")
        mirrors_env = tmp_path / "etc" / "rvdk" / "mirrors.env"
        backup_root = tmp_path / "var" / "lib" / "rvdk" / "backups"

        base_env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_APT_SOURCES_LIST": str(sources_list),
            "RVDK_APT_SOURCES_DIR": str(sources_d),
            "RVDK_APT_LISTS_DIR": str(apt_lists),
            "RVDK_OS_RELEASE_FILE": str(os_release),
            "RVDK_CA_BUNDLE": str(ca_bundle),
            "RVDK_MIRRORS_ENV": str(mirrors_env),
            "RVDK_BACKUP_ROOT": str(backup_root),
        }

        # Pass 1: First run probes fastest EU mirrors, rewrites Debian, appends security, preserves RockOS
        p1 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors
""",
            env=base_env,
        )
        assert p1.returncode == 0, p1.stderr
        assert "Probed fastest HTTPS APT mirror(s):" in p1.stdout
        assert "ftp.fau.de/debian" in p1.stdout
        assert "mirror.init7.net/debian-security" in p1.stdout

        sl_lines = sources_list.read_text(encoding="utf-8").splitlines()
        assert "deb https://ftp.fau.de/debian trixie main contrib non-free non-free-firmware" in sl_lines
        assert "deb https://mirror.iscas.ac.cn/rockos/20250630/rockos-gles/ trixie main" in sl_lines
        assert any("https://mirror.init7.net/debian-security trixie-security" in ln for ln in sl_lines)

        menv_txt = mirrors_env.read_text(encoding="utf-8")
        assert 'RVDK_MIRRORS_PROBED="1"' in menv_txt
        assert 'RVDK_MIRROR_DEBIAN="ftp.fau.de/debian"' in menv_txt
        assert 'RVDK_MIRROR_DEBIAN_SECURITY="mirror.init7.net/debian-security"' in menv_txt
        assert curl_log.is_file() and len(curl_log.read_text(encoding="utf-8").splitlines()) > 0
        assert (backup_root / "apt").is_dir()

        # Pass 2: Strict idempotency — ZERO curl calls, emits [SKIP], preserves active RockOS lists
        curl_log.write_text("", encoding="utf-8")
        (apt_lists / "mirror.iscas.ac.cn_rockos_InRelease").write_text("active-rockos\n", encoding="utf-8")
        p2 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors
""",
            env=base_env,
        )
        assert p2.returncode == 0, p2.stderr
        assert "[SKIP]" in p2.stdout
        assert curl_log.read_text(encoding="utf-8").strip() == ""
        assert (apt_lists / "mirror.iscas.ac.cn_rockos_InRelease").is_file()

        # Pass 3: --reprobe cleanly migrates from EU mirrors -> JP mirrors (mirror-to-mirror rewrite)
        mode_file.write_text("jp\n", encoding="utf-8")
        p3 = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors --reprobe
""",
            env=base_env,
        )
        assert p3.returncode == 0, p3.stderr
        sl_after = sources_list.read_text(encoding="utf-8").splitlines()
        assert "deb https://ftp.udx.icscoe.jp/Linux/debian trixie main contrib non-free non-free-firmware" in sl_after
        assert any("https://mirrors.xtom.jp/debian-security trixie-security" in ln for ln in sl_after)
        assert "deb https://mirror.iscas.ac.cn/rockos/20250630/rockos-gles/ trixie main" in sl_after
        assert 'RVDK_MIRROR_DEBIAN="ftp.udx.icscoe.jp/Linux/debian"' in mirrors_env.read_text(encoding="utf-8")

    def test_apt_normalize_deb822_ubuntu_ports_and_keep_mirrors(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _install_fake_linux_apt_tools(bin_dir, arch="riscv64")
        curl_log = tmp_path / "curl.log"

        _write_exe(
            bin_dir / "curl",
            f"""#!/usr/bin/env bash
out_file=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out_file="$2"; shift 2 ;;
        -w|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
printf '%s\\n' "$url" >> {shlex.quote(str(curl_log))}
case "$url" in
    *"mirrors.mit.edu/ubuntu-ports/dists/resolute/InRelease")
        printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: arm64 riscv64' > "$out_file"
        printf '200 0.022000'
        exit 0
        ;;
    *"ports.ubuntu.com/ubuntu-ports/dists/resolute/InRelease")
        printf '%s\\n%s\\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Architectures: arm64 riscv64' > "$out_file"
        printf '200 0.190000'
        exit 0
        ;;
esac
exit 22
""",
        )

        sources_d = tmp_path / "etc" / "apt" / "sources.list.d"
        sources_d.mkdir(parents=True)
        ubuntu_sources = sources_d / "ubuntu.sources"
        orig_deb822 = (
            "Types: deb\n"
            "URIs: http://ports.ubuntu.com/ubuntu-ports/\n"
            "Suites: resolute resolute-updates\n"
            "Components: main universe\n"
            "Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n"
        )
        ubuntu_sources.write_text(orig_deb822, encoding="utf-8")
        spacemit_list = sources_d / "spacemit.list"
        spacemit_list.write_text("deb https://archive.spacemit.com/k3 resolute main\n", encoding="utf-8")

        os_release = tmp_path / "etc" / "os-release"
        os_release.write_text('ID=ubuntu\nVERSION_CODENAME=resolute\n', encoding="utf-8")
        ca_bundle = tmp_path / "ca.crt"
        ca_bundle.write_text("-----BEGIN CERTIFICATE-----\n", encoding="utf-8")
        mirrors_env = tmp_path / "etc" / "rvdk" / "mirrors.env"
        apt_lists = tmp_path / "var" / "lib" / "apt" / "lists"
        apt_lists.mkdir(parents=True)

        base_env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RVDK_APT_SOURCES_LIST": str(tmp_path / "etc" / "apt" / "sources.list"),
            "RVDK_APT_SOURCES_DIR": str(sources_d),
            "RVDK_APT_LISTS_DIR": str(apt_lists),
            "RVDK_OS_RELEASE_FILE": str(os_release),
            "RVDK_CA_BUNDLE": str(ca_bundle),
            "RVDK_MIRRORS_ENV": str(mirrors_env),
            "RVDK_BACKUP_ROOT": str(tmp_path / "backups"),
        }

        # --keep-mirrors opt-out makes zero probes and zero edits
        p_keep = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors
""",
            env={**base_env, "RVDK_KEEP_VENDOR_MIRRORS": "1"},
        )
        assert p_keep.returncode == 0, p_keep.stderr
        assert not curl_log.exists()
        assert ubuntu_sources.read_text(encoding="utf-8") == orig_deb822
        assert not mirrors_env.exists()

        # First run probes resolute/InRelease and updates Deb822 URIs while preserving trailing slash and SpacemiT PPA
        p_run = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors
""",
            env=base_env,
        )
        assert p_run.returncode == 0, p_run.stderr
        assert "URIs: https://mirrors.mit.edu/ubuntu-ports/" in ubuntu_sources.read_text(encoding="utf-8")
        assert spacemit_list.read_text(encoding="utf-8") == "deb https://archive.spacemit.com/k3 resolute main\n"
        assert 'RVDK_MIRROR_UBUNTU_PORTS="mirrors.mit.edu/ubuntu-ports"' in mirrors_env.read_text(encoding="utf-8")

    def test_first_boot_offline_preserves_sources_and_does_not_stamp(self, tmp_path: Path) -> None:
        bin_dir = tmp_path / "bin"
        _install_fake_linux_apt_tools(bin_dir, arch="riscv64")
        _write_exe(bin_dir / "curl", "#!/usr/bin/env bash\nexit 7\n")

        apt_dir = tmp_path / "etc" / "apt"
        apt_dir.mkdir(parents=True)
        sources_list = apt_dir / "sources.list"
        orig = "deb https://mirrors.edge.kernel.org/debian trixie main\n"
        sources_list.write_text(orig, encoding="utf-8")
        apt_lists = tmp_path / "var" / "lib" / "apt" / "lists"
        apt_lists.mkdir(parents=True)
        sentinel = apt_lists / "existing_InRelease"
        sentinel.write_text("keep\n", encoding="utf-8")
        os_release = tmp_path / "etc" / "os-release"
        os_release.write_text("ID=debian\nVERSION_CODENAME=trixie\n", encoding="utf-8")
        ca_bundle = tmp_path / "ca.crt"
        ca_bundle.write_text("-----BEGIN CERTIFICATE-----\n", encoding="utf-8")
        mirrors_env = tmp_path / "etc" / "rvdk" / "mirrors.env"

        proc = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/apt.sh"
rvdk_apt_normalize_mirrors --first-boot
""",
            env={
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "RVDK_APT_SOURCES_LIST": str(sources_list),
                "RVDK_APT_SOURCES_DIR": str(apt_dir / "sources.list.d"),
                "RVDK_APT_LISTS_DIR": str(apt_lists),
                "RVDK_OS_RELEASE_FILE": str(os_release),
                "RVDK_CA_BUNDLE": str(ca_bundle),
                "RVDK_MIRRORS_ENV": str(mirrors_env),
                "RVDK_BACKUP_ROOT": str(tmp_path / "backups"),
            },
        )
        assert proc.returncode == 0, proc.stderr
        assert "First-boot mirror probe unreachable" in proc.stdout
        assert sources_list.read_text(encoding="utf-8") == orig
        assert sentinel.is_file()
        assert not mirrors_env.exists()

    def test_rvdk_mirrors_cli_status_unprivileged_and_help(self, tmp_path: Path) -> None:
        mirrors_env = tmp_path / "mirrors.env"
        base_env = {"RVDK_MIRRORS_ENV": str(mirrors_env)}

        p_help = _run_bash(f'"{REPO_ROOT}/bootstrap.sh" mirrors --help', env=base_env)
        assert p_help.returncode == 0, p_help.stderr
        assert "sudo rvdk mirrors probe --first-boot" in p_help.stdout

        p_empty = _run_bash(f'"{REPO_ROOT}/bootstrap.sh" mirrors status', env=base_env)
        assert p_empty.returncode == 0, p_empty.stderr
        assert "not yet probed" in p_empty.stdout

        mirrors_env.write_text(
            'RVDK_MIRRORS_PROBED="1"\n'
            'RVDK_MIRRORS_SCHEME="https"\n'
            'RVDK_MIRRORS_PROBED_AT="2026-12-29T18:00:00Z"\n'
            'RVDK_MIRROR_DEBIAN="ftp.fau.de/debian"\n'
            'RVDK_MIRROR_DEBIAN_MS="28"\n',
            encoding="utf-8",
        )
        p_probed = _run_bash(f'"{REPO_ROOT}/bootstrap.sh" mirrors status', env=base_env)
        assert p_probed.returncode == 0, p_probed.stderr
        assert "(probed)" in p_probed.stdout
        assert "https://ftp.fau.de/debian (28ms)" in p_probed.stdout

    def test_no_us_first_hardcoding_in_mirrors_or_ntp(self) -> None:
        for rel in (
            "src/lib/apt.sh",
            "src/lib/common.sh",
            "src/os/bootstrap-apt.sh",
            "src/os/bootstrap-openwrt.sh",
            "src/bsp/starfive/jh7110/bootstrap-debian.sh",
            "install-cli.sh",
        ):
            text = (REPO_ROOT / rel).read_text(encoding="utf-8")
            assert "us.pool.ntp.org" not in text, f"{rel} still hardcodes us.pool.ntp.org"
            assert "us.archive.ubuntu.com" not in text, f"{rel} still hardcodes us.archive.ubuntu.com"
            assert "US-first" not in text, f"{rel} still references US-first"

        apt_os = (REPO_ROOT / "src/os/bootstrap-apt.sh").read_text(encoding="utf-8")
        assert "NTP=0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org" in apt_os
        assert "FallbackNTP=time.cloudflare.com time.google.com" in apt_os

        owrt_os = (REPO_ROOT / "src/os/bootstrap-openwrt.sh").read_text(encoding="utf-8")
        assert 'WANT_OWRT_NTP="0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org time.cloudflare.com"' in owrt_os
