"""Regression tests for PostgreSQL 18.7 io_uring and PostgreSQL 19.0 base defaults modules."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import subprocess
from pathlib import Path
from types import ModuleType

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
PG186_FORGE = REPO_ROOT / "src" / "mods" / "postgresql" / "18-6-io_uring" / "forge.sh"
PG187_FORGE = REPO_ROOT / "src" / "mods" / "postgresql" / "18-7-io_uring" / "forge.sh"
PG190_FORGE = REPO_ROOT / "src" / "mods" / "postgresql" / "19-0-base" / "forge.sh"
PG_LATEST_FORGE = REPO_ROOT / "src" / "mods" / "postgresql" / "latest" / "forge.sh"
BUNDLE_CATALOG = REPO_ROOT / "src" / "catalog" / "bundles.json"
BOOTSTRAP = REPO_ROOT / "bootstrap.sh"
UNINSTALL = REPO_ROOT / "src" / "utils" / "uninstall.sh"


def _load_rvdk_ci() -> ModuleType:
    ci_path = REPO_ROOT / "src" / "tools" / "rvdk_ci.py"
    spec = importlib.util.spec_from_file_location("rvdk_ci", ci_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rvdk_ci = _load_rvdk_ci()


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
    pytest.skip("Bash >= 4.0 is required for PostgreSQL module tests")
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


def _extract_bash_function(file_path: Path, fn_name: str) -> str:
    text = file_path.read_text(encoding="utf-8")
    pattern = re.compile(rf"(?ms)^{re.escape(fn_name)}\(\)\s*\{{.*?\n\}}")
    match = pattern.search(text)
    assert match is not None, f"Could not extract {fn_name}() from {file_path}"
    return match.group(0)


def _pg_helpers_src(forge_path: Path) -> str:
    fns = [
        "_pg_version_ge",
        "_pg_pkg_meets_version",
        "_pg_local_repo_has_pkg_version",
        "_pg_pinned_bundle_sha256",
        "_pg_purge_local_repo_cache",
        "_pg_verify_local_repo_debs",
        "_pg_write_debs_manifest",
        "_pg_verify_debs_manifest",
        "_pg_stage_built_debs",
    ]
    return "\n\n".join(_extract_bash_function(forge_path, fn) for fn in fns)


class TestPostgresqlCatalogAndRouting:
    def test_latest_symlink_points_to_18_7_and_18_6_kept_in_tree(self) -> None:
        assert PG186_FORGE.is_file()
        assert PG187_FORGE.is_file()
        assert PG190_FORGE.is_file()
        assert PG_LATEST_FORGE.is_symlink()
        assert os.readlink(PG_LATEST_FORGE) == "../18-7-io_uring/forge.sh"
        assert PG_LATEST_FORGE.resolve() == PG187_FORGE.resolve()

    def test_bundle_catalog_contains_18_6_18_7_and_19_0(self) -> None:
        data = json.loads(BUNDLE_CATALOG.read_text(encoding="utf-8"))
        pg_versions = data["bundles"]["postgresql"]
        assert "18.6" in pg_versions
        assert "18.7" in pg_versions
        assert "19.0" in pg_versions
        assert rvdk_ci.check_bundle_catalog(REPO_ROOT) == []

    @pytest.mark.parametrize(
        "args,expected",
        [
            (["postgresql", "--help"], "postgresql/18-7-io_uring"),
            (["postgresql/18-7-io_uring", "--help"], "PostgreSQL 18.7+"),
            (["postgresql/19-0-base", "--help"], "postgresql/19-0-base"),
            (["mods/postgresql", "--help"], "postgresql/18-7-io_uring"),
            (["mods/postgresql/18-7-io_uring", "--help"], "PostgreSQL 18.7+"),
            (["mods/postgresql/19-0-base", "--help"], "postgresql/19-0-base"),
        ],
    )
    def test_bootstrap_help_routes_to_new_postgresql_modules(
        self, args: list[str], expected: str
    ) -> None:
        proc = subprocess.run(
            [BASH_BIN, str(BOOTSTRAP), *args],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        assert expected in proc.stdout

    @pytest.mark.parametrize(
        "rel_path",
        [
            "src/mods/postgresql/18-7-io_uring/forge.sh",
            "src/mods/postgresql/19-0-base/forge.sh",
        ],
    )
    def test_standalone_rendering_produces_valid_syntax(self, rel_path: str) -> None:
        orig = (REPO_ROOT / rel_path).read_text(encoding="utf-8")
        rendered = rvdk_ci.render_standalone_script(orig, REPO_ROOT)
        assert "# --- BEGIN INLINED lib/common.sh ---" in rendered
        assert rvdk_ci.render_standalone_script(rendered, REPO_ROOT) == rendered
        syntax = subprocess.run(
            [BASH_BIN, "-n"],
            input=rendered,
            capture_output=True,
            text=True,
            check=False,
        )
        assert syntax.returncode == 0, syntax.stderr


class TestPostgresqlVersionUpgradeAndCacheIsolation:
    @pytest.mark.parametrize("forge_path", [PG187_FORGE, PG190_FORGE])
    @pytest.mark.parametrize(
        "have,want,expected_ok",
        [
            ("18.6-3", "18.7", False),
            ("18.6-1.pgdg+2", "18.7", False),
            ("18.7-1.pgdg+5", "18.7", True),
            ("18.7", "18.7", True),
            ("18.8-1", "18.7", True),
            ("18.10-1", "18.7", True),
            ("19.0-2.pgdg+1", "19.0", True),
            ("19.1-1.pgdg+1", "19.0", True),
            ("18.7-1.pgdg+5", "19.0", False),
            ("294", "296", False),
            ("297.pgdg+1", "296", True),
        ],
    )
    def test_pg_version_ge_comparisons(
        self, forge_path: Path, have: str, want: str, expected_ok: bool
    ) -> None:
        script = f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
{_extract_bash_function(forge_path, "_pg_version_ge")}
_pg_version_ge "{have}" "{want}"
"""
        proc = _run_bash(script)
        assert (proc.returncode == 0) is expected_ok, proc.stderr

    def test_pg187_cache_rejects_stale_18_6_debs_and_accepts_18_7_debs(
        self, tmp_path: Path
    ) -> None:
        helpers = _pg_helpers_src(PG187_FORGE)
        pg_text = PG187_FORGE.read_text(encoding="utf-8")
        match = re.search(
            r'(?ms)^\s*HAVE_VERIFIED_LOCAL_DEBS="false"\n.*?(?=^\s*if \[\[ "\$HAVE_VERIFIED_LOCAL_DEBS" == "false" \]\]; then)',
            pg_text,
        )
        assert match is not None
        cache_block = match.group(0)

        # Case 1: stale 18.6 debs with valid manifest -> must be rejected and purged
        stale_dir = tmp_path / "stale_debs"
        stale_dir.mkdir()
        stale_deb = stale_dir / "postgresql-18_18.6-1.pgdg+2_riscv64.deb"
        stale_deb.write_bytes(b"pg186-bytes")
        (stale_dir / ".rvdk-debs.sha256").write_text(
            f"{hashlib.sha256(b'pg186-bytes').hexdigest()}  {stale_deb.name}\n",
            encoding="utf-8",
        )

        stale_list = tmp_path / "rvdk-local-pgdg.list"
        stale_list.write_text(f"deb [trusted=yes] file://{stale_dir} ./\n", encoding="utf-8")

        proc_stale = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
