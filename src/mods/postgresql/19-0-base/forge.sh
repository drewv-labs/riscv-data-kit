#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Module: PostgreSQL 19.0 Base Defaults (riscv64)
# Path: riscv-data-kit/src/mods/postgresql/19-0-base/forge.sh
#
# Security, Supply-Chain & Base-Default Convergence:
#   • SHA-256 verifies precompiled binary bundles prior to extraction
#     (reading pinned digests from catalog/bundles.json and falling back cleanly
#     to verified PGDG source compilation unless --prebuilt-only or a custom URL
#     lacks a SHA-256 pin)
#   • Verifies PGDG signing key fingerprint (B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8)
#     and compiles source packages under unprivileged `_apt` account
#   • Ensures postgresql-common >= 296 (PG 19 stable cluster support) during source builds
#   • Preserves pure PostgreSQL 19 upstream/Debian defaults (auto-scaling io_method=worker,
#     jit=off, default_toast_compression=lz4, max_locks_per_transaction=128, log_lock_waits=on)
#     without custom memory, WAL, io_method, HugePages, or systemd QoS overrides
#   • Configures only minimal infrastructure wiring: data_directory, listen_addresses
#     (loopback 'localhost' by default unless --listen or --allow-cidr), pg_hba.conf,
#     optional declarative tablespaces, and needrestart deferral
#   • Isolated local APT cache (/var/lib/rvdk/pgdg-riscv64/19/debs) and cluster-scoped
#     systemd/psql calls so PG 19 coexists cleanly side-by-side with PG 18 clusters
#   • Zero-disruption idempotency (0 restarts when converged; reload-only on HBA edits)
# ==============================================================================
set -Eeuo pipefail

ORIG_ARGS=("$@")
export DEBIAN_FRONTEND=noninteractive
APT_FLAGS=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common kit apt progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:PG19]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG="C.UTF-8" LC_ALL="C.UTF-8"; }
        rvdk_resolve_caller() { REAL_USER="${SUDO_USER:-root}"; REAL_GRP="root"; export REAL_USER REAL_GRP; }
        rvdk_load_config_env() { :; }
        rvdk_normalize_mount_path() {
            local p="${1:-}"
            while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
            printf '%s\n' "$p"
        }
        rvdk_resolve_data_mount() {
            local explicit="${1:-${MOUNT_POINT:-}}"
            if [[ -n "$explicit" ]]; then
                rvdk_normalize_mount_path "$explicit"
            elif mountpoint -q /mnt/nvme_data 2>/dev/null; then
                printf '%s\n' "/mnt/nvme_data"
            else
                printf '%s' ""
            fi
        }
        rvdk_validate_pg_ident() { [[ "${1:-}" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]; }
        rvdk_validate_abs_path() { [[ "${1:-}" =~ ^/[A-Za-z0-9._/-]+$ && ! "${1:-}" =~ (^|/)\.\.(/|$) ]]; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _own="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_own" ]] && chown "$_own" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
        rvdk_sha256_file() {
            local _f="$1"
            if command -v sha256sum >/dev/null 2>&1; then
                sha256sum "$_f" | awk '{print tolower($1)}'
            elif command -v shasum >/dev/null 2>&1; then
                shasum -a 256 "$_f" | awk '{print tolower($1)}'
            else
                log_fatal "Neither sha256sum nor shasum is installed for cryptographic verification."
            fi
        }
        rvdk_unmask_units() {
            command -v systemctl >/dev/null 2>&1 || return 0
            local _u _state _unmasked=0
            for _u in "$@"; do
                [[ -n "$_u" ]] || continue
                _state="$(systemctl is-enabled "$_u" 2>/dev/null || true)"
                if [[ "$_state" == "masked" ]] \
                    || { [[ -L "/etc/systemd/system/${_u}" ]] && [[ "$(readlink "/etc/systemd/system/${_u}" 2>/dev/null || true)" == "/dev/null" ]]; }; then
                    systemctl unmask "$_u" >/dev/null 2>&1 || true
                    log_ok "Unmasked ${_u}"
                    _unmasked=1
                elif [[ "$_state" == "masked-runtime" ]] \
                    || { [[ -L "/run/systemd/system/${_u}" ]] && [[ "$(readlink "/run/systemd/system/${_u}" 2>/dev/null || true)" == "/dev/null" ]]; }; then
                    systemctl unmask --runtime "$_u" >/dev/null 2>&1 || true
                    log_ok "Unmasked ${_u} (runtime)"
                    _unmasked=1
                fi
            done
            (( _unmasked > 0 )) && systemctl daemon-reload >/dev/null 2>&1 || true
            return 0
        }
    fi
fi
if [[ -z "${_RVDK_KIT_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/kit.sh" ]]; then
        # shellcheck source=src/lib/kit.sh
        source "${_REPO_ROOT}/lib/kit.sh"
    fi
fi
if [[ -z "${_RVDK_APT_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/apt.sh" ]]; then
        # shellcheck source=src/lib/apt.sh
        source "${_REPO_ROOT}/lib/apt.sh"
    fi
fi
if [[ -z "${_RVDK_PROGBAR_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/progbar.sh" ]]; then
        # shellcheck source=src/lib/progbar.sh
        source "${_REPO_ROOT}/lib/progbar.sh"
    else
        rvdk_prog_init() { :; }
        rvdk_prog()      { :; }
    fi
fi

if ! declare -F rvdk_validate_abs_path >/dev/null 2>&1; then
    rvdk_validate_abs_path() {
        local p="${1:-}"
        [[ -n "$p" && "$p" != *$'\n'* && "$p" != *$'\r'* ]] || return 1
        [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ && ! "$p" =~ (^|/)\.\.(/|$) ]]
    }
fi

rvdk_log_init "RVDK:PG19"

usage() {
    cat <<'EOF'
Usage: sudo rvdk postgresql/19-0-base [options]

Installs PostgreSQL 19.0 preserving pure upstream/Debian base defaults
(no custom io_method, HugePages, memory, WAL, or systemd QoS overrides).

Options:
  --data-mount <path>                NVMe mount root for PGDATA relocation (default: auto /mnt/nvme_data)
  --listen <localhost|ip|*>          PostgreSQL listen_addresses (default: localhost, or '*' if --allow-cidr set)
  --allow-cidr <CIDR>                Grant scram-sha-256 HBA access to IPv4 CIDR (alias: --subnet)
  --auto-subnet                      Auto-detect primary NIC IPv4 subnet for --allow-cidr
  --register-tablespace <name>:<dir> Create & idempotently register PostgreSQL tablespace (repeatable)
  --force-build                      Compile PostgreSQL 19.0 from PGDG source with SoC -march/-mtune flags
  --prebuilt-only                    Require verified prebuilt bundle (never fall back to source compilation)
  --keep-build-dir                   Retain build workspace after --force-build
  --bundle-sha256 <hex64>            Expected SHA-256 digest for prebuilt .tar.zst bundle
  --allow-remote-sha256              Trust same-origin .sha256 sidecar when --bundle-sha256 is unset
  --soc <vendor/soc>                 Explicit SoC target override
  --board <vendor/board>             Explicit board target override
  --disable                          Stop & disable PostgreSQL 19 cluster service
  --no-apt-update                    Skip redundant apt-get update calls
  --noprogbar                        Disable persistent bottom progress bar
  -h, --help                         Show this help message and exit
EOF
}

for _arg in "$@"; do
    if [[ "$_arg" == "-h" || "$_arg" == "--help" ]]; then
        usage
        exit 0
    fi
done

rvdk_require_root "${BASH_SOURCE[0]:-}" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
rvdk_sanitize_locale
rvdk_resolve_caller

rvdk_load_config_env \
    MOUNT_POINT PG_ALLOW_CIDR RVDK_ALLOW_CIDR PG_LISTEN_ADDRESSES \
    PG_PREBUILT_DEB_URL PG_PREBUILT_SHA256 RVDK_RELEASE_BASE

