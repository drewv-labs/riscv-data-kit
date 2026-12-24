#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Module: Hailo NPU Kernel Driver, Firmware & HailoRT CLI (riscv64)
# Path: riscv-data-kit/src/mods/hailo/forge.sh
#
# Architecture & Supply-Chain Hardening:
#   • SHA-256 verifies precompiled RVDK catalog binary bundles (.tar.zst) keyed
#     by `<target_slug>-<kernel_release>` (matching `uname -r` vermagic) from
#     `catalog/bundles.json`, falling back cleanly to verified source compilation
#     unless `--prebuilt-only` or a custom unpinned URL is supplied.
#   • Supports `--force-build` native source compilation of `hailo-ai/hailort-drivers`
#     (`hailo_pci.ko` / `hailo1x_pci.ko`), SHA-256 verified Hailo firmware, and
#     `hailo-ai/hailort` (`libhailort` + `hailortcli`), emitting a reusable
#     `.tar.zst` + `.sha256` RVDK catalog bundle.
#   • Enforces strict idempotency (`[SKIP]` on converged re-runs) and optional
#     `--if-present` gating when no `1e60:*` PCIe accelerator is seated.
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
        log_info()  { printf "\033[1;36m[RVDK:HAILO]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG="C.UTF-8" LC_ALL="C.UTF-8"; }
        rvdk_resolve_caller() { REAL_USER="${SUDO_USER:-root}"; REAL_GRP="root"; export REAL_USER REAL_GRP; }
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

rvdk_log_init "RVDK:HAILO"

usage() {
    cat <<'EOF'
Usage: sudo rvdk mods/hailo [options]

Options:
  --family <auto|hailo8|hailo10h>
                              Hailo NPU family (default: auto via PCIe 0x1e60 device ID)
  --version <X.Y.Z>           HailoRT + driver release version (default: 4.24.0 for hailo8, 5.5.0 for hailo10h)
  --if-present                Exit 0 with [SKIP] if no Hailo PCIe device (vendor 0x1e60) is seated
  --force-build               Cold-compile kernel module + HailoRT from source & emit RVDK catalog .tar.zst bundle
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
    HAILO_FAMILY HAILO_VERSION HAILO_PREBUILT_URL HAILO_PREBUILT_SHA256 RVDK_RELEASE_BASE

HAILO_FAMILY="${HAILO_FAMILY:-auto}"
HAILO_VERSION="${HAILO_VERSION:-}"
IF_PRESENT="false"
FORCE_BUILD="false"
PREBUILT_ONLY="false"
KEEP_BUILD_DIR="false"
ALLOW_REMOTE_SHA="false"
SKIP_BUNDLE_SHA="false"
BUNDLE_SHA256="${HAILO_PREBUILT_SHA256:-}"
BUNDLE_OUT_DIR=""
RVDK_RELEASE_BASE="${RVDK_RELEASE_BASE:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
CLI_SOC=""
CLI_BOARD=""

_require_arg() {
    [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."
    return 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --family)
            _require_arg "$1" "${2:-}"
            HAILO_FAMILY="$(tr '[:upper:]' '[:lower:]' <<< "$2")"
            shift 2 ;;
        --family=*)
            _fval="${1#*=}"
            _require_arg "--family" "$_fval"
            HAILO_FAMILY="$(tr '[:upper:]' '[:lower:]' <<< "$_fval")"
            shift ;;
        --version)
            _require_arg "$1" "${2:-}"
            HAILO_VERSION="${2#v}"
            shift 2 ;;
        --version=*)
            _vval="${1#*=}"
            _require_arg "--version" "$_vval"
            HAILO_VERSION="${_vval#v}"
            shift ;;
        --if-present)
            IF_PRESENT="true"; shift ;;
        --force-build|--force-rebuild-hailo|--compile)
            FORCE_BUILD="true"; shift ;;
        --prebuilt-only)
            PREBUILT_ONLY="true"; shift ;;
        --keep-build-dir)
            KEEP_BUILD_DIR="true"; shift ;;
        --bundle-sha256)
            _require_arg "$1" "${2:-}"; BUNDLE_SHA256="$2"; shift 2 ;;
        --bundle-sha256=*)
            _sval="${1#*=}"
            _require_arg "--bundle-sha256" "$_sval"
            BUNDLE_SHA256="$_sval"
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