PG_VERSION="18"
PG_CATALOG_VERSION="18.7"
LOCAL_REPO_DIR="{stale_dir}"
LOCAL_LIST="{stale_list}"
{helpers}
{cache_block}
printf 'VERIFIED=%s\\n' "$HAVE_VERIFIED_LOCAL_DEBS"
"""
        )
        assert proc_stale.returncode == 0, proc_stale.stderr
        assert "VERIFIED=false" in proc_stale.stdout.splitlines()
        assert list(stale_dir.glob("*.deb")) == []
        assert not (stale_dir / ".rvdk-debs.sha256").exists()
        assert not stale_list.exists(), "purging stale local debs must disarm dangling LOCAL_LIST"

        # Case 2: valid 18.7 debs with valid manifest -> accepted with [SKIP]
        fresh_dir = tmp_path / "fresh_debs"
        fresh_dir.mkdir()
        fresh_deb = fresh_dir / "postgresql-18_18.7-1.pgdg+5_riscv64.deb"
        fresh_deb.write_bytes(b"pg187-bytes")
        (fresh_dir / ".rvdk-debs.sha256").write_text(
            f"{hashlib.sha256(b'pg187-bytes').hexdigest()}  {fresh_deb.name}\n",
            encoding="utf-8",
        )

        proc_fresh = _run_bash(
            f"""
