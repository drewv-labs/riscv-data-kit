#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Module: Tenstorrent Blackhole KMD & Native tt-smi (riscv64)
# Path: riscv-data-kit/src/mods/blackhole/forge.sh
#
# Architecture & Supply-Chain Hardening:
#   • SHA-256 verifies precompiled RVDK catalog binary bundles (.tar.zst) keyed
#     by `<target_slug>-<kernel_release>` (matching `uname -r` vermagic) from
#     `catalog/bundles.json`, falling back cleanly to verified source compilation
#     unless `--prebuilt-only` or a custom unpinned URL is supplied.
#   • Bundles precompiled `tenstorrent.ko`, official `50-tenstorrent.rules` udev
#     rules, and a 100% offline native `riscv64` wheelhouse (`pyluwen`, `tt-umd`,
#     `tt-smi` + dependencies) installed into `/opt/rvdk/blackhole-venv` and
#     exposed at `/usr/local/bin/tt-smi` — zero Rust/CMake/headers needed at
#     install time.
#   • Supports `--force-build` native source compilation of `tenstorrent/tt-kmd`,
#     `tenstorrent/luwen` (`pyluwen` with system `protoc`), `tenstorrent/tt-umd`,
#     and offline `tt-smi` wheel collection, emitting a reusable `.tar.zst` +
#     `.sha256` RVDK catalog bundle.
#   • Enforces strict idempotency (`[SKIP]` on converged re-runs) and optional
#     `--if-present` gating when no `1e52:*` PCIe accelerator is seated.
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
        log_info()  { printf "\033[1;36m[RVDK:BLACKHOLE]\033[0m %s\n" "$1"; }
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

rvdk_log_init "RVDK:BLACKHOLE"

usage() {
    cat <<'EOF'
Usage: sudo rvdk mods/blackhole [options]

Options:
  --version <X.Y.Z>           Tenstorrent tt-kmd release version (default: 2.13.0)
  --tt-smi-version <X.Y.Z>    tt-smi userspace CLI release version (default: 6.8.2)
  --tt-umd-version <X.Y.Z>    tt-umd library release tag to compile (default: 0.9.17)
  --if-present                Exit 0 with [SKIP] if no Tenstorrent PCIe device (vendor 0x1e52) is seated
  --force-build               Cold-compile tenstorrent.ko + native riscv64 pyluwen/tt-umd/tt-smi wheels & emit RVDK catalog .tar.zst bundle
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
    BLACKHOLE_VERSION TT_SMI_VERSION TT_UMD_VERSION BLACKHOLE_PREBUILT_URL BLACKHOLE_PREBUILT_SHA256 RVDK_RELEASE_BASE

BLACKHOLE_VERSION="${BLACKHOLE_VERSION:-2.13.0}"
TT_SMI_VERSION="${TT_SMI_VERSION:-6.8.2}"
TT_UMD_VERSION="${TT_UMD_VERSION:-0.9.17}"
IF_PRESENT="false"
FORCE_BUILD="false"
PREBUILT_ONLY="false"
KEEP_BUILD_DIR="false"
ALLOW_REMOTE_SHA="false"
SKIP_BUNDLE_SHA="false"
BUNDLE_SHA256="${BLACKHOLE_PREBUILT_SHA256:-}"
BUNDLE_OUT_DIR=""
RVDK_RELEASE_BASE="${RVDK_RELEASE_BASE:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
RISE_WHEEL_INDEX="${RVDK_RISE_WHEEL_INDEX:-https://pypi.riseproject.dev/simple/}"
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
            BLACKHOLE_VERSION="${2#v}"
            BLACKHOLE_VERSION="${BLACKHOLE_VERSION#ttkmd-}"
            shift 2 ;;
        --version=*)
            _vval="${1#*=}"
            _require_arg "--version" "$_vval"
            BLACKHOLE_VERSION="${_vval#v}"
            BLACKHOLE_VERSION="${BLACKHOLE_VERSION#ttkmd-}"
            shift ;;
        --tt-smi-version)
            _require_arg "$1" "${2:-}"
            TT_SMI_VERSION="${2#v}"
            shift 2 ;;
        --tt-smi-version=*)
            _sval="${1#*=}"
            _require_arg "--tt-smi-version" "$_sval"
            TT_SMI_VERSION="${_sval#v}"
            shift ;;
        --tt-umd-version)
            _require_arg "$1" "${2:-}"
            TT_UMD_VERSION="${2#v}"
            shift 2 ;;
        --tt-umd-version=*)
            _uval="${1#*=}"
            _require_arg "--tt-umd-version" "$_uval"
            TT_UMD_VERSION="${_uval#v}"
            shift ;;
        --if-present)
            IF_PRESENT="true"; shift ;;
        --force-build|--force-rebuild-blackhole|--compile)
            FORCE_BUILD="true"; shift ;;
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

