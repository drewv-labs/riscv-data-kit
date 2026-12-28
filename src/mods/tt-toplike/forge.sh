#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Module: Tenstorrent tt-toplike Telemetry TUI (riscv64)
# Path: riscv-data-kit/src/mods/tt-toplike/forge.sh
#
# Architecture & Supply-Chain Hardening:
#   • SHA-256 verifies precompiled RVDK catalog binary bundles (.tar.zst) keyed
#     by `<target_slug>` from `catalog/bundles.json`, falling back cleanly to
#     native Rust source compilation unless `--prebuilt-only` or a custom
#     unpinned URL is supplied.
#   • Installs the stripped native `tt-toplike` TUI binary directly to
#     `/usr/bin/tt-toplike` (with `/usr/bin/tt-toplike-tui` compatibility
#     symlink) alongside docs and declarative viz schemas — zero Rust toolchain
#     needed at install time and full `sudo secure_path` compatibility.
#   • Compiles upstream `tenstorrent/tt-toplike` safe defaults
#     (`tui,json-backend,linux-procfs,remote`; excludes invasive `luwen-backend`
#     to avoid UMD/ARC contention during workloads) with silicon-verified
#     `RUSTFLAGS` (no RVV/`zfhmin` SIGILL hazards on scalar RVA22 silicon).
#   • Enforces strict idempotency (`[SKIP]` on converged re-runs), optional
#     `--if-present` PCIe 0x1e52 gating, and passive `sysfs` hwmon telemetry
#     verification when a Tenstorrent accelerator is seated.
# ==============================================================================
set -Eeuo pipefail

ORIG_ARGS=("$@")
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
# shellcheck disable=SC2034 # Consumed by lib/apt.sh rvdk_apt_ensure
APT_FLAGS=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../.." && pwd)"

# @RVDK_INLINE_LIBS: common kit apt progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:TT-TOPLIKE]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG="C.UTF-8" LC_ALL="C.UTF-8"; }
        rvdk_resolve_caller() { REAL_USER="${SUDO_USER:-root}"; REAL_GRP="root"; REAL_HOME="/root"; export REAL_USER REAL_GRP REAL_HOME; }
        rvdk_load_config_env() { :; }
        rvdk_sha256_file() { sha256sum "$1" | awk '{print tolower($1)}'; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _own="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_own" ]] && chown "$_own" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
        rvdk_kv_load() { :; }
        rvdk_kv_write() {
            local _dst="$1" _mode="${2:-0644}" _hdr="${3:-}"
            shift 3
            {
                [[ -n "$_hdr" ]] && printf '# %s\n' "$_hdr"
                local _kv
                for _kv in "$@"; do
                    printf '%s="%s"\n' "${_kv%%=*}" "${_kv#*=}"
                done
            } | rvdk_atomic_write "$_dst" "$_mode"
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

rvdk_log_init "RVDK:TT-TOPLIKE"

usage() {
    cat <<'EOF'
Usage: sudo rvdk mods/tt-toplike [options]

Options:
  --version <X.Y.Z>           tt-toplike upstream release version (default: 0.19.0)
  --if-present                Exit 0 with [SKIP] if no Tenstorrent PCIe device (vendor 0x1e52) is seated
  --force-build               Cold-compile native tt-toplike-tui from source & emit RVDK catalog .tar.zst bundle
  --jobs <N>                  Cap parallel Cargo/zstd build jobs during --force-build
  --prebuilt-only             Require verified prebuilt bundle (never fall back to source compilation)
  --keep-build-dir            Retain build workspace after --force-build
  --bundle-sha256 <hex64>     Expected SHA-256 digest for prebuilt .tar.zst bundle
  --allow-remote-sha256       Trust same-origin HTTPS .sha256 sidecar when --bundle-sha256 is unset
  --bundle-out-dir <dir>      Copy built .tar.zst bundle & .sha256 sidecar into <dir> after --force-build
  --soc <vendor/soc>          Explicit SoC target override
  --board <vendor/board>      Explicit board target override
  --no-apt-update             Skip redundant apt-get update calls
  --noprogbar                 Disable persistent bottom progress bar
  -h, --help                  Show this help message and exit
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
    TT_TOPLIKE_VERSION TT_TOPLIKE_PREBUILT_URL TT_TOPLIKE_PREBUILT_SHA256 RVDK_RELEASE_BASE

TT_TOPLIKE_VERSION="${TT_TOPLIKE_VERSION:-0.19.0}"
TT_TOPLIKE_VERSION="${TT_TOPLIKE_VERSION#v}"
IF_PRESENT="false"
FORCE_BUILD="false"
PREBUILT_ONLY="false"
KEEP_BUILD_DIR="false"
ALLOW_REMOTE_SHA="false"
SKIP_BUNDLE_SHA="false"
BUNDLE_SHA256="${TT_TOPLIKE_PREBUILT_SHA256:-}"
BUNDLE_OUT_DIR=""
BUILD_JOBS_OVERRIDE=""
RVDK_RELEASE_BASE="${RVDK_RELEASE_BASE:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
CLI_SOC=""
CLI_BOARD=""

_require_arg() {
    [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."
    return 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            _require_arg "$1" "${2:-}"
            TT_TOPLIKE_VERSION="${2#v}"
            shift 2 ;;
        --version=*)
            _vval="${1#*=}"
            _require_arg "--version" "$_vval"
            TT_TOPLIKE_VERSION="${_vval#v}"
            shift ;;
        --if-present)
            IF_PRESENT="true"; shift ;;
        --force-build|--force-rebuild-tt-toplike|--compile)
            FORCE_BUILD="true"; shift ;;
        --jobs|-j)
            _require_arg "$1" "${2:-}"; BUILD_JOBS_OVERRIDE="$2"; shift 2 ;;
        --jobs=*)
            _jval="${1#*=}"
            _require_arg "--jobs" "$_jval"
            BUILD_JOBS_OVERRIDE="$_jval"
            shift ;;
        --prebuilt-only)
            PREBUILT_ONLY="true"; shift ;;
        --keep-build-dir)
            KEEP_BUILD_DIR="true"; shift ;;
        --bundle-sha256)
            _require_arg "$1" "${2:-}"; BUNDLE_SHA256="$2"; shift 2 ;;
        --bundle-sha256=*)
            _hval="${1#*=}"
            _require_arg "--bundle-sha256" "$_hval"
            BUNDLE_SHA256="$_hval"
            shift ;;
        --allow-remote-sha256)
            ALLOW_REMOTE_SHA="true"; shift ;;
        --insecure-skip-sha256)
            SKIP_BUNDLE_SHA="true"; shift ;;
        --bundle-out-dir)
            _require_arg "$1" "${2:-}"; BUNDLE_OUT_DIR="$2"; shift 2 ;;
        --bundle-out-dir=*)
            _oval="${1#*=}"
            _require_arg "--bundle-out-dir" "$_oval"
            BUNDLE_OUT_DIR="$_oval"
            shift ;;
        --soc)
            _require_arg "$1" "${2:-}"; CLI_SOC="$2"; shift 2 ;;
        --board)
            _require_arg "$1" "${2:-}"; CLI_BOARD="$2"; shift 2 ;;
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