set -Eeuo pipefail
source "{REPO_ROOT}/src/lib/common.sh"
PG_VERSION="18"
PG_CATALOG_VERSION="18.7"
LOCAL_REPO_DIR="{fresh_dir}"
{helpers}
{cache_block}
printf 'VERIFIED=%s\\n' "$HAVE_VERIFIED_LOCAL_DEBS"
"""
        )
        assert proc_fresh.returncode == 0, proc_fresh.stderr
        assert "VERIFIED=true" in proc_fresh.stdout.splitlines()
        assert "[SKIP]" in proc_fresh.stdout
        assert fresh_deb.is_file()

    @pytest.mark.parametrize(
        "forge_path,ver,bundle_name",
        [
            (PG187_FORGE, "18.7", "postgresql18-7-io_uring-starfive-jh7110.tar.zst"),
            (PG190_FORGE, "19.0", "postgresql19-0-base-starfive-jh7110.tar.zst"),
        ],
    )
    def test_pinned_bundle_sha256_catalog_lookup(
        self, tmp_path: Path, forge_path: Path, ver: str, bundle_name: str
    ) -> None:
        sha = "a" * 64
        cat = tmp_path / "bundles.json"
        cat.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "release_tag": "rvdk-v2",
                    "bundles": {
                        "postgresql": {
                            ver: {
                                "starfive-jh7110": {
                                    "bundle": bundle_name,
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
        fn_src = _extract_bash_function(forge_path, "_pg_pinned_bundle_sha256")
        proc = _run_bash(
            f"""
set -Eeuo pipefail
PG_CATALOG_VERSION="{ver}"
{fn_src}
_pg_pinned_bundle_sha256 "starfive-jh7110" "{bundle_name}" "{cat}"
"""
        )
        assert proc.returncode == 0, proc.stderr
        assert proc.stdout.strip() == sha

        # Mismatched bundle filename must not resolve the pin
        proc_bad = _run_bash(
            f"""
set -Eeuo pipefail
PG_CATALOG_VERSION="{ver}"
{fn_src}
_pg_pinned_bundle_sha256 "starfive-jh7110" "wrong-bundle.tar.zst" "{cat}"
"""
        )
        assert proc_bad.returncode == 0, proc_bad.stderr
        assert proc_bad.stdout.strip() == ""

    def test_rvdk_v2_pinned_digests_match_catalog_and_embedded_fallback(self) -> None:
        doc = json.loads(BUNDLE_CATALOG.read_text(encoding="utf-8"))
        assert doc["release_tag"] == "rvdk-v2"
        expected = [
            (REPO_ROOT / "src" / "mods" / "postgresql" / "18-6-io_uring" / "forge.sh", "18.6", "sifive-p550"),
            (REPO_ROOT / "src" / "mods" / "postgresql" / "18-6-io_uring" / "forge.sh", "18.6", "starfive-jh7110"),
            (PG187_FORGE, "18.7", "sifive-p550"),
            (PG187_FORGE, "18.7", "spacemit-k1"),
            (PG187_FORGE, "18.7", "spacemit-k3"),
            (PG187_FORGE, "18.7", "starfive-jh7110"),
            (PG187_FORGE, "18.7", "ultrarisc-dp1000"),
            (PG190_FORGE, "19.0", "sifive-p550"),
            (PG190_FORGE, "19.0", "spacemit-k1"),
            (PG190_FORGE, "19.0", "spacemit-k3"),
            (PG190_FORGE, "19.0", "starfive-jh7110"),
            (PG190_FORGE, "19.0", "ultrarisc-dp1000"),
        ]
        for forge_path, ver, slug in expected:
            entry = doc["bundles"]["postgresql"][ver][slug]
            assert entry["release_tag"] == "rvdk-v2"
            bundle_name = entry["bundle"]
            expected_sha = entry["sha256"]
            fn_src = _extract_bash_function(forge_path, "_pg_pinned_bundle_sha256")
            proc = _run_bash(
                f"""