_hailo_detect_pci_devices() {
    local dev vendor devid
    for dev in /sys/bus/pci/devices/*; do
        [[ -r "${dev}/vendor" ]] || continue
        vendor="$(tr '[:upper:]' '[:lower:]' < "${dev}/vendor" 2>/dev/null || true)"
        if [[ "$vendor" == "0x1e60" ]]; then
            devid="$(tr '[:upper:]' '[:lower:]' < "${dev}/device" 2>/dev/null || echo "unknown")"
            printf '%s:%s\n' "$(basename "$dev")" "$devid"
        fi
    done
}

DETECTED_HAILO_PCI=()
while IFS= read -r _pci_line; do
    [[ -n "$_pci_line" ]] && DETECTED_HAILO_PCI+=("$_pci_line")
done < <(_hailo_detect_pci_devices)

HAILO_SEATED="false"
if (( ${#DETECTED_HAILO_PCI[@]} > 0 )); then
    HAILO_SEATED="true"
fi

if [[ "$IF_PRESENT" == "true" && "$HAILO_SEATED" != "true" ]]; then
    log_skip "No Hailo PCIe accelerator (vendor 0x1e60) detected on PCI bus (--if-present)"
    exit 0
fi

case "$HAILO_FAMILY" in
    auto)
        HAILO_FAMILY="hailo8"
        for _pci_entry in "${DETECTED_HAILO_PCI[@]+"${DETECTED_HAILO_PCI[@]}"}"; do
            case "${_pci_entry#*:}" in
                0x45c4|0x45c5)
                    HAILO_FAMILY="hailo10h"
                    ;;
                0x2864|0x2862)
                    HAILO_FAMILY="hailo8"
                    ;;
            esac
        done
        ;;
    hailo8|h8|hailo-8|hailo8l|hailo-8l)
        HAILO_FAMILY="hailo8"
        ;;
    hailo10h|h10h|hailo-10h|hailo15)
        HAILO_FAMILY="hailo10h"
        ;;
    *)
        log_fatal "Unsupported --family '${HAILO_FAMILY}' (expected: auto | hailo8 | hailo10h)."
        ;;
esac

if [[ -z "$HAILO_VERSION" ]]; then
    if [[ "$HAILO_FAMILY" == "hailo10h" ]]; then
        HAILO_VERSION="5.5.0"
    else
        HAILO_VERSION="4.24.0"
    fi
fi
HAILO_VERSION="${HAILO_VERSION#v}"
[[ "$HAILO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] || log_fatal "Invalid --version '${HAILO_VERSION}'."

if [[ "$HAILO_FAMILY" == "hailo10h" ]]; then
    KMOD_NAME="hailo1x_pci"
    FW_BASENAME=""
    FW_URL=""
    FW_SHA256=""
    UDEV_RULE_NAME="51-hailo-udev.rules"
else
    KMOD_NAME="hailo_pci"
    FW_BASENAME="hailo8_fw.bin"
    FW_URL="https://hailo-hailort.s3.eu-west-2.amazonaws.com/Hailo8/${HAILO_VERSION}/FW/hailo8_fw.${HAILO_VERSION}.bin"
    FW_SHA256=""
    case "$HAILO_VERSION" in
        4.24.0) FW_SHA256="3ebeb209987bb0e484353be23774d3893908de84069016c4e37361c871d8433a" ;;
    esac
    UDEV_RULE_NAME="51-hailo-udev.rules"
fi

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

_hailo_curl() {
    local url="$1"
    shift
    if [[ "$url" == https://* ]]; then
        curl --proto '=https' --tlsv1.2 "$@" "$url"
    else
        curl "$@" "$url"
    fi
}

_HAILO_TMP_ARCHIVE=""
_HAILO_TMP_EXTRACT=""
_HAILO_TMP_PKG=""
_HAILO_TMP_DEB=""
_HAILO_BUILD_ACTIVE="false"
HAILO_LIB_ROOT="/var/lib/rvdk/hailo-riscv64"
BUNDLE_DIR="${HAILO_LIB_ROOT}/bundles"
BUILD_DIR="${HAILO_LIB_ROOT}/build"
INSTALLED_STAMP="${HAILO_LIB_ROOT}/installed.env"

_rvdk_hailo_cleanup() {
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        declare -F _rvdk_cleanup_tmpfiles >/dev/null 2>&1 && _rvdk_cleanup_tmpfiles || true
    fi
    [[ -n "$_HAILO_TMP_ARCHIVE" ]] && rm -f "$_HAILO_TMP_ARCHIVE" "${_HAILO_TMP_ARCHIVE}.sha256" 2>/dev/null || true
    [[ -n "$_HAILO_TMP_DEB" ]] && rm -f "$_HAILO_TMP_DEB" 2>/dev/null || true
    [[ -n "$_HAILO_TMP_EXTRACT" && -d "$_HAILO_TMP_EXTRACT" ]] && rm -rf "$_HAILO_TMP_EXTRACT" 2>/dev/null || true
    [[ -n "$_HAILO_TMP_PKG" && -d "$_HAILO_TMP_PKG" ]] && rm -rf "$_HAILO_TMP_PKG" 2>/dev/null || true
    if [[ "$_HAILO_BUILD_ACTIVE" == "true" && "$KEEP_BUILD_DIR" != "true" && -d "$BUILD_DIR" ]]; then
        rm -rf "$BUILD_DIR" 2>/dev/null || true
    fi
}
if declare -F rvdk_register_cleanup >/dev/null 2>&1; then
    rvdk_register_cleanup _rvdk_hailo_cleanup
elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
    trap '_rvdk_hailo_cleanup' EXIT
    trap '_rvdk_hailo_cleanup; trap - EXIT INT; kill -INT $$' INT
    trap '_rvdk_hailo_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
fi

rvdk_prog_init "Hailo ${HAILO_VERSION} (${HAILO_FAMILY}): detecting RISC-V silicon & kernel..."

# 1. Resolve Silicon Target, Kernel Release & Compiler Profile via lib/kit.sh
UNAME_M="$(uname -m)"
KERNEL_RELEASE="$(uname -r)"
case "$UNAME_M" in
    riscv64|x86_64|amd64|aarch64|arm64) ;;
    *) log_fatal "Unsupported CPU architecture for Hailo runtime: ${UNAME_M}" ;;
esac

_KIT_ARGS=()
[[ -n "$CLI_SOC" ]] && _KIT_ARGS+=("--soc" "$CLI_SOC")
[[ -n "$CLI_BOARD" ]] && _KIT_ARGS+=("--board" "$CLI_BOARD")
rvdk_kit_resolve ${_KIT_ARGS[@]+"${_KIT_ARGS[@]}"}

if ! rvdk_kit_compiler_profile "${CLI_SOC:-${RVDK_SOC:-}}" "$UNAME_M"; then
    log_fatal "Unsupported CPU/SoC target for Hailo runtime: '${RVDK_DT_MODEL:-unknown}' (${UNAME_M})."
fi
TARGET_SLUG="$RVDK_TARGET_SLUG"
CATALOG_SLUG="${TARGET_SLUG}-${KERNEL_RELEASE}"

BUNDLE_NAME="hailo-${HAILO_VERSION}-${CATALOG_SLUG}.tar.zst"
BUNDLE_URL="${HAILO_PREBUILT_URL:-${RVDK_RELEASE_BASE}/${BUNDLE_NAME}}"
LOCAL_BUNDLE="${BUNDLE_DIR}/${BUNDLE_NAME}"
LOCAL_BUNDLE_SHA="${LOCAL_BUNDLE}.sha256"

# Official rvdk-v2 release bundle SHA-256 registry backed by catalog/bundles.json,
# with an embedded fallback for standalone bundled execution.
_hailo_pinned_bundle_sha256() {
    local catalog_slug="${1:-${CATALOG_SLUG:-}}"
    local bundle_name="${2:-${BUNDLE_NAME:-hailo-${HAILO_VERSION:-4.24.0}-${catalog_slug}.tar.zst}}"
    local catalog_ver="${HAILO_VERSION:-4.24.0}"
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
        mod = bundles.get("hailo") or bundles.get("mods/hailo")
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
                    ((.bundles.hailo[$ver][$slug] // .bundles["mods/hailo"][$ver][$slug]) // empty) as $e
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
        spacemit-k1-6.6.63-ky:hailo-4.24.0-spacemit-k1-6.6.63-ky.tar.zst)
            printf 'cb66e109c39975ca3e7d07759033fb2e332ce167b51a981d499934bf94fd5e01\n'
            ;;
        starfive-jh7110-6.12.5-starfive:hailo-4.24.0-starfive-jh7110-6.12.5-starfive.tar.zst)
            printf 'bb55525439ef31172131099340e4005e4bdafbbba5ba2b4a636736d6ead031e0\n'
            ;;
        *)
            printf ''
            ;;
    esac
}

_hailo_kmod_installed() {
    local krel="$1"
    local mod="$2"
    if [[ -f "/lib/modules/${krel}/kernel/drivers/misc/${mod}.ko" ]] \
        || [[ -f "/lib/modules/${krel}/kernel/drivers/misc/${mod}.ko.xz" ]] \
        || [[ -f "/lib/modules/${krel}/kernel/drivers/misc/${mod}.ko.zst" ]]; then
        return 0
    fi
    modinfo -k "$krel" "$mod" >/dev/null 2>&1
}

_hailo_kmod_loaded() {
    local mod="$1"
    [[ -r /proc/modules ]] && awk -v m="$mod" '$1 == m { found=1; exit } END { exit !found }' /proc/modules
}

_hailo_kmod_blacklisted() {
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

_hailo_ensure_kernel_headers() {
    local krel="$1"
    local kbuild="/lib/modules/${krel}/build"
    if [[ -f "${kbuild}/Makefile" ]]; then
        log_skip "Kernel build headers present at ${kbuild}"
        return 0
    fi

    log_info "Kernel headers missing at ${kbuild}; attempting to provision matching headers for ${krel}..."
    local local_deb=""
    if [[ "$krel" == *-ky ]]; then
        for local_deb in /opt/linux-headers-current-ky_*.deb; do
            if [[ -f "$local_deb" ]]; then
                log_info "Installing staged vendor kernel headers package: ${local_deb}..."
                dpkg -i "$local_deb"
                break
            fi
        done
    elif [[ "$krel" == "6.12.5-starfive" && "$UNAME_M" == "riscv64" ]]; then
        local sf_url="https://debianrepo-t.starfivetech.com/VF2-Lite/pool/contrib/l/linux-upstream/linux-headers-6.12.5-starfive_6.12.5-starfive-70SF_riscv64.deb"
        local sf_sha="0c68356073acdb0b03653e9085eb612413878befa078bc33c29868d312d6dee4"
        local cache_deb="${RVDK_CACHE_DIR:-/var/cache/rvdk}/linux-headers-6.12.5-starfive_6.12.5-starfive-70SF_riscv64.deb"
        mkdir -p "$(dirname "$cache_deb")"
        if [[ ! -f "$cache_deb" ]] || [[ "$(rvdk_sha256_file "$cache_deb")" != "$sf_sha" ]]; then
            log_info "Downloading SHA-256 verified StarFive 6.12.5 kernel headers..."
            _HAILO_TMP_DEB="$(mktemp "${TMPDIR:-/tmp}/rvdk-hailo-kheaders.XXXXXX.deb")"
            _hailo_curl "$sf_url" -fL --retry 3 -o "$_HAILO_TMP_DEB"
            local got_sha
            got_sha="$(rvdk_sha256_file "$_HAILO_TMP_DEB")"
            if [[ "$got_sha" != "$sf_sha" ]]; then
                rm -f "$_HAILO_TMP_DEB"
                _HAILO_TMP_DEB=""
                log_fatal "SHA-256 MISMATCH for StarFive kernel headers: expected ${sf_sha}, got ${got_sha}."
            fi
            mv -f "$_HAILO_TMP_DEB" "$cache_deb"
            _HAILO_TMP_DEB=""
            chmod 0644 "$cache_deb"
        fi
        dpkg -i "$cache_deb"
    else
        rvdk_apt_ensure "linux-headers-${krel}" || true
    fi

    if [[ ! -f "${kbuild}/Makefile" ]]; then
        log_fatal "Kernel headers for '${krel}' are still missing at ${kbuild}/Makefile. Install matching linux-headers before building ${KMOD_NAME}."
    fi
    log_ok "Kernel headers ready at ${kbuild}"
}

_hailo_validate_extracted_symlinks() {
    local root_dir="$1"
    local root_real link target resolved
    root_real="$(readlink -f "$root_dir")"
    while IFS= read -r -d '' link; do
        target="$(readlink "$link")"
        if [[ "$target" == /* ]]; then
            log_fatal "Refusing Hailo bundle containing absolute symlink: ${link} -> ${target}"
        fi
        resolved="$(readlink -f "$link" 2>/dev/null || true)"
        if [[ -z "$resolved" || "$resolved" != "${root_real}/"* ]]; then
            log_fatal "Refusing Hailo bundle symlink escaping staging root: ${link} -> ${target}"
        fi
    done < <(find "$root_dir" -type l -print0)
}

_hailo_compute_build_jobs() {
    local cpus mem_kb mem_gb max_by_ram jobs
    cpus="$(nproc 2>/dev/null || echo 2)"
    mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 4194304)"
    mem_gb=$(( mem_kb / 1048576 ))
    # Cap parallel C++ compiler jobs (~2 GiB per g++ unit) to avoid OOM on 4-8 GiB SBCs
    max_by_ram=$(( mem_gb / 2 ))
    (( max_by_ram < 1 )) && max_by_ram=1
    jobs="$cpus"
    (( jobs > max_by_ram )) && jobs="$max_by_ram"
    printf '%s\n' "$jobs"
}

# 2. Check Idempotent Convergence State
rvdk_prog 12 "Hailo ${HAILO_VERSION}: checking driver, firmware & HailoRT state..."

STAMP_VERSION=""
STAMP_FAMILY=""
STAMP_TARGET=""
STAMP_KERNEL=""
if [[ -r "$INSTALLED_STAMP" ]]; then
    HAILO_STAMP_VERSION=""
    HAILO_STAMP_FAMILY=""
    HAILO_STAMP_TARGET=""
    HAILO_STAMP_KERNEL=""
    rvdk_kv_load "$INSTALLED_STAMP" HAILO_STAMP_VERSION HAILO_STAMP_FAMILY HAILO_STAMP_TARGET HAILO_STAMP_KERNEL || true
    STAMP_VERSION="${HAILO_STAMP_VERSION:-}"
    STAMP_FAMILY="${HAILO_STAMP_FAMILY:-}"
    STAMP_TARGET="${HAILO_STAMP_TARGET:-}"
    STAMP_KERNEL="${HAILO_STAMP_KERNEL:-}"
fi

NEED_INSTALL="true"
if [[ "$FORCE_BUILD" == "false" ]] \
    && [[ "$STAMP_VERSION" == "$HAILO_VERSION" ]] \
    && [[ "$STAMP_FAMILY" == "$HAILO_FAMILY" ]] \
    && [[ "$STAMP_TARGET" == "$TARGET_SLUG" ]] \
    && [[ "$STAMP_KERNEL" == "$KERNEL_RELEASE" ]] \
    && [[ -x /usr/local/bin/hailortcli ]] \
    && _hailo_kmod_installed "$KERNEL_RELEASE" "$KMOD_NAME" \
    && [[ -f "/etc/udev/rules.d/${UDEV_RULE_NAME}" ]] \
    && [[ -f /etc/ld.so.conf.d/rvdk-hailo.conf ]]; then
    if [[ -z "$FW_BASENAME" || -f "/lib/firmware/hailo/${FW_BASENAME}" ]]; then
        NEED_INSTALL="false"
    fi
fi

ARTIFACTS_CHANGED="false"
if [[ "$NEED_INSTALL" == "false" ]]; then
    if [[ -d /usr/bin && -x /usr/local/bin/hailortcli ]] \
        && [[ "$(readlink -f /usr/bin/hailortcli 2>/dev/null || true)" != "/usr/local/bin/hailortcli" ]]; then
        ln -sf /usr/local/bin/hailortcli /usr/bin/hailortcli 2>/dev/null || true
    fi
    log_skip "Hailo ${HAILO_VERSION} (${HAILO_FAMILY}, ${CATALOG_SLUG}) is already installed (pass --force-build to recompile)"
else
    mkdir -p /var/lib/rvdk "$HAILO_LIB_ROOT" "$BUNDLE_DIR"
    chmod 0755 /var/lib/rvdk "$HAILO_LIB_ROOT" 2>/dev/null || true
    rvdk_prog 18 "Hailo ${HAILO_VERSION}: verifying download & archive prerequisites..."
    rvdk_apt_ensure curl ca-certificates zstd kmod udev

    if [[ "$FORCE_BUILD" == "false" ]]; then
        HAVE_VERIFIED_LOCAL="false"
        if [[ -f "$LOCAL_BUNDLE" ]]; then
            EXPECTED_LOCAL_SHA="$(printf '%s' "$BUNDLE_SHA256" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            if [[ -z "$EXPECTED_LOCAL_SHA" && -f "$LOCAL_BUNDLE_SHA" ]]; then
                EXPECTED_LOCAL_SHA="$(awk '{print tolower($1); exit}' "$LOCAL_BUNDLE_SHA")"
            fi
            if [[ -z "$EXPECTED_LOCAL_SHA" && -z "${HAILO_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_LOCAL_SHA="$(_hailo_pinned_bundle_sha256 "$CATALOG_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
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
            if [[ -z "$EXPECTED_BUNDLE_SHA" && -z "${HAILO_PREBUILT_URL:-}" && "${RVDK_RELEASE_BASE%/}" == */rvdk-v2 ]]; then
                EXPECTED_BUNDLE_SHA="$(_hailo_pinned_bundle_sha256 "$CATALOG_SLUG" "$BUNDLE_NAME" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
            fi
            if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" != "true" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                if [[ -n "${HAILO_PREBUILT_URL:-}" ]]; then
                    log_fatal "Refusing to trust unpinned HAILO_PREBUILT_URL (${BUNDLE_URL}) without --bundle-sha256 <hex64>, --allow-remote-sha256, or --force-build."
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
                rvdk_prog 28 "Hailo ${HAILO_VERSION}: pulling ${CATALOG_SLUG} runtime bundle..."
                log_info "Pulling precompiled ${CATALOG_SLUG} bundle from ${BUNDLE_URL}..."
                _HAILO_TMP_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/rvdk-hailo-bundle.XXXXXX")"
                if _hailo_curl "$BUNDLE_URL" -fL --retry 3 -o "$_HAILO_TMP_ARCHIVE" 2>/dev/null; then
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$ALLOW_REMOTE_SHA" == "true" ]]; then
                        if _hailo_curl "${BUNDLE_URL}.sha256" -fsSL --retry 3 -o "${_HAILO_TMP_ARCHIVE}.sha256" 2>/dev/null; then
                            EXPECTED_BUNDLE_SHA="$(awk '{print tolower($1); exit}' "${_HAILO_TMP_ARCHIVE}.sha256")"
                        elif [[ "$SKIP_BUNDLE_SHA" != "true" ]]; then
                            rm -f "$_HAILO_TMP_ARCHIVE" "${_HAILO_TMP_ARCHIVE}.sha256"
                            _HAILO_TMP_ARCHIVE=""
                            log_fatal "Fail-closed security check: missing SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                        fi
                    fi
                    if [[ -z "$EXPECTED_BUNDLE_SHA" && "$SKIP_BUNDLE_SHA" != "true" ]]; then
                        rm -f "$_HAILO_TMP_ARCHIVE" "${_HAILO_TMP_ARCHIVE}.sha256"
                        _HAILO_TMP_ARCHIVE=""
                        log_fatal "Fail-closed security check: empty SHA-256 manifest at ${BUNDLE_URL}.sha256. Supply --bundle-sha256 <hex> or --force-build."
                    fi
                    if [[ -n "$EXPECTED_BUNDLE_SHA" ]]; then
                        [[ "$EXPECTED_BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]] || log_fatal "Invalid SHA-256 format '${EXPECTED_BUNDLE_SHA}' for ${BUNDLE_URL}."
                        ACTUAL_BUNDLE_SHA="$(rvdk_sha256_file "$_HAILO_TMP_ARCHIVE")"
                        if [[ "$ACTUAL_BUNDLE_SHA" != "$EXPECTED_BUNDLE_SHA" ]]; then
                            rm -f "$_HAILO_TMP_ARCHIVE" "${_HAILO_TMP_ARCHIVE}.sha256"
                            _HAILO_TMP_ARCHIVE=""
                            log_fatal "SHA-256 MISMATCH on ${BUNDLE_URL}! Expected ${EXPECTED_BUNDLE_SHA}, got ${ACTUAL_BUNDLE_SHA}."
                        fi
                        printf '%s  %s\n' "$ACTUAL_BUNDLE_SHA" "$BUNDLE_NAME" | rvdk_atomic_write "$LOCAL_BUNDLE_SHA" 0644
                        log_ok "Verified bundle SHA-256: ${ACTUAL_BUNDLE_SHA:0:16}..."
                    fi
                    mv -f "$_HAILO_TMP_ARCHIVE" "$LOCAL_BUNDLE"
                    rm -f "${_HAILO_TMP_ARCHIVE}.sha256" 2>/dev/null || true
                    _HAILO_TMP_ARCHIVE=""
                    chmod 0644 "$LOCAL_BUNDLE"
                else
                    rm -f "$_HAILO_TMP_ARCHIVE" "${_HAILO_TMP_ARCHIVE}.sha256"
                    _HAILO_TMP_ARCHIVE=""
                    if [[ -n "$EXPECTED_BUNDLE_SHA" || -n "${HAILO_PREBUILT_URL:-}" || "${PREBUILT_ONLY:-false}" == "true" ]]; then
                        log_fatal "Failed to download prebuilt bundle from ${BUNDLE_URL} (pass --force-build to compile from source)."
                    fi
                    log_warn "No prebuilt bundle published at ${BUNDLE_URL}; falling back to native source compile (--force-build)..."
                    FORCE_BUILD="true"
                fi
            fi
        fi
    fi

    if [[ "$FORCE_BUILD" == "true" ]]; then
        _HAILO_BUILD_ACTIVE="true"
        rvdk_prog 32 "Hailo ${HAILO_VERSION}: installing kernel headers & build toolchain..."
        log_info "Executing native source build (--force-build) for Hailo ${HAILO_VERSION} (${HAILO_FAMILY}, ${CATALOG_SLUG})..."

        rvdk_apt_ensure git cmake build-essential bc flex bison libssl-dev pkg-config
        _hailo_ensure_kernel_headers "$KERNEL_RELEASE"

        BUILD_USER="_apt"
        if ! id -u "$BUILD_USER" >/dev/null 2>&1; then
            BUILD_USER="nobody"
        fi
        BUILD_GRP="$(id -gn "$BUILD_USER" 2>/dev/null || echo "nogroup")"
        BUILD_JOBS="$(_hailo_compute_build_jobs)"

        rvdk_kit_probe_cflags gcc
        OPT_FLAGS="$RVDK_OPT_CFLAGS"
        # SpacemiT X60 traps misaligned RVV 1.0 element stores (vse16.v, scause=6) on
        # packed HailoRT LayerInfo structs under Linux 6.6.63-ky; strip RVV 'v' while
        # preserving Zba/Zbb/Zbc/Zbs bitmanip and hardware unaligned scalar access.
        if [[ "$TARGET_SLUG" == "spacemit-k1" ]]; then
            OPT_FLAGS="${OPT_FLAGS//rv64gcv/rv64gc}"
        fi
        log_info "Selected silicon build profile: OPT_FLAGS='${OPT_FLAGS}' | parallel jobs=${BUILD_JOBS} | kernel=${KERNEL_RELEASE}"

        rm -rf "$BUILD_DIR"
        mkdir -p "${BUILD_DIR}/drivers" "${BUILD_DIR}/hailort" "${BUILD_DIR}/hailort-build" "${BUILD_DIR}/home"
        chmod 0755 /var/lib/rvdk "$HAILO_LIB_ROOT" "$BUILD_DIR" 2>/dev/null || true
        chown -R "${BUILD_USER}:${BUILD_GRP}" "$BUILD_DIR"

        _hailo_run_build() {
            (
                cd "$BUILD_DIR"
                run_as_user "$BUILD_USER" env -u TARGET_ARCH -u TARGET_MACH \
                    HOME="${BUILD_DIR}/home" \
                    CMAKE_BUILD_PARALLEL_LEVEL="${BUILD_JOBS}" \
                    "$@"
            )
        }

        rvdk_prog 40 "Hailo ${HAILO_VERSION}: cloning hailort-drivers v${HAILO_VERSION}..."
        _hailo_run_build git clone --depth 1 --branch "v${HAILO_VERSION}" https://github.com/hailo-ai/hailort-drivers.git "${BUILD_DIR}/drivers" -q

        rvdk_prog 46 "Hailo ${HAILO_VERSION}: compiling ${KMOD_NAME}.ko for kernel ${KERNEL_RELEASE}..."
        # Strip GNU Make TARGET_ARCH / TARGET_MACH to prevent cross-compile arch clobbering
        env -u TARGET_ARCH -u TARGET_MACH \
            make -C "${BUILD_DIR}/drivers/linux/pcie" \
            all \
            kernelver="${KERNEL_RELEASE}" \
            KERNEL_DIR="/lib/modules/${KERNEL_RELEASE}/build" \
            -j"${BUILD_JOBS}"

        BUILT_KO=""
        for _ko_cand in \
            "${BUILD_DIR}/drivers/linux/pcie/${KMOD_NAME}.ko" \
            "${BUILD_DIR}/drivers/linux/pcie/build/release/"*"/${KMOD_NAME}.ko"; do
            if [[ -f "$_ko_cand" && ! -L "$_ko_cand" ]]; then
                BUILT_KO="$_ko_cand"
                break
            fi
        done
        [[ -n "$BUILT_KO" ]] || log_fatal "Kernel module build finished without producing ${KMOD_NAME}.ko"
        log_ok "Compiled kernel module: ${BUILT_KO}"

        _HAILO_TMP_PKG="$(mktemp -d)"
        chmod 0755 "$_HAILO_TMP_PKG"
        install -d -m 0755 -o root -g root \
            "${_HAILO_TMP_PKG}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc" \
            "${_HAILO_TMP_PKG}/lib/firmware/hailo" \
            "${_HAILO_TMP_PKG}/etc/udev/rules.d" \
            "${_HAILO_TMP_PKG}/usr/local"

        install -m 0644 -o root -g root "$BUILT_KO" \
            "${_HAILO_TMP_PKG}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"

        UDEV_SRC="${BUILD_DIR}/drivers/linux/pcie/${UDEV_RULE_NAME}"
        if [[ -f "$UDEV_SRC" && ! -L "$UDEV_SRC" ]]; then
            install -m 0644 -o root -g root "$UDEV_SRC" "${_HAILO_TMP_PKG}/etc/udev/rules.d/${UDEV_RULE_NAME}"
        else
            rvdk_atomic_write "${_HAILO_TMP_PKG}/etc/udev/rules.d/${UDEV_RULE_NAME}" 0644 <<'EOF'
SUBSYSTEM=="hailo_chardev", MODE="0666"
EOF
        fi

        if [[ -n "$FW_BASENAME" && -n "$FW_URL" ]]; then
            rvdk_prog 52 "Hailo ${HAILO_VERSION}: fetching ${FW_BASENAME} firmware..."
            FW_CACHE_DIR="${RVDK_CACHE_DIR:-/var/cache/rvdk}/hailo"
            mkdir -p "$FW_CACHE_DIR"
            FW_CACHED="${FW_CACHE_DIR}/${HAILO_FAMILY}_fw.${HAILO_VERSION}.bin"
            NEED_FW_DL="true"
            if [[ -f "$FW_CACHED" ]]; then
                if [[ -n "$FW_SHA256" ]]; then
                    [[ "$(rvdk_sha256_file "$FW_CACHED")" == "$FW_SHA256" ]] && NEED_FW_DL="false"
                else
                    NEED_FW_DL="false"
                fi
            fi
            if [[ "$NEED_FW_DL" == "true" ]]; then
                _fw_tmp="$(mktemp "${TMPDIR:-/tmp}/rvdk-hailo-fw.XXXXXX")"
                _hailo_curl "$FW_URL" -fL --retry 3 -o "$_fw_tmp"
                if [[ -n "$FW_SHA256" ]]; then
                    _fw_actual="$(rvdk_sha256_file "$_fw_tmp")"
                    if [[ "$_fw_actual" != "$FW_SHA256" ]]; then
                        rm -f "$_fw_tmp"
                        log_fatal "SHA-256 MISMATCH for ${FW_URL}: expected ${FW_SHA256}, got ${_fw_actual}."
                    fi
                    log_ok "Verified ${FW_BASENAME} SHA-256: ${_fw_actual:0:16}..."
                fi
                mv -f "$_fw_tmp" "$FW_CACHED"
                chmod 0644 "$FW_CACHED"
            fi
            install -m 0644 -o root -g root "$FW_CACHED" "${_HAILO_TMP_PKG}/lib/firmware/hailo/${FW_BASENAME}"
        fi

        rvdk_prog 58 "Hailo ${HAILO_VERSION}: cloning hailo-ai/hailort v${HAILO_VERSION} as ${BUILD_USER}..."
        _hailo_run_build git clone --depth 1 --branch "v${HAILO_VERSION}" https://github.com/hailo-ai/hailort.git "${BUILD_DIR}/hailort" -q

        rvdk_prog 64 "Hailo ${HAILO_VERSION}: configuring HailoRT CMake (${TARGET_SLUG})..."
        _hailo_run_build cmake -S "${BUILD_DIR}/hailort" -B "${BUILD_DIR}/hailort-build" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX=/usr/local \
            -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
            -DHAILO_BUILD_EXAMPLES=OFF \
            -DHAILO_BUILD_UT=OFF \
            -DHAILO_BUILD_GSTREAMER=OFF \
            -DHAILO_BUILD_SERVICE=OFF \
            -DHAILO_BUILD_DOC=OFF \
            -DHAILO_COMPILE_WARNING_AS_ERROR=OFF \
            -DCMAKE_C_FLAGS="${OPT_FLAGS}" \
            -DCMAKE_CXX_FLAGS="${OPT_FLAGS}"

        rvdk_prog 72 "Hailo ${HAILO_VERSION}: compiling libhailort & hailortcli (${BUILD_JOBS} jobs)..."
        _hailo_run_build cmake --build "${BUILD_DIR}/hailort-build" --parallel "${BUILD_JOBS}"

        rvdk_prog 80 "Hailo ${HAILO_VERSION}: staging HailoRT artifacts..."
        DESTDIR="${_HAILO_TMP_PKG}" cmake --install "${BUILD_DIR}/hailort-build"
        [[ -x "${_HAILO_TMP_PKG}/usr/local/bin/hailortcli" ]] || log_fatal "HailoRT install failed to produce /usr/local/bin/hailortcli"

        DRIVERS_COMMIT="$(_hailo_run_build git -C "${BUILD_DIR}/drivers" rev-parse --short=7 HEAD)"
        HAILORT_COMMIT="$(_hailo_run_build git -C "${BUILD_DIR}/hailort" rev-parse --short=7 HEAD)"
        BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        rvdk_kv_write "${_HAILO_TMP_PKG}/BUILD_INFO.env" 0644 "Managed by RVDK (mods/hailo/forge.sh)" \
            "HAILO_VERSION=${HAILO_VERSION}" \
            "HAILO_FAMILY=${HAILO_FAMILY}" \
            "HAILO_KMOD=${KMOD_NAME}" \
            "TARGET_SLUG=${TARGET_SLUG}" \
            "KERNEL_RELEASE=${KERNEL_RELEASE}" \
            "CATALOG_SLUG=${CATALOG_SLUG}" \
            "DRIVERS_COMMIT=${DRIVERS_COMMIT}" \
            "HAILORT_COMMIT=${HAILORT_COMMIT}" \
            "OPT_FLAGS=${OPT_FLAGS}" \
            "BUILT_AT=${BUILD_DATE}"

        rvdk_prog 84 "Hailo ${HAILO_VERSION}: packaging RVDK catalog bundle (${BUNDLE_NAME})..."
        tar -I 'zstd -9 -T0' -cf "$LOCAL_BUNDLE" -C "$_HAILO_TMP_PKG" .
        rm -rf "$_HAILO_TMP_PKG"
        _HAILO_TMP_PKG=""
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
        _HAILO_BUILD_ACTIVE="false"
    fi

    rvdk_prog 88 "Hailo ${HAILO_VERSION}: installing driver, firmware & HailoRT from verified bundle..."
    _HAILO_TMP_EXTRACT="$(mktemp -d)"
    tar --no-same-owner --no-same-permissions -I zstd -xf "$LOCAL_BUNDLE" -C "$_HAILO_TMP_EXTRACT"
    _hailo_validate_extracted_symlinks "$_HAILO_TMP_EXTRACT"

    EXTRACT_KO="${_HAILO_TMP_EXTRACT}/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"
    EXTRACT_CLI="${_HAILO_TMP_EXTRACT}/usr/local/bin/hailortcli"
    [[ -f "$EXTRACT_KO" && ! -L "$EXTRACT_KO" ]] || log_fatal "Invalid Hailo bundle ${LOCAL_BUNDLE}: missing kernel module for ${KERNEL_RELEASE} (${KMOD_NAME}.ko)."
    [[ -f "$EXTRACT_CLI" && ! -L "$EXTRACT_CLI" ]] || log_fatal "Invalid Hailo bundle ${LOCAL_BUNDLE}: missing usr/local/bin/hailortcli."

    install -d -m 0755 \
        "/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc" \
        /lib/firmware/hailo \
        /etc/udev/rules.d \
        /etc/ld.so.conf.d \
        /etc/modules-load.d \
        /usr/local/bin \
        /usr/local/lib \
        /usr/local/include

    install -m 0644 -o root -g root "$EXTRACT_KO" \
        "/lib/modules/${KERNEL_RELEASE}/kernel/drivers/misc/${KMOD_NAME}.ko"

    if [[ -d "${_HAILO_TMP_EXTRACT}/lib/firmware/hailo" ]]; then
        for _fw_f in "${_HAILO_TMP_EXTRACT}/lib/firmware/hailo/"*; do
            [[ -f "$_fw_f" && ! -L "$_fw_f" ]] || continue
            install -m 0644 -o root -g root "$_fw_f" "/lib/firmware/hailo/$(basename "$_fw_f")"
        done
    fi

    if [[ -f "${_HAILO_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" && ! -L "${_HAILO_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" ]]; then
        install -m 0644 -o root -g root "${_HAILO_TMP_EXTRACT}/etc/udev/rules.d/${UDEV_RULE_NAME}" "/etc/udev/rules.d/${UDEV_RULE_NAME}"
    else
        rvdk_atomic_write "/etc/udev/rules.d/${UDEV_RULE_NAME}" 0644 <<'EOF'
SUBSYSTEM=="hailo_chardev", MODE="0666"
EOF
    fi

    install -m 0755 -o root -g root "$EXTRACT_CLI" /usr/local/bin/hailortcli
    if [[ -d /usr/bin ]]; then
        ln -sf /usr/local/bin/hailortcli /usr/bin/hailortcli 2>/dev/null || true
    fi

    if [[ -d "${_HAILO_TMP_EXTRACT}/usr/local/lib" ]]; then
        cp -a "${_HAILO_TMP_EXTRACT}/usr/local/lib/." /usr/local/lib/
        chown -R root:root /usr/local/lib/libhailort* 2>/dev/null || true
    fi
    if [[ -d "${_HAILO_TMP_EXTRACT}/usr/local/include/hailo" ]]; then
        rm -rf /usr/local/include/hailo
        cp -a "${_HAILO_TMP_EXTRACT}/usr/local/include/hailo" /usr/local/include/hailo
        chown -R root:root /usr/local/include/hailo 2>/dev/null || true
    fi

    printf '/usr/local/lib\n' | rvdk_atomic_write /etc/ld.so.conf.d/rvdk-hailo.conf 0644
    printf '%s\n' "$KMOD_NAME" | rvdk_atomic_write /etc/modules-load.d/rvdk-hailo.conf 0644

    ldconfig
    depmod -a "$KERNEL_RELEASE"
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm trigger --subsystem-match=hailo_chardev 2>/dev/null || true
    fi

    rvdk_kv_write "$INSTALLED_STAMP" 0644 "Managed by RVDK (mods/hailo/forge.sh)" \
        "HAILO_STAMP_VERSION=${HAILO_VERSION}" \
        "HAILO_STAMP_FAMILY=${HAILO_FAMILY}" \
        "HAILO_STAMP_TARGET=${TARGET_SLUG}" \
        "HAILO_STAMP_KERNEL=${KERNEL_RELEASE}" \
        "HAILO_STAMP_KMOD=${KMOD_NAME}"

    rm -rf "$_HAILO_TMP_EXTRACT"
    _HAILO_TMP_EXTRACT=""
    ARTIFACTS_CHANGED="true"
    log_ok "Installed Hailo ${HAILO_VERSION} (${HAILO_FAMILY}, ${CATALOG_SLUG}) -> ${KMOD_NAME}.ko + /usr/local/bin/hailortcli"
fi

# 3. Runtime Kernel Module Activation & Operational Verification
rvdk_prog 94 "Hailo ${HAILO_VERSION}: verifying kernel driver & NPU readiness..."
if [[ "$HAILO_SEATED" != "true" ]]; then
    log_skip "No Hailo PCIe device (0x1e60) seated; skipping live modprobe & hailortcli identify"
elif _hailo_kmod_blacklisted "$KMOD_NAME"; then
    log_skip "Kernel module '${KMOD_NAME}' is explicitly blacklisted under /etc/modprobe.d/; skipping live load"
else
    if [[ "$ARTIFACTS_CHANGED" == "true" ]] && _hailo_kmod_loaded "$KMOD_NAME"; then
        modprobe -r "$KMOD_NAME" 2>/dev/null || true
    fi
    if _hailo_kmod_loaded "$KMOD_NAME"; then
        log_skip "Kernel module '${KMOD_NAME}' already loaded"
    else
        modprobe "$KMOD_NAME"
        log_ok "Loaded kernel module '${KMOD_NAME}'"
    fi

    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 2>/dev/null || true
    fi

    HAILO_DEV=""
    for _try in 1 2 3 4 5 6 7 8 9 10; do
        for _cand in /dev/hailo* /dev/h1x-*; do
            if [[ -c "$_cand" ]]; then
                HAILO_DEV="$_cand"
                break
            fi
        done
        [[ -n "$HAILO_DEV" ]] && break
        sleep 0.5
    done
    [[ -n "$HAILO_DEV" ]] || log_fatal "Hailo kernel module '${KMOD_NAME}' loaded, but no /dev/hailo* or /dev/h1x-* character device appeared."

    IDENTIFY_OUT=""
    if ! IDENTIFY_OUT="$(/usr/local/bin/hailortcli fw-control identify 2>&1)"; then
        log_fatal "hailortcli fw-control identify failed on ${HAILO_DEV}: ${IDENTIFY_OUT}"
    fi
    FW_VER_LINE="$(awk -F: '/Firmware Version/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<< "$IDENTIFY_OUT" || true)"
    ARCH_LINE="$(awk -F: '/Device Architecture/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<< "$IDENTIFY_OUT" || true)"
    if [[ "$ARTIFACTS_CHANGED" == "false" ]]; then
        log_skip "Hailo NPU operational (${HAILO_DEV}, arch=${ARCH_LINE:-unknown}, fw=${FW_VER_LINE:-unknown})"
    else
        log_ok "Hailo NPU operational (${HAILO_DEV}, arch=${ARCH_LINE:-unknown}, fw=${FW_VER_LINE:-unknown})"
    fi
fi

rvdk_prog 100 "Hailo ${HAILO_VERSION} (${HAILO_FAMILY}) converged"