if [[ "$FORCE_BUILD" == "true" && "$PREBUILT_ONLY" == "true" ]]; then
    log_fatal "Conflicting options: --force-build and --prebuilt-only cannot be used together."
fi

if [[ "$SKIP_BUNDLE_SHA" == "true" ]]; then
    log_warn "SECURITY WARNING: --insecure-skip-sha256 enabled — prebuilt bundle SHA-256 verification is DISABLED!"
fi

[[ "$TT_TOPLIKE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] || log_fatal "Invalid --version '${TT_TOPLIKE_VERSION}'."
if [[ -n "$BUILD_JOBS_OVERRIDE" ]]; then
    if [[ ! "$BUILD_JOBS_OVERRIDE" =~ ^[0-9]+$ ]] || (( BUILD_JOBS_OVERRIDE < 1 )); then
        log_fatal "Invalid --jobs '${BUILD_JOBS_OVERRIDE}' (expected positive integer)."
    fi
fi

_tt_toplike_detect_pci_devices() {
    local dev vendor devid
    for dev in /sys/bus/pci/devices/*; do
        [[ -r "${dev}/vendor" ]] || continue
        vendor="$(tr '[:upper:]' '[:lower:]' < "${dev}/vendor" 2>/dev/null || true)"
        if [[ "$vendor" == "0x1e52" ]]; then
            devid="$(tr '[:upper:]' '[:lower:]' < "${dev}/device" 2>/dev/null || echo "unknown")"
            printf '%s:%s\n' "$(basename "$dev")" "$devid"
        fi
    done
}

DETECTED_TT_PCI=()
while IFS= read -r _pci_line; do
    [[ -n "$_pci_line" ]] && DETECTED_TT_PCI+=("$_pci_line")
done < <(_tt_toplike_detect_pci_devices)

TT_SEATED="false"
if (( ${#DETECTED_TT_PCI[@]} > 0 )); then
    TT_SEATED="true"
fi

if [[ "$IF_PRESENT" == "true" && "$TT_SEATED" != "true" ]]; then
    log_skip "No Tenstorrent PCIe accelerator (vendor 0x1e52) detected on PCI bus (--if-present)"
    exit 0
fi

_tt_toplike_curl() {
    local url="$1"
    shift
    if [[ "$url" == https://* ]]; then
        curl --proto '=https' --tlsv1.2 "$@" "$url"
    else
        curl "$@" "$url"
    fi
}

_TT_TMP_ARCHIVE=""
_TT_TMP_EXTRACT=""
_TT_TMP_PKG=""
_TT_BUILD_ACTIVE="false"
TT_LIB_ROOT="/var/lib/rvdk/tt-toplike-riscv64"
BUNDLE_DIR="${TT_LIB_ROOT}/bundles"
BUILD_DIR="${TT_LIB_ROOT}/build"
INSTALLED_STAMP="${TT_LIB_ROOT}/installed.env"

_rvdk_tt_toplike_cleanup() {
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        typeset -f _rvdk_cleanup_tmpfiles >/dev/null 2>&1 && _rvdk_cleanup_tmpfiles || true
    fi
    [[ -n "$_TT_TMP_ARCHIVE" ]] && rm -f "$_TT_TMP_ARCHIVE" "${_TT_TMP_ARCHIVE}.sha256" 2>/dev/null || true
    [[ -n "$_TT_TMP_EXTRACT" && -d "$_TT_TMP_EXTRACT" ]] && rm -rf "$_TT_TMP_EXTRACT" 2>/dev/null || true
    [[ -n "$_TT_TMP_PKG" && -d "$_TT_TMP_PKG" ]] && rm -rf "$_TT_TMP_PKG" 2>/dev/null || true
    if [[ "$_TT_BUILD_ACTIVE" == "true" && "$KEEP_BUILD_DIR" != "true" && -d "$BUILD_DIR" ]]; then
        rm -rf "$BUILD_DIR" 2>/dev/null || true
    fi
}
if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
    rvdk_register_cleanup _rvdk_tt_toplike_cleanup
elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
    trap '_rvdk_tt_toplike_cleanup' EXIT
    trap '_rvdk_tt_toplike_cleanup; trap - EXIT INT; kill -INT $$' INT
    trap '_rvdk_tt_toplike_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
fi

rvdk_prog_init "tt-toplike ${TT_TOPLIKE_VERSION}: detecting RISC-V silicon profile..."

# 1. Resolve Silicon Target via lib/kit.sh
UNAME_M="$(uname -m)"
case "$UNAME_M" in
    riscv64|x86_64|amd64|aarch64|arm64) ;;
    *) log_fatal "Unsupported CPU architecture for tt-toplike: ${UNAME_M}" ;;
esac

_KIT_ARGS=()
[[ -n "$CLI_SOC" ]] && _KIT_ARGS+=("--soc" "$CLI_SOC")
[[ -n "$CLI_BOARD" ]] && _KIT_ARGS+=("--board" "$CLI_BOARD")
rvdk_kit_resolve ${_KIT_ARGS[@]+"${_KIT_ARGS[@]}"}

if ! rvdk_kit_compiler_profile "${CLI_SOC:-${RVDK_SOC:-}}" "$UNAME_M"; then
    log_fatal "Unsupported CPU/SoC target for tt-toplike: '${RVDK_DT_MODEL:-unknown}' (${UNAME_M})."
fi
TARGET_SLUG="$RVDK_TARGET_SLUG"

BUNDLE_NAME="tt-toplike-${TT_TOPLIKE_VERSION}-${TARGET_SLUG}.tar.zst"
BUNDLE_URL="${TT_TOPLIKE_PREBUILT_URL:-${RVDK_RELEASE_BASE}/${BUNDLE_NAME}}"
LOCAL_BUNDLE="${BUNDLE_DIR}/${BUNDLE_NAME}"
LOCAL_BUNDLE_SHA="${LOCAL_BUNDLE}.sha256"

# Official rvdk-v2 release bundle SHA-256 registry backed by catalog/bundles.json,
# with an embedded fallback for standalone bundled execution.
_tt_toplike_pinned_bundle_sha256() {
    local target_slug="${1:-${TARGET_SLUG:-}}"
    local bundle_name="${2:-${BUNDLE_NAME:-tt-toplike-${TT_TOPLIKE_VERSION:-0.19.0}-${target_slug}.tar.zst}}"
    local catalog_ver="${TT_TOPLIKE_VERSION:-0.19.0}"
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
        mod = bundles.get("tt-toplike") or bundles.get("mods/tt-toplike")
        if isinstance(mod, dict):
            ver_map = mod.get(ver)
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
                    ((.bundles["tt-toplike"][$ver][$slug] // .bundles["mods/tt-toplike"][$ver][$slug]) // empty) as $e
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
        ultrarisc-dp1000:tt-toplike-0.19.0-ultrarisc-dp1000.tar.zst)
            printf '199d8541aeb9b40a282b9408d3ad39a951b3c99b2104d65a28296a031b981e37\n'
            ;;
        *)
            printf ''
            ;;
    esac
}

_tt_toplike_rustflags_for_target() {
    local slug="${1:-}"
    case "$slug" in
        ultrarisc-dp1000|spacemit-k1|spacemit-k3|tenstorrent-atlantis|tenstorrent-blackhole)
            printf '%s\n' "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb,+zbc,+zbs"
            ;;
        sifive-p550|starfive-jh7110)
            printf '%s\n' "-C target-cpu=generic-rv64 -C target-feature=+zba,+zbb"
            ;;
        sifive-fu740|riscv64-generic)
            printf '%s\n' "-C target-cpu=generic-rv64"
            ;;
        *)
            printf ''
            ;;
    esac
}

_tt_toplike_compute_build_jobs() {
    if [[ -n "${BUILD_JOBS_OVERRIDE:-}" ]]; then
        printf '%s\n' "$BUILD_JOBS_OVERRIDE"
        return 0
    fi
    local cpus mem_kb mem_gb max_by_ram jobs
    cpus="$(nproc 2>/dev/null || echo 2)"
    mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 4194304)"
    mem_gb=$(( mem_kb / 1048576 ))
    max_by_ram=$(( mem_gb / 2 ))
    (( max_by_ram < 1 )) && max_by_ram=1
    jobs="$cpus"
    (( jobs > max_by_ram )) && jobs="$max_by_ram"
    printf '%s\n' "$jobs"
}

_tt_toplike_locate_cargo_bin() {
    local cand
    for cand in \
        "${CARGO_HOME:-}/bin" \
        "${REAL_HOME:-}/.cargo/bin" \
        /root/.cargo/bin \
        /usr/local/cargo/bin \
        /usr/bin; do
        if [[ -n "$cand" && -x "${cand}/cargo" && -x "${cand}/rustc" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    printf ''
}

_tt_toplike_rustc_meets_min_version() {
    local rustc_bin="$1"
    local req_ver="${2:-1.93}"
    [[ -x "$rustc_bin" ]] || return 1
    local raw_ver
    raw_ver="$("$rustc_bin" --version 2>/dev/null | awk '{print $2}' || true)"
    [[ "$raw_ver" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
    local got_maj="${BASH_REMATCH[1]}" got_min="${BASH_REMATCH[2]}"
    [[ "$req_ver" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
    local req_maj="${BASH_REMATCH[1]}" req_min="${BASH_REMATCH[2]}"
    (( got_maj > req_maj || (got_maj == req_maj && got_min >= req_min) ))
}

_tt_toplike_stage_built_binary() {
    local stage_root="$1"
    local dst_bin="$2"
    local src_bin="${stage_root}/usr/bin/tt-toplike"
    if [[ -L "$stage_root" || ! -d "$stage_root" || -L "${stage_root}/usr" || ! -d "${stage_root}/usr" || -L "${stage_root}/usr/bin" || ! -d "${stage_root}/usr/bin" ]]; then
        log_fatal "Refusing symlinked or invalid tt-toplike staging directory: ${stage_root}"
    fi
    if [[ ! -f "$src_bin" || -L "$src_bin" ]]; then
        log_fatal "Refusing symlink or non-regular tt-toplike binary at ${src_bin}"
    fi
    install -d -m 0755 -o root -g root "$(dirname "$dst_bin")"
    install -m 0755 -o root -g root "$src_bin" "$dst_bin"
}

# 2. Check Idempotent Convergence State
rvdk_prog 12 "tt-toplike ${TT_TOPLIKE_VERSION}: checking installed binary state..."

INSTALLED_VER=""
if [[ -x /usr/bin/tt-toplike ]]; then
    INSTALLED_VER="$(/usr/bin/tt-toplike --version 2>/dev/null | awk '{print $NF}' | sed 's/^v//' || true)"
fi

STAMP_VERSION=""
STAMP_TARGET=""
if [[ -r "$INSTALLED_STAMP" ]]; then
    TT_TOPLIKE_STAMP_VERSION=""
    TT_TOPLIKE_STAMP_TARGET=""
    rvdk_kv_load "$INSTALLED_STAMP" TT_TOPLIKE_STAMP_VERSION TT_TOPLIKE_STAMP_TARGET || true
    STAMP_VERSION="${TT_TOPLIKE_STAMP_VERSION:-}"
    STAMP_TARGET="${TT_TOPLIKE_STAMP_TARGET:-}"
fi

NEED_INSTALL="true"
if [[ "$FORCE_BUILD" == "false" ]] \
    && [[ "$INSTALLED_VER" == "$TT_TOPLIKE_VERSION" ]] \
    && [[ "$STAMP_VERSION" == "$TT_TOPLIKE_VERSION" ]] \
    && [[ "$STAMP_TARGET" == "$TARGET_SLUG" ]]; then
    NEED_INSTALL="false"
fi

ARTIFACTS_CHANGED="false"
if [[ "$NEED_INSTALL" == "false" ]]; then
    if [[ -d /usr/bin && -x /usr/bin/tt-toplike ]] \
        && [[ "$(readlink -f /usr/bin/tt-toplike-tui 2>/dev/null || true)" != "$(readlink -f /usr/bin/tt-toplike 2>/dev/null || true)" ]]; then
        ln -sf /usr/bin/tt-toplike /usr/bin/tt-toplike-tui 2>/dev/null || true
    fi
    log_skip "tt-toplike ${TT_TOPLIKE_VERSION} (${TARGET_SLUG}) is already installed (pass --force-build to recompile)"
else
    mkdir -p /var/lib/rvdk "$TT_LIB_ROOT" "$BUNDLE_DIR"
    chmod 0755 /var/lib/rvdk "$TT_LIB_ROOT" 2>/dev/null || true
    rvdk_prog 18 "tt-toplike ${TT_TOPLIKE_VERSION}: verifying archive & download prerequisites..."
    rvdk_apt_ensure curl ca-certificates zstd

    if [[ "$FORCE_BUILD" == "false" ]]; then
        HAVE_VERIFIED_LOCAL="false"
        if [[ -f "$LOCAL_BUNDLE" ]]; then
            EXPECTED_LOCAL_SHA="$(printf '%s' "$BUNDLE_SHA256" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            if [[ -z "$EXPECTED_LOCAL_SHA" && -f "$LOCAL_BUNDLE_SHA" ]]; then
                EXPECTED_LOCAL_SHA="$(awk '{print tolower($1); exit}' "$LOCAL_BUNDLE_SHA")"
            fi
            if [[ -z "$EXPECTED_LOCAL_SHA" && -z "${TT_TOPLIKE_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_LOCAL_SHA="$(_tt_toplike_pinned_bundle_sha256 "$TARGET_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            fi
            if [[ "$EXPECTED_LOCAL_SHA" =~ ^[0-9a-f]{64}$ ]]; then
                if [[ "$(rvdk_sha256_file "$LOCAL_BUNDLE")" == "$EXPECTED_LOCAL_SHA" ]]; then
                    HAVE_VERIFIED_LOCAL="true"
                    log_skip "Using verified local RVDK bundle: ${LOCAL_BUNDLE}"
                fi
            fi
        fi

        if [[ "$HAVE_VERIFIED_LOCAL" == "false" ]]; then
            EXPECTED_BUNDLE_SHA="$(printf '%s' "$BUNDLE_SHA256" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            if [[ -z "$EXPECTED_BUNDLE_SHA" && -z "${TT_TOPLIKE_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_BUNDLE_SHA="$(_tt_toplike_pinned_bundle_sha256 "$TARGET_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            fi
            if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" != "true" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                if [[ -n "${TT_TOPLIKE_PREBUILT_URL:-}" ]]; then
                    log_fatal "Refusing to trust unpinned TT_TOPLIKE_PREBUILT_URL (${BUNDLE_URL}) without --bundle-sha256 <hex64>, --allow-remote-sha256, or --force-build."
                fi
                if [[ "${PREBUILT_ONLY:-false}" == "true" ]]; then
                    log_fatal "No pinned SHA-256 digest is recorded for ${BUNDLE_NAME} (${TARGET_SLUG}) and --prebuilt-only was requested. Pass --bundle-sha256 <hex64> or --allow-remote-sha256."
                fi
                log_warn "No pinned SHA-256 digest is recorded in catalog/bundles.json for ${BUNDLE_NAME} (${TARGET_SLUG}); falling back to native source compilation (--force-build)..."
                FORCE_BUILD="true"
            else
                if [[ -n "$EXPECTED_BUNDLE_SHA" ]] && [[ ! "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
                    log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                fi
                if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" && "$BUNDLE_URL" != https://* ]]; then
                    log_fatal "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL (${BUNDLE_URL}); use https:// or pass an explicit --bundle-sha256 <hex64> pin."
                fi
                rvdk_prog 30 "tt-toplike ${TT_TOPLIKE_VERSION}: pulling ${TARGET_SLUG} binary bundle..."
                log_info "Pulling precompiled ${TARGET_SLUG} bundle from ${BUNDLE_URL}..."
                _TT_TMP_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/rvdk-tt-toplike-bundle.XXXXXX")"
                if _tt_toplike_curl "$BUNDLE_URL" -fL --retry 3 -o "$_TT_TMP_ARCHIVE" 2>/dev/null; then
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" ]]; then
                        if _tt_toplike_curl "${BUNDLE_URL}.sha256" -fsSL --retry 3 -o "${_TT_TMP_ARCHIVE}.sha256" 2>/dev/null; then
                            EXPECTED_BUNDLE_SHA="$(awk '{print tolower($1); exit}' "${_TT_TMP_ARCHIVE}.sha256")"
                        elif [[ "$SKIP_BUNDLE_SHA" != "true" ]]; then
                            rm -f "$_TT_TMP_ARCHIVE" "${_TT_TMP_ARCHIVE}.sha256"
                            _TT_TMP_ARCHIVE=""
                            log_fatal "Fail-closed security check: missing SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                        fi
                    fi
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                        rm -f "$_TT_TMP_ARCHIVE" "${_TT_TMP_ARCHIVE}.sha256"
                        _TT_TMP_ARCHIVE=""
                        log_fatal "Fail-closed security check: empty SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                    fi
                    if [[ -n "$EXPECTED_BUNDLE_SHA" ]]; then
                        [[ "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]] || log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                        ACTUAL_BUNDLE_SHA="$(rvdk_sha256_file "$_TT_TMP_ARCHIVE")"
                        if [[ "$ACTUAL_BUNDLE_SHA" != "$EXPECTED_BUNDLE_SHA" ]]; then
                            rm -f "$_TT_TMP_ARCHIVE" "${_TT_TMP_ARCHIVE}.sha256"
                            _TT_TMP_ARCHIVE=""
                            log_fatal "SHA-256 MISMATCH on ${BUNDLE_URL}! Expected ${EXPECTED_BUNDLE_SHA}, got ${ACTUAL_BUNDLE_SHA}."
                        fi
                        printf '%s  %s\n' "$ACTUAL_BUNDLE_SHA" "$BUNDLE_NAME" | rvdk_atomic_write "$LOCAL_BUNDLE_SHA" 0644
                        log_ok "Verified bundle SHA-256: ${ACTUAL_BUNDLE_SHA:0:16}..."
                    fi
                    mv -f "$_TT_TMP_ARCHIVE" "$LOCAL_BUNDLE"
                    rm -f "${_TT_TMP_ARCHIVE}.sha256" 2>/dev/null || true
                    _TT_TMP_ARCHIVE=""
                    chmod 0644 "$LOCAL_BUNDLE"
                else
                    rm -f "$_TT_TMP_ARCHIVE" "${_TT_TMP_ARCHIVE}.sha256"
                    _TT_TMP_ARCHIVE=""
                    if [[ -n "$EXPECTED_BUNDLE_SHA" || -n "${TT_TOPLIKE_PREBUILT_URL:-}" || "${PREBUILT_ONLY:-false}" == "true" ]]; then
                        log_fatal "Failed to download prebuilt bundle from ${BUNDLE_URL} (pass --force-build to compile from source)."
                    fi
                    log_warn "No prebuilt bundle published at ${BUNDLE_URL}; falling back to native source compile (--force-build)..."
                    FORCE_BUILD="true"
                fi
            fi
        fi
    fi

    if [[ "$FORCE_BUILD" == "true" ]]; then
        _TT_BUILD_ACTIVE="true"
        rvdk_prog 34 "tt-toplike ${TT_TOPLIKE_VERSION}: installing Rust build prerequisites (${TARGET_SLUG})..."
        log_info "Executing native source build (--force-build) for tt-toplike ${TT_TOPLIKE_VERSION} (${TARGET_SLUG})..."

        rvdk_apt_ensure git build-essential pkg-config binutils

        BUILD_JOBS="$(_tt_toplike_compute_build_jobs)"
        rm -rf "$BUILD_DIR"
        mkdir -p "${BUILD_DIR}/src"
        chmod 0755 /var/lib/rvdk "$TT_LIB_ROOT" "$BUILD_DIR" 2>/dev/null || true

        CARGO_BIN_DIR="$(_tt_toplike_locate_cargo_bin)"
        if [[ -z "$CARGO_BIN_DIR" ]] || ! _tt_toplike_rustc_meets_min_version "${CARGO_BIN_DIR}/rustc" "1.93"; then
            log_info "Provisioning Rust 1.93.0 toolchain via rustup for native ${TARGET_SLUG} build..."
            export RUSTUP_HOME="${BUILD_DIR}/rustup"
            export CARGO_HOME="${BUILD_DIR}/cargo"
            mkdir -p "$RUSTUP_HOME" "$CARGO_HOME"
            _tt_toplike_curl "https://sh.rustup.rs" -4 -fsSL | env RUSTUP_HOME="$RUSTUP_HOME" CARGO_HOME="$CARGO_HOME" sh -s -- -y --default-toolchain 1.93.0 --profile minimal --no-modify-path
            CARGO_BIN_DIR="${CARGO_HOME}/bin"
        elif [[ "$CARGO_BIN_DIR" == "${REAL_HOME:-}/.cargo/bin" ]]; then
            export CARGO_HOME="${REAL_HOME}/.cargo"
            [[ -d "${REAL_HOME}/.rustup" ]] && export RUSTUP_HOME="${REAL_HOME}/.rustup"
        fi
        export PATH="${CARGO_BIN_DIR}:${PATH}"
        command -v cargo >/dev/null 2>&1 || log_fatal "Rust cargo binary unavailable for tt-toplike native build."

        rvdk_prog 44 "tt-toplike ${TT_TOPLIKE_VERSION}: cloning tenstorrent/tt-toplike tag v${TT_TOPLIKE_VERSION}..."
        git clone --depth 1 --branch "v${TT_TOPLIKE_VERSION}" https://github.com/tenstorrent/tt-toplike.git "${BUILD_DIR}/src" -q

        TT_RUSTFLAGS="$(_tt_toplike_rustflags_for_target "$TARGET_SLUG")"
        log_info "Building tt-toplike-tui (${TARGET_SLUG}, jobs=${BUILD_JOBS}${TT_RUSTFLAGS:+, RUSTFLAGS='${TT_RUSTFLAGS}'})..."
        rvdk_prog 56 "tt-toplike ${TT_TOPLIKE_VERSION}: compiling release binary (${BUILD_JOBS} jobs)..."
        (
            cd "${BUILD_DIR}/src"
            env \
                CARGO_HTTP_MULTIPLEXING=false \
                CARGO_BUILD_JOBS="${BUILD_JOBS}" \
                ${TT_RUSTFLAGS:+RUSTFLAGS="$TT_RUSTFLAGS"} \
                cargo build --release --locked -j "${BUILD_JOBS}" --bin tt-toplike-tui
        )

        BUILT_BIN="${BUILD_DIR}/src/target/release/tt-toplike-tui"
        [[ -f "$BUILT_BIN" && ! -L "$BUILT_BIN" ]] || log_fatal "Cargo build finished without producing ${BUILT_BIN}"

        _TT_TMP_PKG="$(mktemp -d)"
        chmod 0755 "$_TT_TMP_PKG"
        install -d -m 0755 -o root -g root \
            "${_TT_TMP_PKG}/usr/bin" \
            "${_TT_TMP_PKG}/usr/share/doc/tt-toplike" \
            "${_TT_TMP_PKG}/usr/share/tt-toplike/viz/examples" \
            "${_TT_TMP_PKG}/usr/share/tt-toplike/viz/schema"

        install -m 0755 -o root -g root "$BUILT_BIN" "${_TT_TMP_PKG}/usr/bin/tt-toplike"
        if command -v strip >/dev/null 2>&1; then
            strip --strip-unneeded "${_TT_TMP_PKG}/usr/bin/tt-toplike" || true
        fi
        "${_TT_TMP_PKG}/usr/bin/tt-toplike" --version >/dev/null

        for _doc_f in README.md QUICK_START.md LICENSE NOTICE; do
            if [[ -f "${BUILD_DIR}/src/${_doc_f}" && ! -L "${BUILD_DIR}/src/${_doc_f}" ]]; then
                install -m 0644 -o root -g root "${BUILD_DIR}/src/${_doc_f}" "${_TT_TMP_PKG}/usr/share/doc/tt-toplike/${_doc_f}"
            fi
        done
        if [[ -f "${BUILD_DIR}/src/viz/examples/thermal-board.yaml" && ! -L "${BUILD_DIR}/src/viz/examples/thermal-board.yaml" ]]; then
            install -m 0644 -o root -g root "${BUILD_DIR}/src/viz/examples/thermal-board.yaml" "${_TT_TMP_PKG}/usr/share/tt-toplike/viz/examples/thermal-board.yaml"
        fi
        if [[ -f "${BUILD_DIR}/src/viz/schema/viz-v1.schema.json" && ! -L "${BUILD_DIR}/src/viz/schema/viz-v1.schema.json" ]]; then
            install -m 0644 -o root -g root "${BUILD_DIR}/src/viz/schema/viz-v1.schema.json" "${_TT_TMP_PKG}/usr/share/tt-toplike/viz/schema/viz-v1.schema.json"
        fi

        TT_COMMIT="$(git -C "${BUILD_DIR}/src" rev-parse --short=7 HEAD)"
        RUSTC_VER="$(cd "${BUILD_DIR}/src" && rustc --version | awk '{print $2}')"
        GLIBC_VER="$(ldd --version 2>/dev/null | awk 'NR==1 {print $NF}' || echo "unknown")"
        RISCV_ATTR=""
        if command -v readelf >/dev/null 2>&1; then
            RISCV_ATTR="$(readelf -A "${_TT_TMP_PKG}/usr/bin/tt-toplike" 2>/dev/null | awk -F'"' '/Tag_RISCV_arch:/ {print $2; exit}' || true)"
        fi
        BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        rvdk_kv_write "${_TT_TMP_PKG}/BUILD_INFO.env" 0644 "Managed by RVDK (mods/tt-toplike/forge.sh)" \
            "TT_TOPLIKE_VERSION=${TT_TOPLIKE_VERSION}" \
            "TT_TOPLIKE_TAG=v${TT_TOPLIKE_VERSION}" \
            "TT_TOPLIKE_COMMIT=${TT_COMMIT}" \
            "TT_TOPLIKE_FEATURES=tui,json-backend,linux-procfs,remote" \
            "TARGET_SLUG=${TARGET_SLUG}" \
            "TARGET_ARCH=${UNAME_M}" \
            "RUSTC_VERSION=${RUSTC_VER}" \
            "RUSTFLAGS=${TT_RUSTFLAGS}" \
            "RISCV_ARCH_ATTR=${RISCV_ATTR}" \
            "GLIBC_VERSION=${GLIBC_VER}" \
            "BUILT_AT=${BUILD_DATE}"

        rvdk_prog 82 "tt-toplike ${TT_TOPLIKE_VERSION}: packaging RVDK catalog bundle (${BUNDLE_NAME})..."
        tar --owner=0 --group=0 --numeric-owner -I "zstd -9 -T${BUILD_JOBS}" -cf "$LOCAL_BUNDLE" -C "$_TT_TMP_PKG" .
        rm -rf "$_TT_TMP_PKG"
        _TT_TMP_PKG=""
        BUILT_SHA="$(rvdk_sha256_file "$LOCAL_BUNDLE")"
        printf '%s  %s\n' "$BUILT_SHA" "$BUNDLE_NAME" | rvdk_atomic_write "$LOCAL_BUNDLE_SHA" 0644
        chmod 0644 "$LOCAL_BUNDLE"
        log_ok "Packaged RVDK catalog bundle: ${LOCAL_BUNDLE} (SHA-256: ${BUILT_SHA:0:16}...)"

        if [[ -n "$BUNDLE_OUT_DIR" ]]; then
            mkdir -p "$BUNDLE_OUT_DIR"
            cp -f "$LOCAL_BUNDLE" "${BUNDLE_OUT_DIR}/${BUNDLE_NAME}"
            cp -f "$LOCAL_BUNDLE_SHA" "${BUNDLE_OUT_DIR}/${BUNDLE_NAME}.sha256"
            log_ok "Copied bundle + SHA-256 sidecar to ${BUNDLE_OUT_DIR}/"
        fi

        [[ "$KEEP_BUILD_DIR" != "true" ]] && rm -rf "$BUILD_DIR"
        _TT_BUILD_ACTIVE="false"
    fi

    rvdk_prog 88 "tt-toplike ${TT_TOPLIKE_VERSION}: installing binary & docs from verified bundle..."
    _TT_TMP_EXTRACT="$(mktemp -d)"
    tar --no-same-owner --no-same-permissions -I zstd -xf "$LOCAL_BUNDLE" -C "$_TT_TMP_EXTRACT"
    if [[ -n "$(find "$_TT_TMP_EXTRACT" -type l -print -quit)" ]]; then
        log_fatal "Refusing tt-toplike bundle containing symbolic links inside ${LOCAL_BUNDLE}."
    fi

    _tt_toplike_stage_built_binary "$_TT_TMP_EXTRACT" /usr/bin/tt-toplike
    ln -sf /usr/bin/tt-toplike /usr/bin/tt-toplike-tui

    if [[ -d "${_TT_TMP_EXTRACT}/usr/share/doc/tt-toplike" && ! -L "${_TT_TMP_EXTRACT}/usr/share/doc/tt-toplike" ]]; then
        install -d -m 0755 -o root -g root /usr/share/doc/tt-toplike
        for _doc_src in "${_TT_TMP_EXTRACT}/usr/share/doc/tt-toplike/"*; do
            [[ -f "$_doc_src" && ! -L "$_doc_src" ]] || continue
            install -m 0644 -o root -g root "$_doc_src" "/usr/share/doc/tt-toplike/$(basename "$_doc_src")"
        done
    fi

    if [[ -d "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz" && ! -L "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz" ]]; then
        if [[ -d "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz/examples" ]]; then
            install -d -m 0755 -o root -g root /usr/share/tt-toplike/viz/examples
            for _ex_src in "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz/examples/"*; do
                [[ -f "$_ex_src" && ! -L "$_ex_src" ]] || continue
                install -m 0644 -o root -g root "$_ex_src" "/usr/share/tt-toplike/viz/examples/$(basename "$_ex_src")"
            done
        fi
        if [[ -d "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz/schema" ]]; then
            install -d -m 0755 -o root -g root /usr/share/tt-toplike/viz/schema
            for _sc_src in "${_TT_TMP_EXTRACT}/usr/share/tt-toplike/viz/schema/"*; do
                [[ -f "$_sc_src" && ! -L "$_sc_src" ]] || continue
                install -m 0644 -o root -g root "$_sc_src" "/usr/share/tt-toplike/viz/schema/$(basename "$_sc_src")"
            done
        fi
    fi

    rvdk_kv_write "$INSTALLED_STAMP" 0644 "Managed by RVDK (mods/tt-toplike/forge.sh)" \
        "TT_TOPLIKE_STAMP_VERSION=${TT_TOPLIKE_VERSION}" \
        "TT_TOPLIKE_STAMP_TARGET=${TARGET_SLUG}" \
        "TT_TOPLIKE_STAMP_FEATURES=tui,json-backend,linux-procfs,remote"

    rm -rf "$_TT_TMP_EXTRACT"
    _TT_TMP_EXTRACT=""
    ARTIFACTS_CHANGED="true"
    log_ok "Installed tt-toplike ${TT_TOPLIKE_VERSION} (${TARGET_SLUG}) -> /usr/bin/tt-toplike"
fi

# 3. Runtime Operational Verification
rvdk_prog 94 "tt-toplike ${TT_TOPLIKE_VERSION}: verifying CLI readiness..."
VER_OUT="$(/usr/bin/tt-toplike --version 2>&1)" || log_fatal "tt-toplike --version failed: ${VER_OUT}"

if [[ "$TT_SEATED" == "true" ]]; then
    if /usr/bin/tt-toplike --print --backend sysfs >/dev/null 2>&1; then
        if [[ "$ARTIFACTS_CHANGED" == "false" ]]; then
            log_skip "tt-toplike operational (${VER_OUT}, passive sysfs telemetry OK)"
        else
            log_ok "tt-toplike operational (${VER_OUT}, passive sysfs telemetry OK)"
        fi
    else
        log_warn "Tenstorrent PCIe device seated (${DETECTED_TT_PCI[*]}), but passive sysfs hwmon read did not return sensors (ensure mods/blackhole driver is loaded)."
    fi
else
    if [[ "$ARTIFACTS_CHANGED" == "false" ]]; then
        log_skip "tt-toplike operational (${VER_OUT}; run with --host, --mock, or --remote <host:port>)"
    else
        log_ok "tt-toplike operational (${VER_OUT}; run with --host, --mock, or --remote <host:port>)"
    fi
fi

rvdk_prog 100 "tt-toplike ${TT_TOPLIKE_VERSION} (${TARGET_SLUG}) converged"