PG_VERSION="19"
PG_CATALOG_VERSION="19.0"
PG_COMMON_MIN_VERSION="296"
FORCE_BUILD="false"
PREBUILT_ONLY="false"
KEEP_BUILD_DIR="false"
ALLOW_REMOTE_SHA="false"
SKIP_BUNDLE_SHA="false"
BUNDLE_SHA256="${PG_PREBUILT_SHA256:-}"
ALLOW_CIDR="${PG_ALLOW_CIDR:-${RVDK_ALLOW_CIDR:-}}"
AUTO_SUBNET="false"
PG_LISTEN="${PG_LISTEN_ADDRESSES:-}"
RVDK_RELEASE_BASE="${RVDK_RELEASE_BASE:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
CLI_SOC=""
CLI_BOARD=""
EXPLICIT_DATA_MOUNT=""
TABLESPACE_SPECS=()
MODE_DISABLE="false"

_require_arg() {
    [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."
    return 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --force-build|--force-rebuild-pg|--compile)
            FORCE_BUILD="true"; shift ;;
        --prebuilt-only)
            PREBUILT_ONLY="true"; shift ;;
        --keep-build-dir)
            KEEP_BUILD_DIR="true"; shift ;;
        --bundle-sha256)
            _require_arg "$1" "${2:-}"; BUNDLE_SHA256="$2"; shift 2 ;;
        --allow-remote-sha256)
            ALLOW_REMOTE_SHA="true"; shift ;;
        --insecure-skip-sha256)
            SKIP_BUNDLE_SHA="true"; shift ;;
        --data-mount)
            _require_arg "$1" "${2:-}"; EXPLICIT_DATA_MOUNT="$2"; shift 2 ;;
        --allow-cidr|--subnet)
            _require_arg "$1" "${2:-}"; ALLOW_CIDR="$2"; shift 2 ;;
        --auto-subnet)
            AUTO_SUBNET="true"; shift ;;
        --listen|--listen-addresses)
            _require_arg "$1" "${2:-}"; PG_LISTEN="$2"; shift 2 ;;
        --register-tablespace)
            _require_arg "$1" "${2:-}"; TABLESPACE_SPECS+=("$2"); shift 2 ;;
        --soc)
            _require_arg "$1" "${2:-}"; CLI_SOC="$2"; shift 2 ;;
        --board)
            _require_arg "$1" "${2:-}"; CLI_BOARD="$2"; shift 2 ;;
        --disable)
            MODE_DISABLE="true"; shift ;;
        --no-apt-update|--skip-apt-update)
            export RVDK_NO_APT_UPDATE="1"; shift ;;
        --noprogbar|--no-progbar)
            export RVDK_NO_PROGBAR="1"; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)" ;;
    esac
done

if [[ "$MODE_DISABLE" == "true" ]]; then
    _pg19_unit="postgresql@${PG_VERSION}-main.service"
    _pg19_changed="false"
    if command -v systemctl >/dev/null 2>&1; then
        _pg19_st="$(systemctl is-enabled "$_pg19_unit" 2>/dev/null || true)"
        if systemctl is-active --quiet "$_pg19_unit" 2>/dev/null || [[ "$_pg19_st" == "enabled" ]]; then
            systemctl disable --now "$_pg19_unit" >/dev/null 2>&1 || systemctl stop "$_pg19_unit" >/dev/null 2>&1 || true
            _pg19_changed="true"
        fi
    fi
    if [[ "$_pg19_changed" == "true" ]]; then
        log_ok "Stopped & disabled ${_pg19_unit}"
    else
        log_skip "${_pg19_unit} already stopped and disabled"
    fi
    exit 0
fi

if [[ "$FORCE_BUILD" == "true" && "$PREBUILT_ONLY" == "true" ]]; then
    log_fatal "Conflicting options: --force-build and --prebuilt-only cannot be used together."
fi

if [[ "$SKIP_BUNDLE_SHA" == "true" ]]; then
    log_warn "SECURITY WARNING: --insecure-skip-sha256 enabled — prebuilt bundle SHA-256 verification is DISABLED!"
fi

DATA_MOUNT="$(rvdk_resolve_data_mount "$EXPLICIT_DATA_MOUNT")"