[[ "$BLACKHOLE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] || log_fatal "Invalid --version '${BLACKHOLE_VERSION}'."
[[ "$TT_SMI_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] || log_fatal "Invalid --tt-smi-version '${TT_SMI_VERSION}'."
[[ "$TT_UMD_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] || log_fatal "Invalid --tt-umd-version '${TT_UMD_VERSION}'."

_blackhole_detect_pci_devices() {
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
done < <(_blackhole_detect_pci_devices)

TT_SEATED="false"
if (( ${#DETECTED_TT_PCI[@]} > 0 )); then
    TT_SEATED="true"
fi

if [[ "$IF_PRESENT" == "true" && "$TT_SEATED" != "true" ]]; then
    log_skip "No Tenstorrent PCIe accelerator (vendor 0x1e52) detected on PCI bus (--if-present)"
    exit 0
fi

KMOD_NAME="tenstorrent"
UDEV_RULE_NAME="50-tenstorrent.rules"
TT_VENV_DIR="/opt/rvdk/blackhole-venv"

_blackhole_curl() {
    local url="$1"
    shift
    if [[ "$url" == https://* ]]; then
        curl --proto '=https' --tlsv1.2 "$@" "$url"
    else
        curl "$@" "$url"
    fi
}

_BH_TMP_ARCHIVE=""
_BH_TMP_EXTRACT=""
_BH_TMP_PKG=""
_BH_BUILD_ACTIVE="false"
BH_LIB_ROOT="/var/lib/rvdk/blackhole-riscv64"
BUNDLE_DIR="${BH_LIB_ROOT}/bundles"
BUILD_DIR="${BH_LIB_ROOT}/build"
INSTALLED_STAMP="${BH_LIB_ROOT}/installed.env"

_rvdk_blackhole_cleanup() {
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        declare -F _rvdk_cleanup_tmpfiles >/dev/null 2>&1 && _rvdk_cleanup_tmpfiles || true
    fi
    [[ -n "$_BH_TMP_ARCHIVE" ]] && rm -f "$_BH_TMP_ARCHIVE" "${_BH_TMP_ARCHIVE}.sha256" 2>/dev/null || true
    [[ -n "$_BH_TMP_EXTRACT" && -d "$_BH_TMP_EXTRACT" ]] && rm -rf "$_BH_TMP_EXTRACT" 2>/dev/null || true
    [[ -n "$_BH_TMP_PKG" && -d "$_BH_TMP_PKG" ]] && rm -rf "$_BH_TMP_PKG" 2>/dev/null || true
    if [[ "$_BH_BUILD_ACTIVE" == "true" && "$KEEP_BUILD_DIR" != "true" && -d "$BUILD_DIR" ]]; then
        rm -rf "$BUILD_DIR" 2>/dev/null || true
    fi
}
if declare -F rvdk_register_cleanup >/dev/null 2>&1; then
    rvdk_register_cleanup _rvdk_blackhole_cleanup
elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
    trap '_rvdk_blackhole_cleanup' EXIT
    trap '_rvdk_blackhole_cleanup; trap - EXIT INT; kill -INT $$' INT
    trap '_rvdk_blackhole_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
fi

rvdk_prog_init "Tenstorrent Blackhole tt-kmd ${BLACKHOLE_VERSION} + tt-smi ${TT_SMI_VERSION}: detecting RISC-V silicon & kernel..."

# 1. Resolve Silicon Target, Kernel Release & Compiler Profile via lib/kit.sh
UNAME_M="$(uname -m)"
KERNEL_RELEASE="$(uname -r)"
case "$UNAME_M" in
    riscv64|x86_64|amd64|aarch64|arm64) ;;
    *) log_fatal "Unsupported CPU architecture for Tenstorrent Blackhole runtime: ${UNAME_M}" ;;
esac

_KIT_ARGS=()
[[ -n "$CLI_SOC" ]] && _KIT_ARGS+=("--soc" "$CLI_SOC")
[[ -n "$CLI_BOARD" ]] && _KIT_ARGS+=("--board" "$CLI_BOARD")
rvdk_kit_resolve ${_KIT_ARGS[@]+"${_KIT_ARGS[@]}"}

if ! rvdk_kit_compiler_profile "${CLI_SOC:-${RVDK_SOC:-}}" "$UNAME_M"; then
    log_fatal "Unsupported CPU/SoC target for Tenstorrent Blackhole runtime: '${RVDK_DT_MODEL:-unknown}' (${UNAME_M})."
fi
TARGET_SLUG="$RVDK_TARGET_SLUG"
CATALOG_SLUG="${TARGET_SLUG}-${KERNEL_RELEASE}"

BUNDLE_NAME="blackhole-${BLACKHOLE_VERSION}-${CATALOG_SLUG}.tar.zst"
BUNDLE_URL="${BLACKHOLE_PREBUILT_URL:-${RVDK_RELEASE_BASE}/${BUNDLE_NAME}}"
LOCAL_BUNDLE="${BUNDLE_DIR}/${BUNDLE_NAME}"
LOCAL_BUNDLE_SHA="${LOCAL_BUNDLE}.sha256"

# Official rvdk-v2 release bundle SHA-256 registry backed by catalog/bundles.json,
# with an embedded fallback for standalone bundled execution.
_blackhole_pinned_bundle_sha256() {
    local catalog_slug="${1:-${CATALOG_SLUG:-}}"
    local bundle_name="${2:-${BUNDLE_NAME:-blackhole-${BLACKHOLE_VERSION:-2.13.0}-${catalog_slug}.tar.zst}}"
    local catalog_ver="${BLACKHOLE_VERSION:-2.13.0}"
    local catalog_file="${3:-${RVDK_BUNDLE_CATALOG:-}}"
    if [[ -z "$catalog_file" && -n "${_REPO_ROOT:-}" ]]; then
        catalog_file="${_REPO_ROOT}/catalog/bundles.json"
    fi

    if [[ -n "$catalog_file" && -f "$catalog_file" && ! -L "$catalog_file" && -r "$catalog_file" ]]; then
        local cat_sha=""
        if command -v python3 >/dev/null 2>&1; then
            cat_sha="$(python3 - "$catalog_file" "$catalog_ver" "$catalog_slug" "$bundle_name" 2>/dev/null <<'PY' || true
import json
import sys

cat_path, ver, slug, want_bundle = sys.argv[1:5]
with open(cat_path, encoding="utf-8") as fh:
    data = json.load(fh)
if isinstance(data, dict) and data.get("schema_version") == 1:
    bundles = data.get("bundles")
    if isinstance(bundles, dict):
        mod = bundles.get("blackhole") or bundles.get("mods/blackhole")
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
                --arg slug "$catalog_slug" \
                --arg bname "$bundle_name" \
                'if .schema_version == 1 then
                    ((.bundles.blackhole[$ver][$slug] // .bundles["mods/blackhole"][$ver][$slug]) // empty) as $e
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

    case "${catalog_slug}:${bundle_name}" in
        # Standalone embedded fallback for verified rvdk-v2 release digests:
        ultrarisc-dp1000-6.6.141-ur-dp1000-rvck:blackhole-2.13.0-ultrarisc-dp1000-6.6.141-ur-dp1000-rvck.tar.zst)
            printf '870f39b52fb9f6726106e107fbd49c50f815cd0902a5bba0dd1dfd09f53798f8\n'
            ;;
        *)
            printf ''
            ;;
    esac
}

_blackhole_kmod_installed() {
    local krel="$1"
    local mod="$2"
    if [[ -f "/lib/modules/${krel}/kernel/drivers/misc/${mod}.ko" ]] \
        || [[ -f "/lib/modules/${krel}/kernel/drivers/misc/${mod}.ko.zst" ]] \
        || [[ -f "/lib/modules/${krel}/updates/dkms/${mod}.ko" ]] \
        || [[ -f "/lib/modules/${krel}/updates/dkms/${mod}.ko.zst" ]]; then
        return 0
    fi
    modinfo -k "$krel" "$mod" >/dev/null 2>&1
}

_blackhole_kmod_loaded() {
    local mod="$1"
    [[ -r /proc/modules ]] && awk -v m="$mod" '$1 == m { found=1; exit } END { exit !found }' /proc/modules
}

_blackhole_kmod_blacklisted() {
    local mod="$1"
    local f
    for f in /etc/modprobe.d/*.conf; do
        [[ -r "$f" ]] || continue
        if grep -Eq "^[[:space:]]*blacklist[[:space:]]+${mod}([[:space:]]|$)" "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

_blackhole_ensure_kernel_headers() {
    local krel="$1"
    local kbuild="/lib/modules/${krel}/build"
    if [[ -f "${kbuild}/Makefile" ]]; then
        log_skip "Kernel build headers present at ${kbuild}"
        return 0
    fi
    log_info "Kernel headers missing at ${kbuild}; attempting to provision linux-headers-${krel}..."
    rvdk_apt_ensure "linux-headers-${krel}" || true
    if [[ ! -f "${kbuild}/Makefile" ]]; then
        log_fatal "Kernel headers for '${krel}' are missing at ${kbuild}/Makefile. Install matching linux-headers before building ${KMOD_NAME}."
    fi
    log_ok "Kernel headers ready at ${kbuild}"
}

_blackhole_validate_extracted_symlinks() {
    local root_dir="$1"
    local root_real link target resolved
    root_real="$(readlink -f "$root_dir")"
    while IFS= read -r -d '' link; do
        target="$(readlink "$link")"
        if [[ "$target" == /* ]]; then
            log_fatal "Refusing Blackhole bundle containing absolute symlink: ${link} -> ${target}"
        fi
        resolved="$(readlink -f "$link" 2>/dev/null || true)"
        if [[ -z "$resolved" || "$resolved" != "${root_real}/"* ]]; then
            log_fatal "Refusing Blackhole bundle symlink escaping staging root: ${link} -> ${target}"
        fi
    done < <(find "$root_dir" -type l -print0)
}

_blackhole_compute_build_jobs() {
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

_blackhole_locate_cargo_bin() {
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

# 2. Check Idempotent Convergence State
rvdk_prog 12 "Blackhole ${BLACKHOLE_VERSION}: checking driver, udev & tt-smi state..."

STAMP_VERSION=""
STAMP_TT_SMI=""
STAMP_TARGET=""
STAMP_KERNEL=""
if [[ -r "$INSTALLED_STAMP" ]]; then
    BH_STAMP_VERSION=""
    BH_STAMP_TT_SMI=""
    BH_STAMP_TARGET=""
    BH_STAMP_KERNEL=""
    rvdk_kv_load "$INSTALLED_STAMP" BH_STAMP_VERSION BH_STAMP_TT_SMI BH_STAMP_TARGET BH_STAMP_KERNEL || true
    STAMP_VERSION="${BH_STAMP_VERSION:-}"
    STAMP_TT_SMI="${BH_STAMP_TT_SMI:-}"
    STAMP_TARGET="${BH_STAMP_TARGET:-}"
    STAMP_KERNEL="${BH_STAMP_KERNEL:-}"
fi

NEED_INSTALL="true"
if [[ "$FORCE_BUILD" == "false" ]] \
    && [[ "$STAMP_VERSION" == "$BLACKHOLE_VERSION" ]] \
    && [[ "$STAMP_TT_SMI" == "$TT_SMI_VERSION" ]] \
    && [[ "$STAMP_TARGET" == "$TARGET_SLUG" ]] \
    && [[ "$STAMP_KERNEL" == "$KERNEL_RELEASE" ]] \
    && [[ -x /usr/local/bin/tt-smi ]] \
    && _blackhole_kmod_installed "$KERNEL_RELEASE" "$KMOD_NAME" \
    && [[ -f "/etc/udev/rules.d/${UDEV_RULE_NAME}" ]]; then
    NEED_INSTALL="false"
fi

ARTIFACTS_CHANGED="false"
if [[ "$NEED_INSTALL" == "false" ]]; then
    if [[ -d /usr/bin && -x /usr/local/bin/tt-smi ]] \
        && [[ "$(readlink -f /usr/bin/tt-smi 2>/dev/null || true)" != "$(readlink -f /usr/local/bin/tt-smi 2>/dev/null || true)" ]]; then
        ln -sf /usr/local/bin/tt-smi /usr/bin/tt-smi 2>/dev/null || true
    fi
    log_skip "Tenstorrent Blackhole tt-kmd ${BLACKHOLE_VERSION} + tt-smi ${TT_SMI_VERSION} (${CATALOG_SLUG}) is already installed (pass --force-build to recompile)"
else
    mkdir -p /var/lib/rvdk "$BH_LIB_ROOT" "$BUNDLE_DIR"
    chmod 0755 /var/lib/rvdk "$BH_LIB_ROOT" 2>/dev/null || true
    rvdk_prog 18 "Blackhole ${BLACKHOLE_VERSION}: verifying download & runtime prerequisites..."
    rvdk_apt_ensure curl ca-certificates zstd kmod udev python3 python3-venv python3-pip

    if [[ "$FORCE_BUILD" == "false" ]]; then
        HAVE_VERIFIED_LOCAL="false"
        if [[ -f "$LOCAL_BUNDLE" ]]; then
            EXPECTED_LOCAL_SHA="$(printf '%s' "$BUNDLE_SHA256" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            if [[ -z "$EXPECTED_LOCAL_SHA" && -f "$LOCAL_BUNDLE_SHA" ]]; then
                EXPECTED_LOCAL_SHA="$(awk '{print tolower($1); exit}' "$LOCAL_BUNDLE_SHA")"
            fi
            if [[ -z "$EXPECTED_LOCAL_SHA" && -z "${BLACKHOLE_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_LOCAL_SHA="$(_blackhole_pinned_bundle_sha256 "$CATALOG_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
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
            if [[ -z "$EXPECTED_BUNDLE_SHA" && -z "${BLACKHOLE_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_BUNDLE_SHA="$(_blackhole_pinned_bundle_sha256 "$CATALOG_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            fi
            if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" != "true" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                if [[ -n "${BLACKHOLE_PREBUILT_URL:-}" ]]; then
                    log_fatal "Refusing to trust unpinned BLACKHOLE_PREBUILT_URL (${BUNDLE_URL}) without --bundle-sha256 <hex64>, --allow-remote-sha256, or --force-build."
                fi
                if [[ "${PREBUILT_ONLY:-false}" == "true" ]]; then
                    log_fatal "No pinned SHA-256 digest is recorded for ${BUNDLE_NAME} (${CATALOG_SLUG}) and --prebuilt-only was requested. Pass --bundle-sha256 <hex64> or --allow-remote-sha256."
                fi
                log_warn "No pinned SHA-256 digest is recorded in catalog/bundles.json for ${BUNDLE_NAME} (${CATALOG_SLUG}); falling back to native source compilation (--force-build)..."
                FORCE_BUILD="true"
            else
                if [[ -n "$EXPECTED_BUNDLE_SHA" ]] && [[ ! "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
                    log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                fi
                if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" && "$BUNDLE_URL" != https://* ]]; then
                    log_fatal "Refusing to fetch remote .sha256 sidecar over insecure non-HTTPS URL (${BUNDLE_URL}); use https:// or pass an explicit --bundle-sha256 <hex64> pin."
                fi
                rvdk_prog 28 "Blackhole ${BLACKHOLE_VERSION}: pulling ${CATALOG_SLUG} runtime bundle..."
                log_info "Pulling precompiled ${CATALOG_SLUG} bundle from ${BUNDLE_URL}..."
                _BH_TMP_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/rvdk-blackhole-bundle.XXXXXX")"
                if _blackhole_curl "$BUNDLE_URL" -fL --retry 3 -o "$_BH_TMP_ARCHIVE" 2>/dev/null; then
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" ]]; then
                        if _blackhole_curl "${BUNDLE_URL}.sha256" -fsSL --retry 3 -o "${_BH_TMP_ARCHIVE}.sha256" 2>/dev/null; then
                            EXPECTED_BUNDLE_SHA="$(awk '{print tolower($1); exit}' "${_BH_TMP_ARCHIVE}.sha256")"
                        elif [[ "$SKIP_BUNDLE_SHA" != "true" ]]; then
                            rm -f "$_BH_TMP_ARCHIVE" "${_BH_TMP_ARCHIVE}.sha256"
                            _BH_TMP_ARCHIVE=""
                            log_fatal "Fail-closed security check: missing SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                        fi
                    fi
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                        rm -f "$_BH_TMP_ARCHIVE" "${_BH_TMP_ARCHIVE}.sha256"
                        _BH_TMP_ARCHIVE=""
                        log_fatal "Fail-closed security check: empty SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                    fi
                    if [[ -n "$EXPECTED_BUNDLE_SHA" ]]; then
                        [[ "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]] || log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                        ACTUAL_BUNDLE_SHA="$(rvdk_sha256_file "$_BH_TMP_ARCHIVE")"
                        if [[ "$ACTUAL_BUNDLE_SHA" != "$EXPECTED_BUNDLE_SHA" ]]; then
                            rm -f "$_BH_TMP_ARCHIVE" "${_BH_TMP_ARCHIVE}.sha256"
                            _BH_TMP_ARCHIVE=""
                            log_fatal "SHA-256 MISMATCH on ${BUNDLE_URL}! Expected ${EXPECTED_BUNDLE_SHA}, got ${ACTUAL_BUNDLE_SHA}."
                        fi
                        printf '%s  %s\n' "$ACTUAL_BUNDLE_SHA" "$BUNDLE_NAME" | rvdk_atomic_write "$LOCAL_BUNDLE_SHA" 0644
                        log_ok "Verified bundle SHA-256: ${ACTUAL_BUNDLE_SHA:0:16}..."
                    fi
                    mv -f "$_BH_TMP_ARCHIVE" "$LOCAL_BUNDLE"
                    rm -f "${_BH_TMP_ARCHIVE}.sha256" 2>/dev/null || true
                    _BH_TMP_ARCHIVE=""
                    chmod 0644 "$LOCAL_BUNDLE"
                else
                    rm -f "$_BH_TMP_ARCHIVE" "${_BH_TMP_ARCHIVE}.sha256"
                    _BH_TMP_ARCHIVE=""
                    if [[ -n "$EXPECTED_BUNDLE_SHA" || -n "${BLACKHOLE_PREBUILT_URL:-}" || "${PREBUILT_ONLY:-false}" == "true" ]]; then
                        log_fatal "Failed to download prebuilt bundle from ${BUNDLE_URL} (pass --force-build to compile from source)."
                    fi
                    log_warn "No prebuilt bundle published at ${BUNDLE_URL}; falling back to native source compile (--force-build)..."
                    FORCE_BUILD="true"
                fi
            fi
        fi
    fi

    if [[ "$FORCE_BUILD" == "true" ]]; then
        _BH_BUILD_ACTIVE="true"
        rvdk_prog 30 "Blackhole ${BLACKHOLE_VERSION}: installing kernel headers & build toolchain..."
        log_info "Executing native source build (--force-build) for Tenstorrent Blackhole tt-kmd ${BLACKHOLE_VERSION} + tt-smi ${TT_SMI_VERSION} (${CATALOG_SLUG})..."

        rvdk_apt_ensure git cmake ninja-build build-essential pkg-config protobuf-compiler libprotobuf-dev python3-dev python3-venv python3-pip libssl-dev libhwloc-dev
        _blackhole_ensure_kernel_headers "$KERNEL_RELEASE"

        BUILD_JOBS="$(_blackhole_compute_build_jobs)"
        CARGO_BIN_DIR="$(_blackhole_locate_cargo_bin)"
        if [[ -z "$CARGO_BIN_DIR" ]]; then
            log_info "Installing Rust toolchain via rustup for native riscv64 pyluwen build..."
            export RUSTUP_HOME="${BUILD_DIR}/rustup"
            export CARGO_HOME="${BUILD_DIR}/cargo"
            mkdir -p "$RUSTUP_HOME" "$CARGO_HOME"
            _blackhole_curl "https://sh.rustup.rs" -4 -fsSL | env RUSTUP_HOME="$RUSTUP_HOME" CARGO_HOME="$CARGO_HOME" sh -s -- -y --profile minimal --no-modify-path
            CARGO_BIN_DIR="${CARGO_HOME}/bin"
        elif [[ "$CARGO_BIN_DIR" == "${REAL_HOME:-}/.cargo/bin" ]]; then
            export CARGO_HOME="${REAL_HOME}/.cargo"
            [[ -d "${REAL_HOME}/.rustup" ]] && export RUSTUP_HOME="${REAL_HOME}/.rustup"
        fi
        export PATH="${CARGO_BIN_DIR}:${PATH}"
        command -v cargo >/dev/null 2>&1 || log_fatal "Rust cargo binary unavailable for pyluwen native wheel build."

        rm -rf "$BUILD_DIR"
        mkdir -p "${BUILD_DIR}/tt-kmd" "${BUILD_DIR}/luwen" "${BUILD_DIR}/tt-umd" "${BUILD_DIR}/wheels-built" "${BUILD_DIR}/wheels" "${BUILD_DIR}/build-venv"
        chmod 0755 /var/lib/rvdk "$BH_LIB_ROOT" "$BUILD_DIR" 2>/dev/null || true

        # 2a. Compile tenstorrent.ko from tenstorrent/tt-kmd
        rvdk_prog 38 "Blackhole ${BLACKHOLE_VERSION}: cloning tenstorrent/tt-kmd (ttkmd-${BLACKHOLE_VERSION})..."
        git clone --depth 1 --branch "ttkmd-${BLACKHOLE_VERSION}" https://github.com/tenstorrent/tt-kmd.git "${BUILD_DIR}/tt-kmd" -q

        rvdk_prog 45 "Blackhole ${BLACKHOLE_VERSION}: compiling tenstorrent.ko for ${KERNEL_RELEASE}..."
        env -u TARGET_ARCH -u TARGET_MACH \
            make -C "/lib/modules/${KERNEL_RELEASE}/build" \
            M="${BUILD_DIR}/tt-kmd" \
            modules \
            -j"${BUILD_JOBS}"

        BUILT_KO="${BUILD_DIR}/tt-kmd/${KMOD_NAME}.ko"
        [[ -f "$BUILT_KO" && ! -L "$BUILT_KO" ]] || log_fatal "Kernel module build finished without producing ${KMOD_NAME}.ko"
        log_ok "Compiled kernel module: ${BUILT_KO}"

        # 2b. Prepare isolated Python build venv (maturin, scikit-build-core, pybind11, wheel; system cmake/ninja)
        rvdk_prog 52 "Blackhole ${BLACKHOLE_VERSION}: preparing native wheel build environment..."
        python3 -m venv "${BUILD_DIR}/build-venv"
        BPIP="${BUILD_DIR}/build-venv/bin/pip"
        "$BPIP" install -q --upgrade pip wheel setuptools
        "$BPIP" install -q --prefer-binary --extra-index-url "$RISE_WHEEL_INDEX" maturin scikit-build-core pybind11

        # 2c. Build native riscv64 pyluwen wheel from tenstorrent/luwen main (uses system protoc)
        rvdk_prog 60 "Blackhole ${BLACKHOLE_VERSION}: compiling native riscv64 pyluwen wheel (Rust + system protoc)..."
        git clone --depth 1 https://github.com/tenstorrent/luwen.git "${BUILD_DIR}/luwen" -q
        PYLUWEN_SRC="${BUILD_DIR}/luwen/bind/pyluwen"
        [[ -d "$PYLUWEN_SRC" ]] || PYLUWEN_SRC="${BUILD_DIR}/luwen/crates/pyluwen"
        [[ -d "$PYLUWEN_SRC" ]] || PYLUWEN_SRC="${BUILD_DIR}/luwen"
        env -u TARGET_ARCH -u TARGET_MACH \
            PROTOC=/usr/bin/protoc \
            PROTOC_INCLUDE=/usr/include \
            CARGO_BUILD_JOBS="${BUILD_JOBS}" \
            "$BPIP" wheel --no-deps --no-build-isolation \
            -w "${BUILD_DIR}/wheels-built" \
            "$PYLUWEN_SRC"

        # 2d. Build native riscv64 tt-umd wheel from tenstorrent/tt-umd tag v${TT_UMD_VERSION}
        rvdk_prog 72 "Blackhole ${BLACKHOLE_VERSION}: compiling native riscv64 tt-umd v${TT_UMD_VERSION} wheel (CMake + Ninja)..."
        git clone --depth 1 --branch "v${TT_UMD_VERSION}" --recurse-submodules --shallow-submodules https://github.com/tenstorrent/tt-umd.git "${BUILD_DIR}/tt-umd" -q
        env -u TARGET_ARCH -u TARGET_MACH \
            CMAKE_BUILD_PARALLEL_LEVEL="${BUILD_JOBS}" \
            "$BPIP" wheel --no-deps --no-build-isolation \
            -w "${BUILD_DIR}/wheels-built" \
            "${BUILD_DIR}/tt-umd"

        # 2e. Collect tt-smi, its offline dependency wheelhouse (preferring RISE riscv64 wheels),
        #     and a modern pip wheel (Ubuntu 24.04 stock pip 24.0 lacks manylinux_*_riscv64 tags)
        rvdk_prog 80 "Blackhole ${BLACKHOLE_VERSION}: collecting offline tt-smi ${TT_SMI_VERSION} wheelhouse..."
        "$BPIP" wheel \
            --prefer-binary \
            --extra-index-url "$RISE_WHEEL_INDEX" \
            --find-links "${BUILD_DIR}/wheels-built" \
            -w "${BUILD_DIR}/wheels" \
            "tt-smi==${TT_SMI_VERSION}"
        "$BPIP" download --only-binary=:all: -d "${BUILD_DIR}/wheels" pip
        cp -f "${BUILD_DIR}/wheels-built/"*.whl "${BUILD_DIR}/wheels/"

        # Ensure only one pyluwen & tt_umd wheel exists (ours, compiled natively for riscv64)
        compgen -G "${BUILD_DIR}/wheels/pyluwen-*.whl" >/dev/null 2>&1 || log_fatal "Missing built pyluwen wheel in ${BUILD_DIR}/wheels"
        compgen -G "${BUILD_DIR}/wheels/tt_umd-*.whl" >/dev/null 2>&1 || log_fatal "Missing built tt_umd wheel in ${BUILD_DIR}/wheels"
        compgen -G "${BUILD_DIR}/wheels/tt_smi-*.whl" >/dev/null 2>&1 || log_fatal "Missing tt_smi wheel in ${BUILD_DIR}/wheels"

        _BH_TMP_PKG="$(mktemp -d)"
        chmod 0755 "$_BH_TMP_PKG"
        install -d -m 0755 -o root -g root \
            "${_BH_TMP_PKG}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc" \
            "${_BH_TMP_PKG}/etc/udev/rules.d" \
            "${_BH_TMP_PKG}/wheels"

        install -m 0644 -o root -g root "$BUILT_KO" \
            "${_BH_TMP_PKG}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"

        UDEV_SRC="${BUILD_DIR}/tt-kmd/udev-${UDEV_RULE_NAME}"
        if [[ ! -f "$UDEV_SRC" ]]; then
            UDEV_SRC="${BUILD_DIR}/tt-kmd/${UDEV_RULE_NAME}"
        fi
        if [[ -f "$UDEV_SRC" && ! -L "$UDEV_SRC" ]]; then
            install -m 0644 -o root -g root "$UDEV_SRC" "${_BH_TMP_PKG}/etc/udev/rules.d/${UDEV_RULE_NAME}"
        else
            rvdk_atomic_write "${_BH_TMP_PKG}/etc/udev/rules.d/${UDEV_RULE_NAME}" 0644 <<'EOF'
SUBSYSTEM=="tenstorrent", MODE="0666"
SUBSYSTEM=="tenstorrent", ATTRS{device}=="0x401e", ATTR{tt_asic_id}=="?*", SYMLINK+="tenstorrent/by-id/wormhole-%s{tt_asic_id}"
SUBSYSTEM=="tenstorrent", ATTRS{device}=="0xb140", ATTR{tt_asic_id}=="?*", SYMLINK+="tenstorrent/by-id/blackhole-%s{tt_asic_id}"
EOF
        fi

        cp -f "${BUILD_DIR}/wheels/"*.whl "${_BH_TMP_PKG}/wheels/"
        chmod 0644 "${_BH_TMP_PKG}/wheels/"*.whl

        KMD_COMMIT="$(git -C "${BUILD_DIR}/tt-kmd" rev-parse --short=7 HEAD)"
        LUWEN_COMMIT="$(git -C "${BUILD_DIR}/luwen" rev-parse --short=7 HEAD)"
        UMD_COMMIT="$(git -C "${BUILD_DIR}/tt-umd" rev-parse --short=7 HEAD)"
        PY_ABI="$(python3 -c 'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}")')"
        BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        rvdk_kv_write "${_BH_TMP_PKG}/BUILD_INFO.env" 0644 "Managed by RVDK (mods/blackhole/forge.sh)" \
            "BLACKHOLE_VERSION=${BLACKHOLE_VERSION}" \
            "TT_SMI_VERSION=${TT_SMI_VERSION}" \
            "TT_UMD_VERSION=${TT_UMD_VERSION}" \
            "PYTHON_ABI=${PY_ABI}" \
            "TARGET_SLUG=${TARGET_SLUG}" \
            "KERNEL_RELEASE=${KERNEL_RELEASE}" \
            "CATALOG_SLUG=${CATALOG_SLUG}" \
            "KMD_COMMIT=${KMD_COMMIT}" \
            "LUWEN_COMMIT=${LUWEN_COMMIT}" \
            "UMD_COMMIT=${UMD_COMMIT}" \
            "BUILT_AT=${BUILD_DATE}"

        rvdk_prog 85 "Blackhole ${BLACKHOLE_VERSION}: packaging RVDK catalog bundle (${BUNDLE_NAME})..."
        tar -I 'zstd -9 -T0' -cf "$LOCAL_BUNDLE" -C "$_BH_TMP_PKG" .
        rm -rf "$_BH_TMP_PKG"
        _BH_TMP_PKG=""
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
        _BH_BUILD_ACTIVE="false"
    fi

    rvdk_prog 88 "Blackhole ${BLACKHOLE_VERSION}: installing driver & offline tt-smi from verified bundle..."
    _BH_TMP_EXTRACT="$(mktemp -d)"
    tar --no-same-owner --no-same-permissions -I zstd -xf "$LOCAL_BUNDLE" -C "$_BH_TMP_EXTRACT"
    _blackhole_validate_extracted_symlinks "$_BH_TMP_EXTRACT"

    EXTRACT_KO="${_BH_TMP_EXTRACT}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"
    [[ -f "$EXTRACT_KO" && ! -L "$EXTRACT_KO" ]] || log_fatal "Invalid Blackhole bundle ${LOCAL_BUNDLE}: missing kernel module for ${KERNEL_RELEASE} (${KMOD_NAME}.ko)."
    if [[ ! -d "${_BH_TMP_EXTRACT}/wheels" ]] || ! compgen -G "${_BH_TMP_EXTRACT}/wheels/tt_smi-*.whl" >/dev/null 2>&1; then
        log_fatal "Invalid Blackhole bundle ${LOCAL_BUNDLE}: missing offline tt-smi wheels."
    fi

    install -d -m 0755 \
        "/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc" \
        /etc/udev/rules.d \
        /etc/modules-load.d \
        /usr/local/bin \
        /opt/rvdk

    # Only overwrite standalone misc module if DKMS does not already own a matching vermagic build
    if [[ ! -f "/lib/modules/${KERNEL_RELEASE}/updates/dkms/${KMOD_NAME}.ko" && ! -f "/lib/modules/${KERNEL_RELEASE}/updates/dkms/${KMOD_NAME}.ko.zst" ]]; then
        install -m 0644 -o root -g root "$EXTRACT_KO" \
            "/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"
    fi

    if [[ -f "${_BH_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" && ! -L "${_BH_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" ]]; then
        install -m 0644 -o root -g root "${_BH_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" "/etc/udev/rules.d/${UDEV_RULE_NAME}"
    else
        rvdk_atomic_write "/etc/udev/rules.d/${UDEV_RULE_NAME}" 0644 <<'EOF'
SUBSYSTEM=="tenstorrent", MODE="0666"
SUBSYSTEM=="tenstorrent", ATTRS{device}=="0x401e", ATTR{tt_asic_id}=="?*", SYMLINK+="tenstorrent/by-id/wormhole-%s{tt_asic_id}"
SUBSYSTEM=="tenstorrent", ATTRS{device}=="0xb140", ATTR{tt_asic_id}=="?*", SYMLINK+="tenstorrent/by-id/blackhole-%s{tt_asic_id}"
EOF
    fi

    printf '%s\n' "$KMOD_NAME" | rvdk_atomic_write /etc/modules-load.d/rvdk-blackhole.conf 0644

    # Install offline native riscv64 tt-smi wheelhouse into /opt/rvdk/blackhole-venv
    # Upgrade bundled pip offline first so Ubuntu 24.04 stock pip 24.0 gains manylinux_*_riscv64 tag support
    python3 -m venv --clear "$TT_VENV_DIR"
    if compgen -G "${_BH_TMP_EXTRACT}/wheels/pip-*.whl" >/dev/null 2>&1; then
        "${TT_VENV_DIR}/bin/pip" install -q --no-index --find-links "${_BH_TMP_EXTRACT}/wheels" --upgrade pip
    fi
    "${TT_VENV_DIR}/bin/pip" install -q --no-index --find-links "${_BH_TMP_EXTRACT}/wheels" "tt-smi==${TT_SMI_VERSION}"
    chown -R root:root "$TT_VENV_DIR"
    chmod -R a+rX "$TT_VENV_DIR"
    ln -sf "${TT_VENV_DIR}/bin/tt-smi" /usr/local/bin/tt-smi
    if [[ -d /usr/bin ]]; then
        ln -sf /usr/local/bin/tt-smi /usr/bin/tt-smi 2>/dev/null || true
    fi

    depmod -a "$KERNEL_RELEASE"
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm trigger --subsystem-match=tenstorrent 2>/dev/null || true
    fi

    rvdk_kv_write "$INSTALLED_STAMP" 0644 "Managed by RVDK (mods/blackhole/forge.sh)" \
        "BH_STAMP_VERSION=${BLACKHOLE_VERSION}" \
        "BH_STAMP_TT_SMI=${TT_SMI_VERSION}" \
        "BH_STAMP_TARGET=${TARGET_SLUG}" \
        "BH_STAMP_KERNEL=${KERNEL_RELEASE}" \
        "BH_STAMP_KMOD=${KMOD_NAME}"

    rm -rf "$_BH_TMP_EXTRACT"
    _BH_TMP_EXTRACT=""
    ARTIFACTS_CHANGED="true"
    log_ok "Installed Tenstorrent Blackhole tt-kmd ${BLACKHOLE_VERSION} + tt-smi ${TT_SMI_VERSION} (${CATALOG_SLUG}) -> /usr/local/bin/tt-smi"
fi

# 3. Runtime Kernel Module Activation & Operational Verification
rvdk_prog 94 "Blackhole ${BLACKHOLE_VERSION}: verifying kernel driver & tt-smi readiness..."
if [[ "$TT_SEATED" != "true" ]]; then
    log_skip "No Tenstorrent PCIe device (0x1e52) seated; skipping live modprobe & tt-smi verification"
elif _blackhole_kmod_blacklisted "$KMOD_NAME"; then
    log_skip "Kernel module '${KMOD_NAME}' is explicitly blacklisted under /etc/modprobe.d/; skipping live load"
else
    if _blackhole_kmod_loaded "$KMOD_NAME"; then
        log_skip "Kernel module '${KMOD_NAME}' already loaded"
    else
        modprobe "$KMOD_NAME"
        log_ok "Loaded kernel module '${KMOD_NAME}'"
    fi

    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 2>/dev/null || true
    fi

    TT_DEV=""
    for _try in 1 2 3 4 5 6 7 8 9 10; do
        if [[ -c /dev/tenstorrent/0 ]]; then
            TT_DEV="/dev/tenstorrent/0"
            break
        fi
        sleep 0.5
    done
    [[ -n "$TT_DEV" ]] || log_fatal "Tenstorrent kernel module '${KMOD_NAME}' loaded, but /dev/tenstorrent/0 did not appear."

    SMI_OUT=""
    if ! SMI_OUT="$(/usr/local/bin/tt-smi -s 2>&1)"; then
        log_fatal "tt-smi -s failed on ${TT_DEV}: ${SMI_OUT}"
    fi
    BOARD_LINE="$(python3 -c 'import json, sys; d = json.loads(sys.stdin.read()); di = (d.get("device_info") or [{}])[0]; bi = di.get("board_info") or {}; fi = di.get("firmwares") or {}; print("board=" + str(bi.get("board_type", "unknown")) + ",fw=" + str(fi.get("fw_bundle_version", "unknown")))' <<< "$SMI_OUT" 2>/dev/null || echo "board=unknown,fw=unknown")"

    if [[ "$ARTIFACTS_CHANGED" == "false" ]]; then
        log_skip "Tenstorrent Blackhole operational (${TT_DEV}, ${BOARD_LINE})"
    else
        log_ok "Tenstorrent Blackhole operational (${TT_DEV}, ${BOARD_LINE})"
    fi
fi

rvdk_prog 100 "Tenstorrent Blackhole tt-kmd ${BLACKHOLE_VERSION} + tt-smi ${TT_SMI_VERSION} converged"