set -Eeuo pipefail
PG_CATALOG_VERSION="{ver}"
{fn_src}
printf 'CAT=%s\\n' "$(_pg_pinned_bundle_sha256 "{slug}" "{bundle_name}" "{BUNDLE_CATALOG}")"
printf 'EMB=%s\\n' "$(_pg_pinned_bundle_sha256 "{slug}" "{bundle_name}" "/nonexistent/bundles.json")"
"""
            )
            assert proc.returncode == 0, proc.stderr
            assert f"CAT={expected_sha}\n" in proc.stdout
            assert f"EMB={expected_sha}\n" in proc.stdout


class TestPostgresql19BaseDefaultsInvariants:
    def test_pg19_preserves_pure_upstream_defaults_without_tuning_overrides(self) -> None:
        text = PG190_FORGE.read_text(encoding="utf-8")

        # Must isolate PG19 local APT cache and source list from PG18
        assert 'PG_LIB_ROOT="/var/lib/rvdk/pgdg-riscv64/${PG_VERSION}"' in text
        assert 'LOCAL_LIST="/etc/apt/sources.list.d/rvdk-local-pgdg-${PG_VERSION}.list"' in text
        assert 'PG_COMMON_MIN_VERSION="296"' in text

        # Must use cluster-scoped systemd and psql commands
        assert 'PG_UNIT="postgresql@${PG_VERSION}-main.service"' in text
        assert 'psql --cluster "${PG_VERSION}/main"' in text

        # Must NOT override PG 19 memory, WAL, io_method, HugePages, or systemd QoS
        for forbidden in (
            "io_method =",
            "shared_buffers =",
            "huge_pages =",
            "huge_page_size =",
            "work_mem =",
            "maintenance_work_mem =",
            "effective_cache_size =",
            "wal_compression =",
            "wal_buffers =",
            "max_wal_size =",
            "random_page_cost =",
            "effective_io_concurrency =",
            "vm.nr_hugepages",
            "90-rvdk-pg18-hugepages.conf",
            "90-rvdk-qos.conf",
            "io_workers",
        ):
            assert forbidden not in text, f"PG 19 base defaults must not set {forbidden!r}"

        # Must still preserve security & supply-chain hardening
        assert "tar --no-same-owner --no-same-permissions" in text
        assert "B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8" in text
        assert "# RVDK-MANAGED-CIDR" in text
        assert "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL" in text
        assert "90-rvdk-stateful.conf" in text

    def test_pg187_preserves_iouring_tuning_and_hardening(self) -> None:
        text = PG187_FORGE.read_text(encoding="utf-8")
        assert 'PG_CATALOG_VERSION="18.7"' in text
        assert 'BUNDLE_NAME="postgresql18-7-io_uring-${TARGET_SLUG}.tar.zst"' in text
        assert "io_method = ${IO_METHOD}" in text
        assert "df -BG --output=size" in text
        assert "df -BG --output=avail" not in text
        assert "tar --no-same-owner --no-same-permissions" in text
        assert "# RVDK-MANAGED-CIDR" in text
        assert "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL" in text
        assert 'PG_UNIT="postgresql@${PG_VERSION}-main.service"' in text
        assert 'psql --cluster "${PG_VERSION}/main"' in text
        assert 'GNUPGHOME="$_PG_TMP_GPGHOME" gpg --batch --with-colons --show-keys' in text
        assert "SHOW shared_memory_size_in_huge_pages;" in text

    def test_pg19_uses_isolated_gnupghome_show_keys(self) -> None:
        text = PG190_FORGE.read_text(encoding="utf-8")
        assert 'GNUPGHOME="$_PG_TMP_GPGHOME" gpg --batch --with-colons --show-keys' in text

    def test_uninstall_tracks_pg19_local_apt_list(self) -> None:
        uninstall_text = UNINSTALL.read_text(encoding="utf-8")
        assert "/etc/apt/sources.list.d/rvdk-local-pgdg-19.list" in uninstall_text

    @pytest.mark.parametrize("forge_path", [PG187_FORGE, PG190_FORGE])
    def test_coexisting_cluster_pg_createcluster_fallback(self, forge_path: Path) -> None:
        text = forge_path.read_text(encoding="utf-8")
        assert 'PG_CLUSTER_CONF="/etc/postgresql/${PG_VERSION}/main/postgresql.conf"' in text
        assert 'pg_createcluster -u postgres --no-status "${PG_VERSION}" main' in text
        assert "systemctl daemon-reload" in text


class TestPostgresqlBuildEnvSanitization:
    @pytest.mark.parametrize("forge_path", [PG186_FORGE, PG187_FORGE, PG190_FORGE])
    def test_pg_run_build_strips_make_and_compiler_env_leaks(
        self, tmp_path: Path, forge_path: Path
    ) -> None:
        fn_src = _extract_bash_function(forge_path, "_pg_run_build")
        build_dir = tmp_path / "pg-build"
        (build_dir / "home").mkdir(parents=True)
        proc = _run_bash(
            f"""