# Validate optional tablespace specifications upfront
for _ts_spec in ${TABLESPACE_SPECS[@]+"${TABLESPACE_SPECS[@]}"}; do
    [[ "$_ts_spec" == *:* ]] || log_fatal "Invalid --register-tablespace '${_ts_spec}' (expected <name>:<abs_dir>)."
    _ts_name="${_ts_spec%%:*}"
    _ts_dir="$(rvdk_normalize_mount_path "${_ts_spec#*:}")"
    rvdk_validate_pg_ident "$_ts_name" || log_fatal "Invalid PostgreSQL tablespace identifier '${_ts_name}' (expected lowercase [a-z_][a-z0-9_]{0,62})."
    if [[ -z "$_ts_dir" || "$_ts_dir" == "/" ]] || ! rvdk_validate_abs_path "$_ts_dir"; then
        log_fatal "Invalid PostgreSQL tablespace directory '${_ts_dir}'."
    fi
done

if [[ -z "$ALLOW_CIDR" && "$AUTO_SUBNET" == "true" ]]; then
    ALLOW_CIDR="$(rvdk_detect_primary_cidr || true)"
    [[ -z "$ALLOW_CIDR" ]] && log_fatal "--auto-subnet could not determine an active IPv4 subnet; pass --allow-cidr <CIDR>."
fi
if [[ -n "$ALLOW_CIDR" ]]; then
    _norm_cidr=""
    if ! _norm_cidr="$(rvdk_normalize_ipv4_cidr "$ALLOW_CIDR")"; then
        log_fatal "Invalid IPv4 CIDR '${ALLOW_CIDR}'."
    fi
    ALLOW_CIDR="$_norm_cidr"
fi
if [[ -z "$PG_LISTEN" ]]; then
    if [[ -n "$ALLOW_CIDR" ]]; then
        PG_LISTEN="*"
    else
        PG_LISTEN="localhost"
    fi
fi
[[ "$PG_LISTEN" =~ ^[A-Za-z0-9.,:*_-]+$ ]] || log_fatal "Invalid --listen value '${PG_LISTEN}'."

run_as_user() {
    local acct="$1"
    shift
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$acct" -- "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo -u "$acct" "$@"
    else
        su -s /bin/sh "$acct" -c 'exec "$@"' -- sh "$@"
    fi
}
# Execute unprivileged PGDG source builds in a sanitized environment so caller-exported
# variables (notably GNU Make's reserved TARGET_ARCH/TARGET_MACH, ARCH, CFLAGS,
# LDFLAGS, or MAKEFLAGS) cannot leak into dpkg-buildpackage / configure / make.
_pg_run_build() {
    local -a build_env=(
        env -i
        PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
        HOME="${BUILD_DIR}/home"
        USER="$BUILD_USER"
        LOGNAME="$BUILD_USER"
        LANG="C.UTF-8"
        LC_ALL="C.UTF-8"
        DEBIAN_FRONTEND="noninteractive"
        DEB_BUILD_OPTIONS="$DEB_BUILD_OPTIONS"
        DEB_CFLAGS_APPEND="$OPT_FLAGS"
        DEB_CXXFLAGS_APPEND="$OPT_FLAGS"
    )
    local _v
    for _v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY SSL_CERT_FILE SSL_CERT_DIR; do
        [[ -n "${!_v:-}" ]] && build_env+=("${_v}=${!_v}")
    done
    run_as_user "$BUILD_USER" "${build_env[@]}" "$@"
}

_PG_TMP_ARCHIVE=""
_PG_TMP_KEY=""
_PG_TMP_GPGHOME=""
_PG_TMP_STAGE=""
_PG_MIGRATING_DIR=""
_PG_BUILD_ACTIVE="false"
PG_LIB_ROOT="/var/lib/rvdk/pgdg-riscv64/${PG_VERSION}"
BUILD_DIR="${PG_LIB_ROOT}/build"
_rvdk_pg_cleanup() {
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        declare -F _rvdk_cleanup_tmpfiles >/dev/null 2>&1 && _rvdk_cleanup_tmpfiles || true
    fi
    [[ -n "$_PG_TMP_ARCHIVE" ]] && rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256" 2>/dev/null || true
    [[ -n "$_PG_TMP_KEY" ]] && rm -f "$_PG_TMP_KEY" 2>/dev/null || true
    [[ -n "$_PG_TMP_GPGHOME" && -d "$_PG_TMP_GPGHOME" ]] && rm -rf "$_PG_TMP_GPGHOME" 2>/dev/null || true
    [[ -n "$_PG_TMP_STAGE" && -d "$_PG_TMP_STAGE" ]] && rm -rf "$_PG_TMP_STAGE" 2>/dev/null || true
    [[ -n "$_PG_MIGRATING_DIR" && -d "$_PG_MIGRATING_DIR" ]] && rm -rf "$_PG_MIGRATING_DIR" 2>/dev/null || true
    if [[ "$_PG_BUILD_ACTIVE" == "true" && "$KEEP_BUILD_DIR" != "true" && -d "$BUILD_DIR" ]]; then
        rm -rf "$BUILD_DIR" 2>/dev/null || true
    fi
}
if declare -F rvdk_register_cleanup >/dev/null 2>&1; then
    rvdk_register_cleanup _rvdk_pg_cleanup
elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
    trap '_rvdk_pg_cleanup' EXIT
    trap '_rvdk_pg_cleanup; trap - EXIT INT; kill -INT $$' INT
    trap '_rvdk_pg_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
fi

_pg_curl() {
    local url="$1"
    shift
    if [[ "$url" == https://* ]]; then
        curl --proto '=https' --tlsv1.2 "$@" "$url"
    else
        curl "$@" "$url"
    fi
}

_pg_version_ge() {
    local have="${1:-}" want="${2:-}"
    [[ -n "$have" && -n "$want" ]] || return 1
    if command -v dpkg >/dev/null 2>&1; then
        dpkg --compare-versions "$have" ge "$want"
        return $?
    fi
    local h_num w_num
    h_num="$(printf '%s' "$have" | sed -E 's/^([0-9]+(\.[0-9]+)*).*$/\1/')"
    w_num="$(printf '%s' "$want" | sed -E 's/^([0-9]+(\.[0-9]+)*).*$/\1/')"
    [[ "$h_num" =~ ^[0-9]+(\.[0-9]+)*$ && "$w_num" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
    awk -v a="$h_num" -v b="$w_num" 'BEGIN {
        na = split(a, av, "."); nb = split(b, bv, ".");
        n = (na > nb ? na : nb);
        for (i = 1; i <= n; i++) {
            ai = (i <= na ? av[i] + 0 : 0);
            bi = (i <= nb ? bv[i] + 0 : 0);
            if (ai > bi) exit 0;
            if (ai < bi) exit 1;
        }
        exit 0;
    }'
}

_pg_pkg_meets_version() {
    local pkg="$1" min_ver="$2" st ver
    st="$(dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null || true)"
    [[ "$st" == "install ok installed" ]] || return 1
    ver="$(dpkg-query -W -f='${Version}\n' "$pkg" 2>/dev/null || true)"
    [[ -n "$ver" ]] || return 1
    _pg_version_ge "$ver" "$min_ver"
}

_pg_local_repo_has_pkg_version() {
    local repo_dir="$1" pkg="$2" min_ver="$3"
    local deb base ver
    while IFS= read -r -d '' deb; do
        base="$(basename "$deb")"
        ver="${base#"${pkg}_"}"
        ver="${ver%_*.deb}"
        if [[ -n "$ver" && "$ver" != "$base" ]] && _pg_version_ge "$ver" "$min_ver"; then
            return 0
        fi
    done < <(find "$repo_dir" -mindepth 1 -maxdepth 1 -type f -name "${pkg}_*.deb" -print0 2>/dev/null)
    return 1
}

rvdk_prog_init "PG 19.0: detecting RISC-V silicon profile..."

# 1. Resolve Silicon Target & ISA Flags via lib/kit.sh
_KIT_ARGS=()
[[ -n "$CLI_SOC" ]] && _KIT_ARGS+=("--soc" "$CLI_SOC")
[[ -n "$CLI_BOARD" ]] && _KIT_ARGS+=("--board" "$CLI_BOARD")
rvdk_kit_resolve ${_KIT_ARGS[@]+"${_KIT_ARGS[@]}"}

UNAME_M="$(uname -m)"
if ! rvdk_kit_compiler_profile "${CLI_SOC:-${RVDK_SOC:-}}" "$UNAME_M"; then
    log_fatal "Unsupported CPU/SoC target for PostgreSQL 19: '${RVDK_DT_MODEL:-unknown}' (${UNAME_M})."
fi
TARGET_SLUG="$RVDK_TARGET_SLUG"
CPU_MTUNE="$RVDK_CPU_MTUNE"

BUNDLE_NAME="postgresql19-0-base-${TARGET_SLUG}.tar.zst"
BUNDLE_URL="${PG_PREBUILT_DEB_URL:-${RVDK_RELEASE_BASE}/${BUNDLE_NAME}}"
LOCAL_REPO_DIR="${PG_LIB_ROOT}/debs"
LOCAL_LIST="/etc/apt/sources.list.d/rvdk-local-pgdg-${PG_VERSION}.list"
WANT_LOCAL_LIST="deb [trusted=yes check-date=no lang=none] file://${LOCAL_REPO_DIR} ./"

# Official rvdk-v2 release bundle SHA-256 registry backed by catalog/bundles.json,
# with an embedded fallback for standalone bundled execution.
# Returns empty when a target/bundle has no published pinned digest recorded yet.
_pg_pinned_bundle_sha256() {
    local target_slug="${1:-${TARGET_SLUG:-}}"
    local bundle_name="${2:-${BUNDLE_NAME:-postgresql19-0-base-${target_slug}.tar.zst}}"
    local catalog_ver="${PG_CATALOG_VERSION:-19.0}"
    local catalog_file="${3:-${RVDK_BUNDLE_CATALOG:-}}"
    if [[ -z "$catalog_file" && -n "${_REPO_ROOT:-}" ]]; then
        catalog_file="${_REPO_ROOT}/catalog/bundles.json"
    fi

    if [[ -n "$catalog_file" && -f "$catalog_file" && ! -L "$catalog_file" && -r "$catalog_file" ]]; then
        local cat_sha=""
        if command -v python3 >/dev/null 2>&1; then
            cat_sha="$(python3 - "$catalog_file" "$catalog_ver" "$target_slug" "$bundle_name" 2>/dev/null <<'PY' || true
import json
import sys

cat_path, ver, slug, want_bundle = sys.argv[1:5]
with open(cat_path, encoding="utf-8") as fh:
    data = json.load(fh)
if isinstance(data, dict) and data.get("schema_version") == 1:
    bundles = data.get("bundles")
    if isinstance(bundles, dict):
        mod = bundles.get("postgresql") or bundles.get("postgresql/19-0-base")
        if isinstance(mod, dict):
            ver_map = mod.get(ver) or mod.get(ver.split(".", 1)[0])
            if isinstance(ver_map, dict):
                entry = ver_map.get(slug)
                if isinstance(entry, dict):
                    rel_tag = entry.get("release_tag", data.get("release_tag", "rvdk-v2"))
                    if entry.get("bundle") == want_bundle and rel_tag == "rvdk-v2":
                        sha = entry.get("sha256", "")
                        if isinstance(sha, str) and sha:
                            print(sha.strip())
PY
            )"
        elif command -v jq >/dev/null 2>&1; then
            cat_sha="$(jq -r \
                --arg ver "$catalog_ver" \
                --arg slug "$target_slug" \
                --arg bname "$bundle_name" \
                'if .schema_version == 1 then
                    ((.bundles.postgresql[$ver][$slug] // .bundles["postgresql/19-0-base"][$ver][$slug]) // empty) as $e
                    | if ($e | type) == "object" and $e.bundle == $bname and (($e.release_tag // .release_tag // "rvdk-v2") == "rvdk-v2") then
                        ($e.sha256 // empty)
                      else empty end
                 else empty end' "$catalog_file" 2>/dev/null || true)"
        fi
        if [[ -n "$cat_sha" ]]; then
            printf '%s\n' "$cat_sha"
            return 0
        fi
    fi

    case "${target_slug}:${bundle_name}" in
        # Standalone embedded fallback for verified rvdk-v2 release digests:
        sifive-p550:postgresql19-0-base-sifive-p550.tar.zst)
            printf '16990a15c09966c4ba41813d30f04945b675d72af9123ba5b368725586c4b205\n'
            ;;
        spacemit-k1:postgresql19-0-base-spacemit-k1.tar.zst)
            printf 'e90bffad460ac72780f0c352e9cb37bcabb37d7493f4b6bcc72f1b4f6337b383\n'
            ;;
        spacemit-k3:postgresql19-0-base-spacemit-k3.tar.zst)
            printf '37cf1a917a9f1d1b27cabed4c6f62d1ecfbf4494a37eac855d20dde69317beaf\n'
            ;;
        starfive-jh7110:postgresql19-0-base-starfive-jh7110.tar.zst)
            printf '2258756465fdeee040370919ab5ff88b12df5d348a5d065ce0f32000bdaa73e7\n'
            ;;
        ultrarisc-dp1000:postgresql19-0-base-ultrarisc-dp1000.tar.zst)
            printf '5deba8976bbeed742f701b7f9c11639f9fa01e42c89a59b8ab694d6477066fd9\n'
            ;;
        *)
            printf ''
            ;;
    esac
}

_pg_purge_local_repo_cache() {
    local repo_dir="${1:-$LOCAL_REPO_DIR}"
    repo_dir="${repo_dir%/}"
    [[ -n "$repo_dir" ]] || log_fatal "Refusing empty local repository path."
    if [[ -L "$repo_dir" ]]; then
        log_fatal "Local repository directory '${repo_dir}' must not be a symbolic link."
    fi
    [[ -d "$repo_dir" ]] || return 0
    if [[ -n "$(find "$repo_dir" -mindepth 1 -type l -print -quit 2>/dev/null)" ]]; then
        log_fatal "Refusing to purge ${repo_dir}: unexpected symbolic link detected inside cache."
    fi
    find "$repo_dir" -mindepth 1 -type f \( \
        -name '*.deb' -o -name '.rvdk-debs.sha256' -o -name 'InRelease' \
        -o -name 'Release' -o -name 'Release.gpg' -o -name 'Packages*' \
    \) -exec rm -f {} +
    find "$repo_dir" -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +
    if [[ -n "${LOCAL_LIST:-}" && "$repo_dir" == "${LOCAL_REPO_DIR%/}" ]]; then
        rm -f "$LOCAL_LIST"
    fi
}

_pg_verify_local_repo_debs() {
    local repo_dir="${1:-$LOCAL_REPO_DIR}"
    repo_dir="${repo_dir%/}"
    if [[ -z "$repo_dir" || -L "$repo_dir" || ! -d "$repo_dir" ]]; then
        log_fatal "Local repository directory '${repo_dir}' is missing or a symbolic link."
    fi
    if [[ -n "$(find "$repo_dir" -mindepth 1 -type l -print -quit 2>/dev/null)" ]]; then
        log_fatal "Refusing symbolic link inside local repository ${repo_dir}."
    fi
    if [[ -n "$(find "$repo_dir" -mindepth 1 -type d -print -quit 2>/dev/null)" ]]; then
        log_fatal "Refusing unexpected subdirectory inside local repository ${repo_dir}."
    fi
    if [[ -n "$(find "$repo_dir" -mindepth 1 ! -type f -print -quit 2>/dev/null)" ]]; then
        log_fatal "Refusing non-regular entry inside local repository ${repo_dir}."
    fi
    local deb_name_re='^[A-Za-z0-9][A-Za-z0-9._+%:~-]*\.deb$'
    local deb base deb_count=0
    while IFS= read -r -d '' deb; do
        if [[ -L "$deb" || ! -f "$deb" ]]; then
            log_fatal "Refusing symlink or non-regular package artifact in ${repo_dir}: ${deb}"
        fi
        if [[ "$(dirname "$deb")" != "$repo_dir" ]]; then
            log_fatal "Refusing nested package artifact in ${repo_dir}: ${deb}"
        fi
        base="$(basename "$deb")"
        if [[ ! "$base" =~ $deb_name_re || "$base" == *".."* ]]; then
            log_fatal "Refusing hidden or unsafe package filename in ${repo_dir}: ${deb}"
        fi
        deb_count=$(( deb_count + 1 ))
    done < <(find "$repo_dir" -mindepth 1 -name '*.deb' -print0)
    (( deb_count > 0 )) || log_fatal "No .deb packages found in local repository ${repo_dir}."
}

_pg_write_debs_manifest() {
    local repo_dir="${1:-$LOCAL_REPO_DIR}"
    repo_dir="${repo_dir%/}"
    local manifest="${repo_dir}/.rvdk-debs.sha256"
    _pg_verify_local_repo_debs "$repo_dir"
    if [[ -L "$manifest" ]]; then
        log_fatal "Refusing symlinked package manifest: ${manifest}"
    fi

    local -a debs=()
    local deb
    while IFS= read -r -d '' deb; do
        debs+=("$deb")
    done < <(find "$repo_dir" -mindepth 1 -maxdepth 1 -type f -name '*.deb' -print0)

    (( ${#debs[@]} > 0 )) || log_fatal "No .deb packages found in ${repo_dir} to stamp in ${manifest}."

    local -a sorted_names=()
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] && sorted_names+=("$name")
    done < <(
        local _d
        for _d in "${debs[@]}"; do
            basename "$_d"
        done | LC_ALL=C sort -u
    )

    local deb_name_re='^[A-Za-z0-9][A-Za-z0-9._+%:~-]*\.deb$'
    local manifest_body="" digest
    for name in "${sorted_names[@]}"; do
        if [[ ! "$name" =~ $deb_name_re || "$name" == *".."* ]]; then
            log_fatal "Refusing unsafe package filename in ${repo_dir}: ${name}"
        fi
        deb="${repo_dir}/${name}"
        if [[ -L "$deb" || ! -f "$deb" ]]; then
            log_fatal "Refusing symlink or non-regular package artifact in ${repo_dir}: ${deb}"
        fi
        digest="$(rvdk_sha256_file "$deb")"
        [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || log_fatal "Invalid SHA-256 digest computed for ${deb}."
        manifest_body+="${digest}  ${name}"$'\n'
    done

    printf '%s' "$manifest_body" | rvdk_atomic_write "$manifest" 0644 root:root
}

_pg_verify_debs_manifest() {
    local repo_dir="${1:-$LOCAL_REPO_DIR}"
    repo_dir="${repo_dir%/}"
    local manifest="${repo_dir}/.rvdk-debs.sha256"
    [[ -n "$repo_dir" && -d "$repo_dir" && ! -L "$repo_dir" ]] || return 1
    [[ -z "$(find "$repo_dir" -mindepth 1 \( -type l -o -type d \) -print -quit 2>/dev/null)" ]] || return 1
    [[ -f "$manifest" && ! -L "$manifest" && -s "$manifest" ]] || return 1

    local entry_re='^([0-9a-fA-F]{64})  ([A-Za-z0-9][A-Za-z0-9._+%:~-]*\.deb)$'
    local deb_name_re='^[A-Za-z0-9][A-Za-z0-9._+%:~-]*\.deb$'
    local -A expected_hashes=()
    local line expected_sha fname deb_path actual_sha
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -n "$line" ]] || return 1
        [[ "$line" =~ $entry_re ]] || return 1
        expected_sha="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
        fname="${BASH_REMATCH[2]}"
        [[ "$fname" != *".."* ]] || return 1
        [[ -z "${expected_hashes["$fname"]:-}" ]] || return 1
        deb_path="${repo_dir}/${fname}"
        [[ -f "$deb_path" && ! -L "$deb_path" ]] || return 1
        actual_sha="$(rvdk_sha256_file "$deb_path")"
        [[ "$actual_sha" == "$expected_sha" ]] || return 1
        expected_hashes["$fname"]="$expected_sha"
    done < "$manifest"

    (( ${#expected_hashes[@]} > 0 )) || return 1

    local actual_count=0 deb
    while IFS= read -r -d '' deb; do
        [[ -f "$deb" && ! -L "$deb" ]] || return 1
        [[ "$(dirname "$deb")" == "$repo_dir" ]] || return 1
        fname="$(basename "$deb")"
        [[ "$fname" =~ $deb_name_re && "$fname" != *".."* ]] || return 1
        [[ -n "${expected_hashes["$fname"]:-}" ]] || return 1
        actual_count=$(( actual_count + 1 ))
    done < <(find "$repo_dir" -mindepth 1 -name '*.deb' -print0)

    (( actual_count == ${#expected_hashes[@]} )) || return 1
    return 0
}

_pg_stage_built_debs() {
    local work_dir="$1"
    local repo_dir="${2:-$LOCAL_REPO_DIR}"
    work_dir="${work_dir%/}"
    repo_dir="${repo_dir%/}"
    if [[ -z "$work_dir" || -L "$work_dir" || ! -d "$work_dir" ]]; then
        log_fatal "Refusing symlinked or non-directory build work directory: ${work_dir}"
    fi
    if [[ -z "$repo_dir" || -L "$repo_dir" || ! -d "$repo_dir" ]]; then
        log_fatal "Refusing symlinked or non-directory local repo directory: ${repo_dir}"
    fi

    local had_nullglob="false" had_dotglob="false"
    if shopt -q nullglob; then had_nullglob="true"; fi
    if shopt -q dotglob; then had_dotglob="true"; fi
    shopt -s nullglob dotglob
    local debs=("${work_dir}"/*.deb)
    if [[ "$had_nullglob" == "false" ]]; then shopt -u nullglob; fi
    if [[ "$had_dotglob" == "false" ]]; then shopt -u dotglob; fi

    (( ${#debs[@]} > 0 )) || log_fatal "No .deb artifacts produced in ${work_dir}."

    local deb_name_re='^[A-Za-z0-9][A-Za-z0-9._+%:~-]*\.deb$'
    local deb base
    for deb in "${debs[@]}"; do
        if [[ -L "$deb" || ! -f "$deb" ]]; then
            log_fatal "Refusing symlink or non-regular build artifact from ${BUILD_USER:-build}: ${deb}"
        fi
        base="$(basename "$deb")"
        if [[ ! "$base" =~ $deb_name_re || "$base" == *".."* ]]; then
            log_fatal "Refusing hidden or unsafe build artifact filename from ${BUILD_USER:-build}: ${deb}"
        fi
        if [[ -L "${repo_dir}/${base}" ]]; then
            log_fatal "Refusing symlinked destination in ${repo_dir}: ${base}"
        fi
    done

    for deb in "${debs[@]}"; do
        if [[ -L "$deb" || ! -f "$deb" ]]; then
            log_fatal "Refusing symlink or non-regular build artifact from ${BUILD_USER:-build}: ${deb}"
        fi
        install -m 0644 -o root -g root "$deb" "${repo_dir}/"
    done
}

update_local_repo() {
    _pg_verify_local_repo_debs "$LOCAL_REPO_DIR"
    if ! _pg_verify_debs_manifest "$LOCAL_REPO_DIR"; then
        log_fatal "Refusing to index ${LOCAL_REPO_DIR}: local .deb artifacts failed .rvdk-debs.sha256 integrity verification."
    fi
    chmod 0755 /var/lib/rvdk /var/lib/rvdk/pgdg-riscv64 "$PG_LIB_ROOT" "$LOCAL_REPO_DIR" 2>/dev/null || true
    (
        cd "$LOCAL_REPO_DIR"
        rm -f InRelease Release Release.gpg Packages Packages.gz Packages.xz Packages.bz2 Packages.lzma Packages.zst
        dpkg-scanpackages . /dev/null > Packages 2>/dev/null
        gzip -9cn Packages > Packages.gz
        chmod 0644 Packages Packages.gz
        local _deb
        while IFS= read -r -d '' _deb; do
            if [[ -L "$_deb" || ! -f "$_deb" ]]; then
                log_fatal "Refusing symlink or non-regular package artifact in ${LOCAL_REPO_DIR}: ${_deb}"
            fi
            chmod 0644 "$_deb"
        done < <(find . -mindepth 1 -name '*.deb' -print0)
        if command -v apt-ftparchive >/dev/null 2>&1; then
            apt-ftparchive release . > Release 2>/dev/null
        else
            {
                printf 'Origin: RVDK\nLabel: RVDK-PGDG\nSuite: local\nCodename: local\nDate: %s\nSHA256:\n' \
                    "$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')"
                for _idx in Packages Packages.gz; do
                    printf ' %s %16d %s\n' \
                        "$(rvdk_sha256_file "$_idx")" \
                        "$(wc -c < "$_idx" | tr -d '[:space:]')" \
                        "$_idx"
                done
            } > Release
        fi
        chmod 0644 Release
    )
    printf '%s\n' "$WANT_LOCAL_LIST" | rvdk_atomic_write "$LOCAL_LIST" 0644
    if rvdk_apt_has_lists; then
        apt-get update \
            -o Dir::Etc::sourcelist="$LOCAL_LIST" \
            -o Dir::Etc::sourceparts="-" \
            -o APT::Get::List-Cleanup="0" -q
    else
        rvdk_apt_update
    fi
}

_pg_reconcile_installed_local_repo() {
    if [[ -L "$LOCAL_REPO_DIR" ]]; then
        log_fatal "Local repository directory '${LOCAL_REPO_DIR}' must not be a symbolic link."
    fi
    if [[ -d "$LOCAL_REPO_DIR" ]] && [[ -n "$(find "$LOCAL_REPO_DIR" -mindepth 1 \( -name '*.deb' -o -type l -o -type d \) -print -quit 2>/dev/null)" ]]; then
        _pg_verify_local_repo_debs "$LOCAL_REPO_DIR"
        if ! _pg_verify_debs_manifest "$LOCAL_REPO_DIR"; then
            log_warn "Cached PGDG packages in ${LOCAL_REPO_DIR} failed .rvdk-debs.sha256 verification; purging untrusted local repository and ${LOCAL_LIST}."
            _pg_purge_local_repo_cache "$LOCAL_REPO_DIR"
            rm -f "$LOCAL_LIST"
            return 0
        fi
        if command -v dpkg-scanpackages >/dev/null 2>&1; then
            if [[ ! -f "${LOCAL_REPO_DIR}/Release" ]] || ! printf '%s\n' "$WANT_LOCAL_LIST" | cmp -s - "$LOCAL_LIST" 2>/dev/null; then
                update_local_repo
                log_ok "Refreshed local PGDG repository metadata (${LOCAL_REPO_DIR}/Release)"
            fi
        fi
    elif [[ -e "$LOCAL_LIST" || -L "$LOCAL_LIST" ]]; then
        log_warn "Local PGDG source list ${LOCAL_LIST} exists without verified packages in ${LOCAL_REPO_DIR}; removing stale source list."
        rm -f "$LOCAL_LIST"
    fi
}

# 2. Install PostgreSQL 19.0 (Verified Precompiled Bundle -> Unprivileged PGDG Source Fallback)
rvdk_prog 15 "PG 19.0: checking postgresql-${PG_VERSION} (>= ${PG_CATALOG_VERSION}) package state..."
PACKAGES_CHANGED="false"
if _pg_pkg_meets_version "postgresql-${PG_VERSION}" "$PG_CATALOG_VERSION" \
    && _pg_pkg_meets_version "postgresql-client-${PG_VERSION}" "$PG_CATALOG_VERSION" \
    && [[ "$FORCE_BUILD" == "false" ]]; then
    _pg_reconcile_installed_local_repo
    log_skip "postgresql-${PG_VERSION} (>= ${PG_CATALOG_VERSION}) is already installed (pass --force-build to recompile)"
else
    if [[ -L "$LOCAL_REPO_DIR" ]]; then
        log_fatal "Local repository directory '${LOCAL_REPO_DIR}' must not be a symbolic link."
    fi
    mkdir -p /var/lib/rvdk /var/lib/rvdk/pgdg-riscv64 "$PG_LIB_ROOT" "$LOCAL_REPO_DIR"
    chmod 0755 /var/lib/rvdk /var/lib/rvdk/pgdg-riscv64 "$PG_LIB_ROOT" "$LOCAL_REPO_DIR" 2>/dev/null || true
    rvdk_prog 20 "PG 19.0: verifying repository & archive prerequisites..."
    rvdk_apt_ensure curl ca-certificates zstd dpkg-dev gnupg lsb-release rsync

    if [[ "$FORCE_BUILD" == "false" ]]; then
        HAVE_VERIFIED_LOCAL_DEBS="false"
        if [[ -n "$(find "$LOCAL_REPO_DIR" -mindepth 1 \( -name '*.deb' -o -type l -o -type d \) -print -quit 2>/dev/null)" ]]; then
            _pg_verify_local_repo_debs "$LOCAL_REPO_DIR"
            if _pg_verify_debs_manifest "$LOCAL_REPO_DIR" \
                && _pg_local_repo_has_pkg_version "$LOCAL_REPO_DIR" "postgresql-${PG_VERSION}" "$PG_CATALOG_VERSION"; then
                HAVE_VERIFIED_LOCAL_DEBS="true"
                log_skip "Using verified local PGDG packages (${LOCAL_REPO_DIR})"
            else
                log_warn "Cached PGDG packages in ${LOCAL_REPO_DIR} are missing postgresql-${PG_VERSION} >= ${PG_CATALOG_VERSION} or failed .rvdk-debs.sha256 verification; purging stale/untrusted cache and re-acquiring verified packages."
                _pg_purge_local_repo_cache "$LOCAL_REPO_DIR"
            fi
        fi

        if [[ "$HAVE_VERIFIED_LOCAL_DEBS" == "false" ]]; then
            EXPECTED_BUNDLE_SHA="$(printf '%s' "$BUNDLE_SHA256" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            if [[ -z "$EXPECTED_BUNDLE_SHA" && -z "${PG_PREBUILT_DEB_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_BUNDLE_SHA="$(_pg_pinned_bundle_sha256 "$TARGET_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            fi
            if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" != "true" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                if [[ -n "${PG_PREBUILT_DEB_URL:-}" ]]; then
                    log_fatal "Refusing to trust unpinned PG_PREBUILT_DEB_URL (${BUNDLE_URL}) without --bundle-sha256 <hex64>, --allow-remote-sha256, or --force-build."
                fi
                if [[ "${PREBUILT_ONLY:-false}" == "true" ]]; then
                    log_fatal "No pinned SHA-256 digest is recorded for ${BUNDLE_NAME} (${TARGET_SLUG}) and --prebuilt-only was requested. Pass --bundle-sha256 <hex64> or --allow-remote-sha256."
                fi
                log_warn "No pinned SHA-256 digest is recorded in catalog/bundles.json for ${BUNDLE_NAME} (${TARGET_SLUG}); falling back to verified PGDG source compilation (--force-build)..."
                FORCE_BUILD="true"
            else
                if [[ -n "$EXPECTED_BUNDLE_SHA" ]] && [[ ! "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
                    log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                fi
                if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" && "$BUNDLE_URL" != https://* ]]; then
                    log_fatal "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL (${BUNDLE_URL}); use https:// or pass an explicit --bundle-sha256 <hex64> pin."
                fi
                rvdk_prog 35 "PG 19.0: pulling ${TARGET_SLUG} base defaults binary bundle..."
                log_info "Pulling precompiled ${TARGET_SLUG} bundle from ${BUNDLE_URL}..."
                _PG_TMP_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/rvdk-pg19-bundle.XXXXXX")"
                if _pg_curl "$BUNDLE_URL" -fL --retry 3 -o "$_PG_TMP_ARCHIVE"; then
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" ]]; then
                        if _pg_curl "${BUNDLE_URL}.sha256" -fsSL --retry 3 -o "${_PG_TMP_ARCHIVE}.sha256"; then
                            EXPECTED_BUNDLE_SHA="$(awk '{print tolower($1); exit}' "${_PG_TMP_ARCHIVE}.sha256")"
                        elif [[ "$SKIP_BUNDLE_SHA" != "true" ]]; then
                            rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256"
                            _PG_TMP_ARCHIVE=""
                            log_fatal "Fail-closed security check: missing SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                        fi
                    fi
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                        rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256"
                        _PG_TMP_ARCHIVE=""
                        log_fatal "Fail-closed security check: empty SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                    fi
                    if [[ -n "$EXPECTED_BUNDLE_SHA" ]]; then
                        [[ "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]] || log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                        ACTUAL_BUNDLE_SHA="$(rvdk_sha256_file "$_PG_TMP_ARCHIVE")"
                        if [[ "$ACTUAL_BUNDLE_SHA" != "$EXPECTED_BUNDLE_SHA" ]]; then
                            rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256"
                            _PG_TMP_ARCHIVE=""
                            log_fatal "SHA-256 MISMATCH on ${BUNDLE_URL}! Expected ${EXPECTED_BUNDLE_SHA}, got ${ACTUAL_BUNDLE_SHA}."
                        fi
                        log_ok "Verified bundle SHA-256: ${ACTUAL_BUNDLE_SHA:0:16}..."
                    fi
                    _PG_TMP_STAGE="$(mktemp -d)"
                    chmod 0755 "$_PG_TMP_STAGE"
                    tar --no-same-owner --no-same-permissions -I zstd -xf "$_PG_TMP_ARCHIVE" -C "$_PG_TMP_STAGE"
                    rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256"
                    _PG_TMP_ARCHIVE=""
                    _pg_verify_local_repo_debs "$_PG_TMP_STAGE"
                    rm -f "${_PG_TMP_STAGE}"/*-dbgsym_*.deb
                    if ! compgen -G "${_PG_TMP_STAGE}/*.deb" >/dev/null 2>&1; then
                        log_fatal "No installable .deb packages found in prebuilt bundle ${BUNDLE_URL}."
                    fi
                    _pg_purge_local_repo_cache "$LOCAL_REPO_DIR"
                    _pg_stage_built_debs "$_PG_TMP_STAGE" "$LOCAL_REPO_DIR"
                    rm -rf "$_PG_TMP_STAGE"
                    _PG_TMP_STAGE=""
                    _pg_write_debs_manifest "$LOCAL_REPO_DIR"
                    log_ok "Extracted verified PostgreSQL 19.0 bundle to ${LOCAL_REPO_DIR}"
                else
                    rm -f "$_PG_TMP_ARCHIVE" "${_PG_TMP_ARCHIVE}.sha256"
                    _PG_TMP_ARCHIVE=""
                    if [[ -n "$EXPECTED_BUNDLE_SHA" || -n "${PG_PREBUILT_DEB_URL:-}" || "${PREBUILT_ONLY:-false}" == "true" ]]; then
                        log_fatal "Failed to download prebuilt bundle from ${BUNDLE_URL} (pass --force-build to compile from source)."
                    fi
                    log_warn "No prebuilt bundle published at ${BUNDLE_URL}; falling back to verified PGDG source compile (--force-build)..."
                    FORCE_BUILD="true"
                fi
            fi
        fi
        if [[ "$FORCE_BUILD" == "false" ]]; then
            rvdk_prog 50 "PG 19.0: indexing local PGDG repository..."
            update_local_repo
            # Verify prebuilt bundle shared-library ABI is satisfiable on this OS
            # (e.g. Debian/RockOS vs Ubuntu 24.04 libicu/libldap SONAME boundaries).
            _sim_out=""
            if ! _sim_out="$(apt-get install -s --no-install-recommends "postgresql-${PG_VERSION}" "postgresql-client-${PG_VERSION}" 2>&1)"; then
                if [[ "${PREBUILT_ONLY:-false}" == "true" ]]; then
                    log_fatal "Prebuilt PostgreSQL ${PG_VERSION} bundle (${TARGET_SLUG}) has unmet host OS dependencies under --prebuilt-only:\n${_sim_out}"
                fi
                log_warn "Prebuilt PostgreSQL ${PG_VERSION} bundle (${TARGET_SLUG}) is ABI-incompatible with host OS (${RVDK_OS_ID:-linux}); purging incompatible .debs and falling back to verified PGDG source compilation..."
                _pg_purge_local_repo_cache "$LOCAL_REPO_DIR"
                rm -f "$LOCAL_LIST"
                FORCE_BUILD="true"
            fi
        fi
    fi

    if [[ "$FORCE_BUILD" == "true" ]]; then
        _PG_BUILD_ACTIVE="true"
        _pg_purge_local_repo_cache "$LOCAL_REPO_DIR"
        rvdk_prog 25 "PG 19.0: preparing verified PGDG source build (${TARGET_SLUG})..."
        log_info "Executing unprivileged PGDG source build (--force-build) for ${TARGET_SLUG}..."

        PGDG_KEY_PATH="/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc"
        PGDG_EXPECTED_FPR="B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8"
        install -d -m 0755 /usr/share/postgresql-common/pgdg
        _PG_TMP_KEY="$(mktemp)"
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 https://www.postgresql.org/media/keys/ACCC4CF8.asc -o "$_PG_TMP_KEY"
        _PG_TMP_GPGHOME="$(mktemp -d)"
        chmod 0700 "$_PG_TMP_GPGHOME"
        ACTUAL_FPR="$(GNUPGHOME="$_PG_TMP_GPGHOME" gpg --batch --with-colons --show-keys "$_PG_TMP_KEY" 2>/dev/null | awk -F: '$1 == "fpr" {print toupper($10); exit}' || true)"
        rm -rf "$_PG_TMP_GPGHOME"
        _PG_TMP_GPGHOME=""
        if [[ "$ACTUAL_FPR" != "$PGDG_EXPECTED_FPR" ]]; then
            rm -f "$_PG_TMP_KEY"
            _PG_TMP_KEY=""
            log_fatal "PGDG GPG key fingerprint mismatch! Expected ${PGDG_EXPECTED_FPR}, got '${ACTUAL_FPR:-none}'."
        fi
        rvdk_atomic_write "$PGDG_KEY_PATH" 0644 < "$_PG_TMP_KEY"
        rm -f "$_PG_TMP_KEY"
        _PG_TMP_KEY=""
        log_ok "Verified PGDG signing key fingerprint (${PGDG_EXPECTED_FPR})"

        CODENAME="$(lsb_release -cs 2>/dev/null || awk -F= '/^VERSION_CODENAME=/ {gsub(/["'\'']/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || echo sid)"
        case "$CODENAME" in
            resolute|noble|jammy|plucky|questing) ;;
            jupiter|mantic|*bianbu*)              CODENAME="noble" ;;
            forky|trixie|bookworm|sid|n/a|"") CODENAME="sid" ;;
            *)
                if [[ "${RVDK_OS_ID:-}" == "ubuntu" || "${RVDK_OS_ID:-}" == "bianbu" ]]; then
                    CODENAME="noble"
                else
                    CODENAME="sid"
                fi
                ;;
        esac
        PGDG_LIST="/etc/apt/sources.list.d/pgdg.list"
        printf 'deb-src [signed-by=%s] https://apt.postgresql.org/pub/repos/apt %s-pgdg main %s\n' \
            "$PGDG_KEY_PATH" "$CODENAME" "$PG_VERSION" | rvdk_atomic_write "$PGDG_LIST" 0644
        if [[ "${RVDK_NO_APT_UPDATE:-0}" == "1" ]] && rvdk_apt_has_lists; then
            apt-get update \
                -o Dir::Etc::sourcelist="$PGDG_LIST" \
                -o Dir::Etc::sourceparts="-" \
                -o APT::Get::List-Cleanup="0" -q
        else
            RVDK_NO_APT_UPDATE="0"
            rvdk_apt_update
        fi
        rvdk_apt_ensure debhelper build-essential liburing-dev libzstd-dev liblz4-dev bc time fakeroot

        rvdk_kit_probe_cflags gcc
        OPT_FLAGS="$RVDK_OPT_CFLAGS"
        log_info "Selected compiler ISA flags: ${OPT_FLAGS}"

        DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)"
        BUILD_USER="_apt"
        if ! id -u "$BUILD_USER" >/dev/null 2>&1; then
            BUILD_USER="nobody"
        fi
        BUILD_GRP="$(id -gn "$BUILD_USER" 2>/dev/null || echo "nogroup")"

        mkdir -p "$BUILD_DIR" "${BUILD_DIR}/home"
        chmod 0755 /var/lib/rvdk /var/lib/rvdk/pgdg-riscv64 "$PG_LIB_ROOT" "$BUILD_DIR"
        chown -R "${BUILD_USER}:${BUILD_GRP}" "$BUILD_DIR"

        if ! _pg_pkg_meets_version "postgresql-common-dev" "$PG_COMMON_MIN_VERSION" \
            || ! _pg_pkg_meets_version "postgresql-common" "$PG_COMMON_MIN_VERSION"; then
            rvdk_prog 35 "PG 19.0: compiling postgresql-common (>= ${PG_COMMON_MIN_VERSION}) as ${BUILD_USER}..."
            rm -rf "${BUILD_DIR:?}"/*
            mkdir -p "${BUILD_DIR}/home" "${BUILD_DIR}/work"
            chown -R "${BUILD_USER}:${BUILD_GRP}" "$BUILD_DIR"
            apt-get build-dep --only-source "${APT_FLAGS[@]}" postgresql-common
            # shellcheck disable=SC2016
            _pg_run_build \
                bash -Eeuo pipefail -c 'cd "$1/work" && apt-get source --only-source --compile postgresql-common' _ "$BUILD_DIR"
            _pg_stage_built_debs "${BUILD_DIR}/work" "$LOCAL_REPO_DIR"
            _pg_write_debs_manifest "$LOCAL_REPO_DIR"
            update_local_repo
            apt-get install "${APT_FLAGS[@]}" postgresql-common postgresql-common-dev
        fi

        rvdk_prog 45 "PG 19.0: compiling postgresql-${PG_VERSION} (${CPU_MTUNE:-generic}) as ${BUILD_USER}..."
        rm -rf "${BUILD_DIR:?}"/*
        mkdir -p "${BUILD_DIR}/home" "${BUILD_DIR}/work"
        chown -R "${BUILD_USER}:${BUILD_GRP}" "$BUILD_DIR"
        apt-get build-dep --only-source "${APT_FLAGS[@]}" "postgresql-${PG_VERSION}"
        # shellcheck disable=SC2016
        _pg_run_build \
            bash -Eeuo pipefail -c 'cd "$1/work" && apt-get source --only-source --compile "postgresql-$2"' _ "$BUILD_DIR" "$PG_VERSION"
        _pg_stage_built_debs "${BUILD_DIR}/work" "$LOCAL_REPO_DIR"
        rm -f "${LOCAL_REPO_DIR}"/*-dbgsym_*.deb
        [[ "$KEEP_BUILD_DIR" != "true" ]] && rm -rf "$BUILD_DIR"
        _PG_BUILD_ACTIVE="false"
        _pg_write_debs_manifest "$LOCAL_REPO_DIR"
        update_local_repo
    fi

    rvdk_prog 60 "PG 19.0: installing postgresql-${PG_VERSION} packages..."
    rvdk_apt_update
    apt-get install "${APT_FLAGS[@]}" "postgresql-${PG_VERSION}" "postgresql-client-${PG_VERSION}"
    PACKAGES_CHANGED="true"
    log_ok "Installed PostgreSQL ${PG_VERSION} (${TARGET_SLUG})"
fi

PG_UNIT="postgresql@${PG_VERSION}-main.service"

# Ensure the ${PG_VERSION}/main cluster exists.
# postgresql-common (>= 297) skips create_main_cluster() during postinst when
# another major version cluster (e.g. 18/main alongside 19/main) already exists.
PG_CLUSTER_CONF="/etc/postgresql/${PG_VERSION}/main/postgresql.conf"
if [[ ! -f "$PG_CLUSTER_CONF" ]]; then
    if [[ -d "/etc/postgresql/${PG_VERSION}/main" && ! -L "/etc/postgresql/${PG_VERSION}/main" ]]; then
        rm -rf "/etc/postgresql/${PG_VERSION}/main"
    fi
    log_info "Initializing PostgreSQL ${PG_VERSION}/main cluster via pg_createcluster..."
    _pg_locale="${LANG:-C.UTF-8}"
    if [[ -r /etc/default/locale ]]; then
        _sys_lang="$(awk -F= '/^LANG=/ {gsub(/["'\'']/, "", $2); print $2; exit}' /etc/default/locale 2>/dev/null || true)"
        [[ -n "$_sys_lang" ]] && _pg_locale="$_sys_lang"
    fi
    env -u LC_ALL -u LC_CTYPE -u LANGUAGE LANG="$_pg_locale" pg_createcluster -u postgres --no-status "${PG_VERSION}" main
    if [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload
    fi
    log_ok "Initialized PostgreSQL ${PG_VERSION}/main cluster"
fi

# 3. Relocate PGDATA Cluster (only if NVMe mount is present)
CLUSTER_MIGRATED="false"
if [[ -n "$DATA_MOUNT" ]] && mountpoint -q "$DATA_MOUNT" 2>/dev/null; then
    TARGET_PGDATA="${DATA_MOUNT}/postgresql/${PG_VERSION}/main"
    if [[ -f "${TARGET_PGDATA}/PG_VERSION" ]]; then
        log_skip "PostgreSQL ${PG_VERSION} cluster already initialized at ${TARGET_PGDATA}"
    else
        if [[ -e "$TARGET_PGDATA" || -L "$TARGET_PGDATA" ]]; then
            if [[ -d "$TARGET_PGDATA" && ! -L "$TARGET_PGDATA" && -z "$(ls -A "$TARGET_PGDATA" 2>/dev/null)" ]]; then
                rmdir "$TARGET_PGDATA"
            else
                log_fatal "Target PGDATA '${TARGET_PGDATA}' already exists without PG_VERSION; refusing to overwrite."
            fi
        fi
        rvdk_prog 72 "PG 19.0: migrating PGDATA cluster to ${TARGET_PGDATA}..."
        systemctl stop "$PG_UNIT" 2>/dev/null || true
        install -d -m 0755 -o postgres -g postgres "${DATA_MOUNT}/postgresql" "$(dirname "$TARGET_PGDATA")"
        _PG_MIGRATING_DIR="${TARGET_PGDATA}.migrating"
        rm -rf "$_PG_MIGRATING_DIR"
        install -d -m 0700 -o postgres -g postgres "$_PG_MIGRATING_DIR"
        rsync -a --delete "/var/lib/postgresql/${PG_VERSION}/main/" "${_PG_MIGRATING_DIR}/"
        sync
        mv "$_PG_MIGRATING_DIR" "$TARGET_PGDATA"
        _PG_MIGRATING_DIR=""
        CLUSTER_MIGRATED="true"
        log_ok "Migrated PostgreSQL ${PG_VERSION} cluster to ${TARGET_PGDATA}"
    fi
else
    TARGET_PGDATA="/var/lib/postgresql/${PG_VERSION}/main"
fi

# 4. Stage Minimal Infrastructure Drop-In (Preserving Pure PostgreSQL 19 Base Defaults)
rvdk_prog 82 "PG 19.0: converging minimal base-defaults drop-in & HBA..."
CONF_DIR="/etc/postgresql/${PG_VERSION}/main/conf.d"
CONF_FILE="${CONF_DIR}/99-rvdk-base.conf"
install -d -m 0755 -o postgres -g postgres "$CONF_DIR"

WANT_PG_CONF="# Managed by RVDK (postgresql/19-0-base/forge.sh)
# Preserves PostgreSQL 19 upstream/Debian base defaults (auto-scaling io_method=worker,
# jit=off, default_toast_compression=lz4, max_locks_per_transaction=128, log_lock_waits=on).
data_directory = '${TARGET_PGDATA}'
listen_addresses = '${PG_LISTEN}'"

CONF_CHANGED="false"
if ! printf '%s\n' "$WANT_PG_CONF" | cmp -s - "$CONF_FILE" 2>/dev/null; then
    printf '%s\n' "$WANT_PG_CONF" | rvdk_atomic_write "$CONF_FILE" 0644 postgres:postgres
    CONF_CHANGED="true"
fi

HBA_FILE="/etc/postgresql/${PG_VERSION}/main/pg_hba.conf"
HBA_CHANGED="false"
if [[ -n "$ALLOW_CIDR" && -f "$HBA_FILE" ]]; then
    LEGACY_HBA_RULE="host    all             all             ${ALLOW_CIDR}            scram-sha-256"
    WANT_HBA_RULE="${LEGACY_HBA_RULE} # RVDK-MANAGED-CIDR"
    if grep -qxF "$WANT_HBA_RULE" "$HBA_FILE"; then
        log_skip "pg_hba.conf RVDK CIDR rule already converged (${ALLOW_CIDR})"
    elif grep -qF '# RVDK-MANAGED-CIDR' "$HBA_FILE"; then
        awk -v rule="$WANT_HBA_RULE" '
            /# RVDK-MANAGED-CIDR/ {
                if (!replaced) {
                    print rule
                    replaced = 1
                }
                next
            }
            { print }
        ' "$HBA_FILE" | rvdk_atomic_write "$HBA_FILE" 0640 postgres:postgres
        HBA_CHANGED="true"
    elif grep -qxF "$LEGACY_HBA_RULE" "$HBA_FILE"; then
        log_skip "pg_hba.conf rule for ${ALLOW_CIDR} already present"
    else
        awk -v rule="$WANT_HBA_RULE" '1; END { print rule }' "$HBA_FILE" | rvdk_atomic_write "$HBA_FILE" 0640 postgres:postgres
        HBA_CHANGED="true"
    fi
fi

# Guard stateful data/storage/broker daemons against unattended `needrestart` bounces during APT upgrades
if [[ -d /etc/needrestart ]] || dpkg-query -W -f='${Status}\n' needrestart 2>/dev/null | grep -qx "install ok installed"; then
    NEEDRESTART_DROPIN="/etc/needrestart/conf.d/90-rvdk-stateful.conf"
    WANT_NEEDRESTART="# Managed by RVDK — defer automatic restarts of stateful data/storage/broker services
# during APT library upgrades so active PostgreSQL io_uring clusters, NFSv4 grace
# leases, and MQTT/ntfy sessions are only restarted during controlled windows.
\$nrconf{override_rc}{qr(^(?:postgresql|nfs-ganesha|nfs-server|nfs-kernel-server|rpcbind|mosquitto|ntfy)(?:@|\\.|\$))} = 0;"
    if ! printf '%s\n' "$WANT_NEEDRESTART" | cmp -s - "$NEEDRESTART_DROPIN" 2>/dev/null; then
        printf '%s\n' "$WANT_NEEDRESTART" | rvdk_atomic_write "$NEEDRESTART_DROPIN" 0644
        log_ok "Deferred automatic needrestart bounces for stateful services (${NEEDRESTART_DROPIN})"
    fi
fi

# 5. Zero-Disruption Cluster Activation (cluster-scoped; restart ONLY when required)
rvdk_unmask_units postgresql.service "$PG_UNIT"
systemctl enable postgresql >/dev/null 2>&1 || true

if ! systemctl is-active --quiet "$PG_UNIT" 2>/dev/null; then
    systemctl start "$PG_UNIT"
elif [[ "$PACKAGES_CHANGED" == "true" || "$CLUSTER_MIGRATED" == "true" || "$CONF_CHANGED" == "true" ]]; then
    systemctl restart "$PG_UNIT"
elif [[ "$HBA_CHANGED" == "true" ]]; then
    systemctl reload "$PG_UNIT"
    log_ok "Reloaded pg_hba.conf online with zero connection drops"
else
    log_skip "PostgreSQL ${PG_VERSION} cluster already active and converged (zero restarts)"
fi

# 6. Optional Declarative PostgreSQL Tablespace Registration (--register-tablespace <name>:<dir>)
for _ts_spec in ${TABLESPACE_SPECS[@]+"${TABLESPACE_SPECS[@]}"}; do
    _ts_name="${_ts_spec%%:*}"
    _ts_dir="$(rvdk_normalize_mount_path "${_ts_spec#*:}")"
    install -d -m 0700 -o postgres -g postgres "$_ts_dir"
    _exists_ts="$(run_as_user postgres psql --cluster "${PG_VERSION}/main" -v ts="$_ts_name" -tAc "SELECT 1 FROM pg_tablespace WHERE spcname = :'ts';" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$_exists_ts" != "1" ]]; then
        _escaped_loc="${_ts_dir//\'/\'\'}"
        run_as_user postgres psql --cluster "${PG_VERSION}/main" -c "CREATE TABLESPACE \"${_ts_name}\" LOCATION '${_escaped_loc}';" >/dev/null
        log_ok "Registered PostgreSQL Tablespace '${_ts_name}' -> ${_ts_dir}"
    else
        log_skip "PostgreSQL Tablespace '${_ts_name}' already registered"
    fi
done

ACTIVE_IO="$(run_as_user postgres psql --cluster "${PG_VERSION}/main" -tAc 'SHOW io_method;' 2>/dev/null | xargs || echo "worker")"
ACTIVE_PORT="$(run_as_user postgres psql --cluster "${PG_VERSION}/main" -tAc 'SHOW port;' 2>/dev/null | xargs || echo "5432")"
ACTIVE_VER="$(run_as_user postgres psql --cluster "${PG_VERSION}/main" -tAc 'SHOW server_version;' 2>/dev/null | awk '{print $1}' || echo "$PG_CATALOG_VERSION")"
rvdk_prog 100 "PostgreSQL ${ACTIVE_VER} base defaults (${ACTIVE_IO}) online"
log_ok "PostgreSQL ${ACTIVE_VER} base defaults online (port=${ACTIVE_PORT}, listen=${PG_LISTEN}, io_method=${ACTIVE_IO})"