set -Eeuo pipefail
BUILD_DIR={shlex.quote(str(build_dir))}
BUILD_USER="_apt"
DEB_BUILD_OPTIONS="nocheck parallel=4"
OPT_FLAGS="-O3 -pipe -march=rv64gcv_zba_zbb_zbc_zbs -mabi=lp64d"
export TARGET_ARCH="riscv64"
export TARGET_MACH="-m64"
export ARCH="riscv64"
export CFLAGS="-O0"
export CXXFLAGS="-O0"
export LDFLAGS="-static"
export MAKEFLAGS="-j99"
export https_proxy="http://proxy.example.test:3128"
export no_proxy="localhost,127.0.0.1"
run_as_user() {{
    local _acct="$1"
    shift
    "$@"
}}
{fn_src}
_pg_run_build env
"""
        )
        assert proc.returncode == 0, proc.stderr
        env_map: dict[str, str] = {}
        for line in proc.stdout.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                env_map[k] = v

        for leaked in (
            "TARGET_ARCH",
            "TARGET_MACH",
            "ARCH",
            "CFLAGS",
            "CXXFLAGS",
            "LDFLAGS",
            "MAKEFLAGS",
        ):
            assert leaked not in env_map, f"Leaked env var {leaked} into PGDG build: {env_map!r}"

        assert env_map["HOME"] == str(build_dir / "home")
        assert env_map["USER"] == "_apt"
        assert env_map["LOGNAME"] == "_apt"
        assert env_map["LANG"] == "C.UTF-8"
        assert env_map["LC_ALL"] == "C.UTF-8"
        assert env_map["DEBIAN_FRONTEND"] == "noninteractive"
        assert env_map["DEB_BUILD_OPTIONS"] == "nocheck parallel=4"
        assert env_map["DEB_CFLAGS_APPEND"] == "-O3 -pipe -march=rv64gcv_zba_zbb_zbc_zbs -mabi=lp64d"
        assert env_map["DEB_CXXFLAGS_APPEND"] == "-O3 -pipe -march=rv64gcv_zba_zbb_zbc_zbs -mabi=lp64d"
        assert env_map["https_proxy"] == "http://proxy.example.test:3128"
        assert env_map["no_proxy"] == "localhost,127.0.0.1"
        assert env_map.get("PATH")

    @pytest.mark.parametrize("forge_path", [PG186_FORGE, PG187_FORGE, PG190_FORGE])
    def test_source_compiles_use_pg_run_build_helper(self, forge_path: Path) -> None:
        text = forge_path.read_text(encoding="utf-8")
        assert text.count("_pg_run_build \\") >= 2
        assert "env -i" in text

    @pytest.mark.parametrize("forge_path", [PG186_FORGE, PG187_FORGE, PG190_FORGE])
    def test_force_build_uses_rvdk_apt_update_not_raw_apt_get_update(
        self, forge_path: Path
    ) -> None:
        text = forge_path.read_text(encoding="utf-8")
        assert "apt-get update -q" not in text
        assert 'RVDK_NO_APT_UPDATE="0"\n            rvdk_apt_update' in text

    @pytest.mark.parametrize("forge_path", [PG186_FORGE, PG187_FORGE, PG190_FORGE])
    def test_pgdg_codename_preserves_ubuntu_2604_resolute(self, forge_path: Path) -> None:
        text = forge_path.read_text(encoding="utf-8")
        assert "resolute|noble|jammy|plucky|questing) ;;" in text

    def test_pg19_force_build_uses_only_source_and_abi_fallback(self) -> None:
        text = PG190_FORGE.read_text(encoding="utf-8")
        assert 'apt-get build-dep --only-source "${APT_FLAGS[@]}" postgresql-common' in text
        assert 'apt-get source --only-source --compile postgresql-common' in text
        assert 'apt-get build-dep --only-source "${APT_FLAGS[@]}" "postgresql-${PG_VERSION}"' in text
        assert 'apt-get source --only-source --compile "postgresql-$2"' in text
        assert 'apt-get install -s --no-install-recommends "postgresql-${PG_VERSION}" "postgresql-client-${PG_VERSION}"' in text

