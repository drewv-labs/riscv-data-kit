#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // Milk-V Jupiter 2 (SpacemiT K3) USB-C Fastboot Ubuntu 26.04 Flasher
# Path: riscv-data-kit/src/boards/milkv/jupiter2/flash-ufs.sh
#
# Flashes official SpacemiT K3 Ubuntu 26.04 UEFI bundle (.tar.gz) onto Milk-V
# Jupiter 2 onboard SPI NOR (BootROM SPL, ESOS, OpenSBI, EDK2 UEFI) and onboard
# UFS / attached block storage over USB-C FDL/fastboot:
#   • Fail-closed SHA-256 verification on cached/downloaded upstream bundle
#   • Atomic cached staging with SHA-256 stamp reuse (no redundant extraction)
#   • Optional offline `--ssh-key <path|auto>` pre-seeding into staged
#     `writable.ext4` (debugfs) + `cidata.vfat` expiry clear before fastboot push
#   • Executes verified SpacemiT K3 BootROM -> RAM `u-boot.itb` -> SPI NOR MTD
#     (`partition_4M.json`) -> UFS/NVMe GPT (`partition_universal.json`) sequence
# ==============================================================================

if [[ -n "${ZSH_VERSION:-}" ]]; then
    case "${0:-}" in
        zsh|-zsh|*/zsh|*/-zsh|zsh[0-9]*|*/zsh[0-9]*) ;;
        *)
            if [[ -f "${0:-}" ]]; then
                exec bash "$0" "$@"
            fi
            ;;
    esac
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash milkv/jupiter2 ufs\n" >&2
    exit 1
fi
set -Eeuo pipefail

if [[ -z "${BASH_SOURCE[0]:-}" || ! -f "${BASH_SOURCE[0]}" ]]; then
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash milkv/jupiter2 ufs\n" >&2
    exit 1
fi

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:JUPITER2-FASTBOOT]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1" >&2; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_resolve_caller() {
            REAL_USER="${SUDO_USER:-$(id -un 2>/dev/null || echo root)}"
            REAL_HOME="${HOME:-/root}"
            export REAL_USER REAL_HOME
        }
        rvdk_sha256_file() {
            if command -v sha256sum >/dev/null 2>&1; then
                sha256sum "$1" | awk '{print tolower($1)}'
            else
                shasum -a 256 "$1" | awk '{print tolower($1)}'
            fi
        }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _own="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_own" ]] && chown "$_own" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
    fi
fi

# Source flash.sh helpers (SSH pubkey resolver, offline debugfs seeder, CIDATA unexpire)
if [[ -z "${_RVDK_FLASH_SH_LOADED:-}" && -f "${_REPO_ROOT}/lib/flash.sh" ]]; then
    # shellcheck source=src/lib/flash.sh
    source "${_REPO_ROOT}/lib/flash.sh"
fi

rvdk_log_init "RVDK:JUPITER2-FASTBOOT"

if [[ "$(uname -s)" == "Darwin" ]]; then
    for _hb_dir in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin; do
        if [[ -d "$_hb_dir" && ":${PATH}:" != *":${_hb_dir}:"* ]]; then
            PATH="${PATH}:${_hb_dir}"
        fi
    done
    unset _hb_dir
    export PATH
fi

_FB_PART_FILE=""
_FB_EXTRACT_TMP=""
_FB_WORK_COPY=""

_jupiter2_fb_cleanup() {
    if [[ -n "${_FB_PART_FILE:-}" && -f "${_FB_PART_FILE}" ]]; then
        rm -f "${_FB_PART_FILE}" 2>/dev/null || true
        _FB_PART_FILE=""
    fi
    if [[ -n "${_FB_EXTRACT_TMP:-}" && -d "${_FB_EXTRACT_TMP}" ]]; then
        rm -rf "${_FB_EXTRACT_TMP}" 2>/dev/null || true
        _FB_EXTRACT_TMP=""
    fi
    if [[ -n "${_FB_WORK_COPY:-}" && -d "${_FB_WORK_COPY}" ]]; then
        rm -rf "${_FB_WORK_COPY}" 2>/dev/null || true
        _FB_WORK_COPY=""
    fi
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        if typeset -f _rvdk_cleanup_tmpfiles >/dev/null 2>&1; then
            _rvdk_cleanup_tmpfiles || true
        fi
    fi
}

_jupiter2_register_cleanup() {
    if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
        rvdk_register_cleanup _jupiter2_fb_cleanup
    elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
        trap '_jupiter2_fb_cleanup' EXIT
        trap '_jupiter2_fb_cleanup; trap - EXIT INT; kill -INT $$' INT
        trap '_jupiter2_fb_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
    fi
}

usage() {
    cat <<'EOF'
Usage:
  rvdk flash milkv/jupiter2 ufs [options]
  bash src/boards/milkv/jupiter2/flash-ufs.sh [options]

Flashes the official SpacemiT K3 Ubuntu 26.04 UEFI bundle (.tar.gz) onto
Milk-V Jupiter 2 onboard SPI NOR (FSBL, ESOS, OpenSBI, EDK2 UEFI) and onboard
UFS / block storage over USB-C FDL/fastboot.

Options:
  -i, --image <path>           Local fastboot .tar.zst/.tar.gz archive or unpacked firmware directory
      --sha256 <hex64>         Expected SHA-256 digest for custom or remote archive
      --allow-remote-sha256    Trust same-origin .sha256 sidecar when unpinned
      --insecure-skip-sha256   Bypass mandatory SHA-256 verification (NOT recommended)
      --ssh-key <path|auto>    Pre-seed OpenSSH pubkey offline into staged writable.ext4 before flashing
      --ssh-user <name>        Target account for --ssh-key pre-seeding (default: ubuntu / UID 1000)
      --nor-only               Flash SPI NOR firmware partitions only (skip UFS/block GPT & rootfs)
      --blk-only               Flash UFS/block GPT & rootfs only (skip SPI NOR MTD firmware)
      --skip-ec                Skip optional Embedded Controller (ec.bin) firmware update
      --transport <mode>       Fastboot transport: auto | libusb | cli (default: libusb on macOS, cli on Linux)
  -n, --dry-run                Validate manifest, host tools, and flash plan without USB writes
      --force                  Accepted for CLI parity
  -y, --yes                    Skip interactive confirmation prompt
  -h, --help                   Show this help message

Hardware Entry (USB-C FDL / Download Mode):
  1. Unplug PWR USB-C to power off the Milk-V Jupiter 2 completely.
  2. Connect a USB-C data cable from this workstation to the inner USB-C port
     labeled OTG on Jupiter 2.
  3. Hold the middle FDL (Download) button, plug PWR USB-C back in (green
     START LED turns on), then release FDL.
  4. On macOS, click Allow on the USB accessory popup. Then run:
     `rvdk flash jupiter2 ufs --ssh-key auto` (RVDK automatically activates
     USB configuration 1 on SpacemiT 0x361c:0x1001 for macOS fastboot).
EOF
}

_jupiter2_macos_activate_usb() {
    [[ "$(uname -s)" == "Darwin" ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - <<'PY' 2>/dev/null || true
import ctypes, os, sys

lib_path = None
for cand in (
    "/opt/homebrew/lib/libusb-1.0.dylib",
    "/usr/local/lib/libusb-1.0.dylib",
):
    if os.path.isfile(cand):
        lib_path = cand
        break
if not lib_path:
    sys.exit(2)

lib = ctypes.CDLL(lib_path)
lib.libusb_init.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
lib.libusb_get_device_list.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))]
lib.libusb_get_device_list.restype = ctypes.c_ssize_t
lib.libusb_get_device_descriptor.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
lib.libusb_open.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
lib.libusb_get_configuration.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
lib.libusb_set_configuration.argtypes = [ctypes.c_void_p, ctypes.c_int]
lib.libusb_close.argtypes = [ctypes.c_void_p]
lib.libusb_free_device_list.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_int]
lib.libusb_exit.argtypes = [ctypes.c_void_p]

class DevDesc(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8), ("bDescriptorType", ctypes.c_uint8),
        ("bcdUSB", ctypes.c_uint16), ("bDeviceClass", ctypes.c_uint8),
        ("bDeviceSubClass", ctypes.c_uint8), ("bDeviceProtocol", ctypes.c_uint8),
        ("bMaxPacketSize0", ctypes.c_uint8), ("idVendor", ctypes.c_uint16),
        ("idProduct", ctypes.c_uint16), ("bcdDevice", ctypes.c_uint16),
        ("iManufacturer", ctypes.c_uint8), ("iProduct", ctypes.c_uint8),
        ("iSerialNumber", ctypes.c_uint8), ("bNumConfigurations", ctypes.c_uint8),
    ]

ctx = ctypes.c_void_p()
if lib.libusb_init(ctypes.byref(ctx)) != 0:
    sys.exit(0)
devs = ctypes.POINTER(ctypes.c_void_p)()
cnt = lib.libusb_get_device_list(ctx, ctypes.byref(devs))
activated = 0
try:
    for i in range(max(cnt, 0)):
        dd = DevDesc()
        if lib.libusb_get_device_descriptor(devs[i], ctypes.byref(dd)) == 0 and dd.idVendor == 0x361C:
            h = ctypes.c_void_p()
            if lib.libusb_open(devs[i], ctypes.byref(h)) == 0:
                try:
                    cfg = ctypes.c_int(-1)
                    if lib.libusb_get_configuration(h, ctypes.byref(cfg)) == 0 and cfg.value == 0:
                        if lib.libusb_set_configuration(h, 1) == 0:
                            activated += 1
                finally:
                    lib.libusb_close(h)
finally:
    if cnt >= 0:
        lib.libusb_free_device_list(devs, 1)
    lib.libusb_exit(ctx)
if activated > 0:
    print(f"activated={activated}")
PY
}

_jupiter2_fb_devices() {
    local fb_bin="$1"
    if [[ "${EUID:-$(id -u)}" -eq 0 || "$(uname -s)" == "Darwin" ]]; then
        "$fb_bin" devices 2>/dev/null || true
    else
        sudo "$fb_bin" devices 2>/dev/null || true
    fi
}

_jupiter2_wait_fb_ready() {
    local fb_bin="$1"
    local timeout_sec="${2:-15}"
    local elapsed=0
    local fb_devs=""
    local act_out=""
    while (( elapsed <= timeout_sec * 2 )); do
        act_out="$(_jupiter2_macos_activate_usb)"
        if [[ -n "$act_out" ]]; then
            sleep 0.4
        fi
        fb_devs="$(_jupiter2_fb_devices "$fb_bin")"
        if [[ -n "$fb_devs" ]]; then
            printf '%s\n' "$fb_devs"
            return 0
        fi
        sleep 0.5
        elapsed=$(( elapsed + 1 ))
    done
    return 1
}

_jupiter2_run_fb() {
    local fb_bin="$1"
    local retry="$2"
    local skip_fail="$3"
    shift 3
    local attempt=1 rc=0
    while (( attempt <= retry )); do
        rc=0
        if [[ "${EUID:-$(id -u)}" -eq 0 || "$(uname -s)" == "Darwin" ]]; then
            "$fb_bin" "$@" || rc=$?
        else
            sudo "$fb_bin" "$@" || rc=$?
        fi
        if (( rc == 0 )); then
            return 0
        fi
        if (( attempt < retry )); then
            log_warn "fastboot $* failed (attempt ${attempt}/${retry}); retrying..."
            _jupiter2_macos_activate_usb >/dev/null || true
            sleep 1
        fi
        attempt=$(( attempt + 1 ))
    done
    if [[ "$skip_fail" == "true" ]]; then
        log_warn "Optional fastboot step failed after ${retry} attempt(s): $*"
        return 1
    fi
    log_fatal "fastboot command failed after ${retry} attempt(s): $*"
}

_jupiter2_getvar() {
    local fb_bin="$1"
    local var_name="$2"
    local out=""
    if [[ "${EUID:-$(id -u)}" -eq 0 || "$(uname -s)" == "Darwin" ]]; then
        out="$("$fb_bin" getvar "$var_name" 2>&1 || true)"
    else
        out="$(sudo "$fb_bin" getvar "$var_name" 2>&1 || true)"
    fi
    awk -v k="${var_name}:" 'index($0, k) == 1 { sub("^[^:]*:[[:space:]]*", ""); print; exit }' <<< "$out"
}

_jupiter2_resolve_part_json() {
    local stage_dir="$1"
    local size_str="$2"
    if [[ -f "${stage_dir}/partition_${size_str}.json" ]]; then
        printf '%s\n' "${stage_dir}/partition_${size_str}.json"
        return 0
    fi
    if [[ "$size_str" =~ ^([0-9]+)M$ ]]; then
        local sz_mb="${BASH_REMATCH[1]}"
        while (( sz_mb >= 1 )); do
            if [[ -f "${stage_dir}/partition_${sz_mb}M.json" ]]; then
                printf '%s\n' "${stage_dir}/partition_${sz_mb}M.json"
                return 0
            fi
            sz_mb=$(( sz_mb / 2 ))
        done
    fi
    return 1
}

_jupiter2_flash_part_table() {
    local fb_bin="$1"
    local stage_dir="$2"
    local var_name="$3"
    local phase_label="$4"

    local size_val=""
    size_val="$(_jupiter2_getvar "$fb_bin" "$var_name")"
    if [[ -z "$size_val" || "${size_val,,}" == "null" ]]; then
        log_warn "Target reported ${var_name}='${size_val:-<empty>}'; skipping ${phase_label} phase."
        return 0
    fi

    local part_json=""
    if ! part_json="$(_jupiter2_resolve_part_json "$stage_dir" "$size_val")"; then
        log_fatal "No matching partition table found in ${stage_dir} for ${var_name}='${size_val}'."
    fi

    log_info "Flashing ${phase_label} (${var_name}=${size_val} -> $(basename "$part_json"))..."

    local parsed_parts=""
    parsed_parts="$(python3 - "$part_json" "$stage_dir" <<'PY'
import json, os, sys

part_json, stage_dir = sys.argv[1], sys.argv[2]
with open(part_json, "r", encoding="utf-8") as fh:
    doc = json.load(fh)

fmt = str(doc.get("format") or "").strip()
print(f"FORMAT|{fmt}")
for p in doc.get("partitions") or []:
    name = str(p.get("name") or "").strip()
    img = str(p.get("image") or "").strip()
    if not name or not img:
        continue
    cand1 = os.path.join(stage_dir, img)
    cand2 = os.path.join(stage_dir, os.path.basename(img))
    resolved = cand1 if os.path.isfile(cand1) else cand2
    print(f"PART|{name}|{resolved}")
PY
)"

    local fmt="" line kind pname pfile
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        IFS='|' read -r kind pname pfile <<< "$line"
        if [[ "$kind" == "FORMAT" ]]; then
            fmt="$pname"
            [[ -n "$fmt" ]] || log_fatal "Missing 'format' field in ${part_json}."
            _jupiter2_run_fb "$fb_bin" 3 "false" flash "$fmt" "$part_json"
        elif [[ "$kind" == "PART" ]]; then
            [[ -f "$pfile" ]] || log_fatal "Missing partition payload for '${pname}': ${pfile}"
            log_info "  -> fastboot flash ${pname} ($(basename "$pfile"))"
            _jupiter2_run_fb "$fb_bin" 3 "false" flash "$pname" "$pfile"
        fi
    done <<< "$parsed_parts"

    log_ok "Completed ${phase_label} flash (${var_name}=${size_val})"
}

_jupiter2_seed_staged_ssh() {
    local work_dir="$1"
    local ssh_key_file="$2"
    local ssh_user_hint="$3"
    local os_type="$4"

    local ext4_img="${work_dir}/writable.ext4"
    [[ -f "$ext4_img" ]] || log_fatal "Staged bundle is missing writable.ext4; cannot pre-seed --ssh-key."

    local debugfs_bin=""
    if [[ "$os_type" == "Darwin" ]]; then
        local e2fs_dir=""
        if typeset -f _rvdk_find_macos_e2fs_dir >/dev/null 2>&1; then
            e2fs_dir="$(_rvdk_find_macos_e2fs_dir || true)"
        fi
        [[ -n "$e2fs_dir" && -x "${e2fs_dir}/debugfs" ]] && debugfs_bin="${e2fs_dir}/debugfs"
        [[ -z "$debugfs_bin" ]] && debugfs_bin="$(command -v debugfs || true)"
        [[ -x "$debugfs_bin" ]] || log_fatal "macOS requires Homebrew e2fsprogs (debugfs) for --ssh-key pre-seeding. Run: brew install e2fsprogs"
    else
        debugfs_bin="$(command -v debugfs || echo /sbin/debugfs)"
        [[ -x "$debugfs_bin" ]] || log_fatal "Linux requires e2fsprogs (debugfs) for --ssh-key pre-seeding. Run: sudo apt-get install e2fsprogs"
    fi

    if typeset -f _rvdk_seed_ext4_ssh_access >/dev/null 2>&1; then
        _rvdk_seed_ext4_ssh_access "$debugfs_bin" "$ext4_img" "$ssh_key_file" "$ssh_user_hint" \
            || log_warn "Offline --ssh-key pre-seeding on writable.ext4 reported warnings."
    fi

    local cidata_img="${work_dir}/cidata.vfat"
    if [[ -f "$cidata_img" ]] && command -v mcopy >/dev/null 2>&1 && typeset -f _rvdk_patch_cloud_init_userdata_expire >/dev/null 2>&1; then
        local tmp_in tmp_out patch_rc=0
        tmp_in="$(mktemp "${TMPDIR:-/tmp}/rvdk_jupiter2_ud_in.XXXXXX")"
        tmp_out="$(mktemp "${TMPDIR:-/tmp}/rvdk_jupiter2_ud_out.XXXXXX")"
        _RVDK_TMPFILES+=("$tmp_in" "$tmp_out")
        if mcopy -i "$cidata_img" ::/user-data - > "$tmp_in" 2>/dev/null && [[ -s "$tmp_in" ]]; then
            _rvdk_patch_cloud_init_userdata_expire "$tmp_in" "$tmp_out" || patch_rc=$?
            if (( patch_rc == 0 )) && [[ -s "$tmp_out" ]]; then
                if mcopy -n -o -i "$cidata_img" "$tmp_out" ::/user-data </dev/null >/dev/null 2>&1; then
                    log_ok "Cleared CIDATA chpasswd forced-expiry (cidata.vfat:/user-data)"
                fi
            fi
        fi
        rm -f "$tmp_in" "$tmp_out"
    elif [[ -f "$cidata_img" ]]; then
        log_info "Note: install mtools ('brew install mtools' / 'apt install mtools') to also clear cidata.vfat chpasswd expiry offline; SSH pubkey login still succeeds immediately."
    fi
}

main() {
    local image_path=""
    local cli_sha256=""
    local allow_remote_sha256="false"
    local skip_sha256="false"
    local cli_ssh_key="${RVDK_FLASH_SSH_KEY:-}"
    local cli_ssh_user="${RVDK_FLASH_SSH_USER:-}"
    local nor_only="false"
    local blk_only="false"
    local skip_ec="false"
    local transport="${RVDK_JUPITER2_FASTBOOT_TRANSPORT:-auto}"
    local dry_run="false"
    local skip_confirm="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--image)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; image_path="$2"; shift 2 ;;
            --sha256)                [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_sha256="$2"; shift 2 ;;
            --allow-remote-sha256)   allow_remote_sha256="true"; shift ;;
            --insecure-skip-sha256)  skip_sha256="true"; shift ;;
            --ssh-key)               [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_key="$2"; shift 2 ;;
            --ssh-key=*)             cli_ssh_key="${1#*=}"; [[ -z "$cli_ssh_key" ]] && log_fatal "Option '--ssh-key=' requires an argument."; shift ;;
            --ssh-user)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_user="$2"; shift 2 ;;
            --ssh-user=*)            cli_ssh_user="${1#*=}"; [[ -z "$cli_ssh_user" ]] && log_fatal "Option '--ssh-user=' requires an argument."; shift ;;
            --nor-only)              nor_only="true"; shift ;;
            --blk-only)              blk_only="true"; shift ;;
            --skip-ec)               skip_ec="true"; shift ;;
            --transport)             [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; transport="$2"; shift 2 ;;
            --transport=*)           transport="${1#*=}"; [[ -z "$transport" ]] && log_fatal "Option '--transport=' requires an argument."; shift ;;
            -n|--dry-run)            dry_run="true"; shift ;;
            --force)                 shift ;;
            -y|--yes)                skip_confirm="true"; shift ;;
            -h|--help)               usage; return 0 ;;
            *)                       log_fatal "Unknown argument: $1 (try --help)" ;;
        esac
    done

    case "$transport" in
        auto|libusb|cli) ;;
        *) log_fatal "Invalid --transport '${transport}' (expected auto, libusb, or cli)." ;;
    esac

    if [[ "$nor_only" == "true" && "$blk_only" == "true" ]]; then
        log_fatal "Cannot combine --nor-only with --blk-only."
    fi

    if [[ -n "$cli_ssh_user" && ! "$cli_ssh_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        log_fatal "Invalid --ssh-user '${cli_ssh_user}' (expected POSIX username)."
    fi

    rvdk_resolve_caller
    local os_type
    os_type="$(uname -s)"

    local manifest_path="${_SCRIPT_DIR}/media.json"
    [[ -f "$manifest_path" ]] || log_fatal "Missing board manifest: ${manifest_path}"

    local parsed_spec=""
    parsed_spec="$(python3 - "$manifest_path" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = json.load(fh)
m = (doc.get("media") or {}).get("ufs") or {}
print(doc.get("name", "Milk-V Jupiter 2 (K3)"))
print(m.get("image", ""))
print(m.get("url", ""))
print(m.get("sha256", ""))
print(m.get("fallback_url", ""))
print(m.get("fallback_sha256", ""))
print("---NOTES---")
print("\n".join(m.get("post_flash_notes") or []))
PY
)"

    local board_name default_img manifest_url manifest_sha fallback_url fallback_sha
    {
        IFS= read -r board_name
        IFS= read -r default_img
        IFS= read -r manifest_url
        IFS= read -r manifest_sha
        IFS= read -r fallback_url
        IFS= read -r fallback_sha
    } <<< "$parsed_spec"
    local post_notes="${parsed_spec#*---NOTES---}"
    post_notes="${post_notes#$'\n'}"

    local resolved_ssh_key=""
    if [[ -n "$cli_ssh_key" ]]; then
        if typeset -f _rvdk_resolve_ssh_pubkey >/dev/null 2>&1; then
            resolved_ssh_key="$(_rvdk_resolve_ssh_pubkey "$cli_ssh_key" "$REAL_HOME")"
        else
            resolved_ssh_key="${cli_ssh_key/#\~/$REAL_HOME}"
            [[ -f "$resolved_ssh_key" && -r "$resolved_ssh_key" ]] || log_fatal "SSH key not readable: ${resolved_ssh_key}"
        fi
        log_info "SSH Key Pre-Seed   : ${resolved_ssh_key}${cli_ssh_user:+ (user=${cli_ssh_user})}"
    fi

    local cache_dir="${RVDK_CACHE_DIR:-}"
    if [[ -z "$cache_dir" ]]; then
        if [[ "${EUID:-$(id -u)}" -eq 0 ]] || [[ -d /var/cache/rvdk && -w /var/cache/rvdk ]]; then
            cache_dir="/var/cache/rvdk"
        elif [[ "$os_type" == "Darwin" ]]; then
            cache_dir="${REAL_HOME}/Library/Caches/rvdk"
        else
            cache_dir="${XDG_CACHE_HOME:-${REAL_HOME}/.cache}/rvdk"
        fi
    fi

    local k3_py="${_SCRIPT_DIR}/k3_fastboot.py"
    local active_transport="$transport"
    if [[ "$active_transport" == "auto" ]]; then
        if [[ "$os_type" == "Darwin" && -f "$k3_py" ]]; then
            active_transport="libusb"
        else
            active_transport="cli"
        fi
    fi

    local fb_bin=""
    fb_bin="$(command -v fastboot || true)"

    if [[ "$dry_run" == "true" ]]; then
        local plan_src="manifest=${default_img:-<none>}"
        if [[ -n "$image_path" ]]; then
            image_path="${image_path/#\~/$REAL_HOME}"
            [[ -e "$image_path" ]] || log_fatal "Custom image/directory not found: ${image_path}"
            plan_src="custom=${image_path}"
        fi
        local scope="SPI-NOR+UFS/BLK"
        [[ "$nor_only" == "true" ]] && scope="SPI-NOR-only"
        [[ "$blk_only" == "true" ]] && scope="UFS/BLK-only"
        log_ok "[DRY-RUN] Preflight passed for milkv/jupiter2 (ufs | fastboot | ${scope}, transport=${active_transport}, ${plan_src}, fastboot=${fb_bin:-missing}, skip_ec=${skip_ec}${resolved_ssh_key:+, ssh_key=${resolved_ssh_key}}); zero downloads or USB writes performed."
        return 0
    fi

    if [[ "$active_transport" == "libusb" ]]; then
        [[ -f "$k3_py" ]] || log_fatal "Missing persistent libusb fastboot helper: ${k3_py}"
        command -v python3 >/dev/null 2>&1 || log_fatal "Missing 'python3' required for persistent libusb fastboot transport."
    elif [[ -z "$fb_bin" ]]; then
        if [[ "$os_type" == "Darwin" ]]; then
            log_fatal "Missing 'fastboot' CLI required for Milk-V Jupiter 2 USB-C flashing. Run: brew install android-platform-tools"
        else
            log_fatal "Missing 'fastboot' CLI required for Milk-V Jupiter 2 USB-C flashing. Run: sudo apt-get install fastboot"
        fi
    fi

    _jupiter2_register_cleanup

    local stage_dir=""
    if [[ -n "$image_path" ]]; then
        image_path="${image_path/#\~/$REAL_HOME}"
        if [[ -d "$image_path" ]]; then
            stage_dir="$image_path"
            log_info "Using local fastboot directory: ${stage_dir}"
        elif [[ -f "$image_path" ]]; then
            log_info "Using local fastboot archive  : ${image_path}"
            if [[ -n "$cli_sha256" ]]; then
                _rvdk_flash_verify_sha256 "$image_path" "" "" "$cli_sha256" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "false"
            fi
        else
            log_fatal "Custom image/directory not found: ${image_path}"
        fi
    else
        [[ -n "$default_img" ]] || log_fatal "Incomplete 'ufs' fastboot manifest in ${manifest_path}."
        local mirror_url="${RVDK_MIRROR_URL:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
        local primary_url="${manifest_url:-${mirror_url}/${default_img}}"
        mkdir -p "$cache_dir"
        image_path="${cache_dir}/${default_img}"
        local active_url="$primary_url"
        local active_sha="${cli_sha256:-$manifest_sha}"
        if [[ -f "$image_path" ]]; then
            log_ok "Found cached fastboot bundle: ${image_path}"
        else
            log_info "Downloading ${primary_url}..."
            _FB_PART_FILE="${image_path}.part"
            if curl --proto '=https' --tlsv1.2 -fL --retry 3 -C - -o "$_FB_PART_FILE" "$primary_url"; then
                mv -f "$_FB_PART_FILE" "$image_path"
                _FB_PART_FILE=""
                chown "$REAL_USER" "$image_path" 2>/dev/null || true
                log_ok "Cached fastboot bundle: ${image_path}"
            else
                rm -f "$_FB_PART_FILE" 2>/dev/null || true
                _FB_PART_FILE=""
                if [[ -n "$fallback_url" ]]; then
                    log_warn "Primary download failed (${primary_url}); falling back to ${fallback_url}..."
                    local fb_name
                    fb_name="$(basename "${fallback_url%%\?*}")"
                    [[ "$fb_name" == "ubuntu-"* ]] && fb_name="spacemit-k3-${fb_name}"
                    image_path="${cache_dir}/${fb_name}"
                    active_url="$fallback_url"
                    active_sha="${cli_sha256:-$fallback_sha}"
                    if [[ -f "$image_path" ]]; then
                        log_ok "Found cached fallback fastboot bundle: ${image_path}"
                    else
                        _FB_PART_FILE="${image_path}.part"
                        if ! curl --proto '=https' --tlsv1.2 -fL --retry 3 -C - -o "$_FB_PART_FILE" "$fallback_url"; then
                            rm -f "$_FB_PART_FILE" 2>/dev/null || true
                            _FB_PART_FILE=""
                            log_fatal "Failed to download ${primary_url} and fallback ${fallback_url}."
                        fi
                        mv -f "$_FB_PART_FILE" "$image_path"
                        _FB_PART_FILE=""
                        chown "$REAL_USER" "$image_path" 2>/dev/null || true
                        log_ok "Cached fallback fastboot bundle: ${image_path}"
                    fi
                else
                    log_fatal "Failed to download ${primary_url}."
                fi
            fi
        fi
        _rvdk_flash_verify_sha256 "$image_path" "${image_path}.sha256" "${active_url}.sha256" "$active_sha" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "true"
    fi

    if [[ -z "$stage_dir" ]]; then
        mkdir -p "$cache_dir"
        stage_dir="${cache_dir}/jupiter2-ufs-stage"
        local stage_stamp="${cache_dir}/jupiter2-ufs-stage.rvdk-stage.sha256"
        local archive_sha
        archive_sha="$(rvdk_sha256_file "$image_path")"

        local reuse_stage="false"
        if [[ -d "$stage_dir" && -f "$stage_stamp" ]]; then
            local rec_sha=""
            read -r rec_sha _ < "$stage_stamp" || true
            if [[ "$rec_sha" == "$archive_sha" && -f "${stage_dir}/partition_universal.json" && -f "${stage_dir}/u-boot.itb" ]]; then
                reuse_stage="true"
            fi
        fi

        if [[ "$reuse_stage" == "true" ]]; then
            log_ok "Reusing verified extracted fastboot stage: ${stage_dir}"
        else
            log_info "Extracting $(basename "$image_path") into ${stage_dir}..."
            rm -rf "$stage_dir" "$stage_stamp"
            _FB_EXTRACT_TMP="$(mktemp -d "${cache_dir}/.jupiter2-ufs-extract.XXXXXX")"
            case "$image_path" in
                *.tar.zst|*.tzst)
                    command -v zstd >/dev/null 2>&1 || log_fatal "Missing 'zstd' CLI required to extract $(basename "$image_path")."
                    zstd -dc "$image_path" | tar -xf - -C "$_FB_EXTRACT_TMP"
                    ;;
                *.tar.xz|*.txz)
                    tar -xJf "$image_path" -C "$_FB_EXTRACT_TMP"
                    ;;
                *.tar.gz|*.tgz)
                    tar -xzf "$image_path" -C "$_FB_EXTRACT_TMP"
                    ;;
                *.tar)
                    tar -xf "$image_path" -C "$_FB_EXTRACT_TMP"
                    ;;
                *)
                    log_fatal "Unsupported fastboot archive format: $(basename "$image_path") (expected .tar.zst, .tar.gz, .tar.xz, or .tar)."
                    ;;
            esac
            # Handle archives with a single top-level directory wrapper
            local payload_root="$_FB_EXTRACT_TMP"
            if [[ ! -f "${payload_root}/partition_universal.json" ]]; then
                local found_pj=""
                found_pj="$(find "$_FB_EXTRACT_TMP" -maxdepth 2 -type f -name 'partition_universal.json' | head -n1 || true)"
                [[ -n "$found_pj" ]] && payload_root="$(dirname "$found_pj")"
            fi
            [[ -f "${payload_root}/partition_universal.json" ]] \
                || log_fatal "Extracted archive does not contain partition_universal.json."
            mv -f "$payload_root" "$stage_dir"
            rm -rf "$_FB_EXTRACT_TMP" 2>/dev/null || true
            _FB_EXTRACT_TMP=""
            printf '%s %s\n' "$archive_sha" "$(basename "$image_path")" | rvdk_atomic_write "$stage_stamp" 0644
            chown "$REAL_USER" "$stage_stamp" 2>/dev/null || true
            chown -R "$REAL_USER" "$stage_dir" 2>/dev/null || true
            log_ok "Extracted fastboot bundle to ${stage_dir}"
        fi
    fi

    # Verify essential SpacemiT K3 fastboot payloads
    local req_f
    for req_f in u-boot.itb partition_universal.json factory/FSBL.bin; do
        if [[ ! -f "${stage_dir}/${req_f}" && ! -f "${stage_dir}/$(basename "$req_f")" ]]; then
            log_fatal "Missing required SpacemiT K3 fastboot payload '${req_f}' in ${stage_dir}."
        fi
    done

    # If --ssh-key pre-seeding is requested, clone writable.ext4/cidata.vfat into an ephemeral workdir
    # so the verified cached stage stays pristine and immutable.
    local active_stage="$stage_dir"
    if [[ -n "$resolved_ssh_key" && "$nor_only" != "true" ]]; then
        _FB_WORK_COPY="$(mktemp -d "${cache_dir}/.jupiter2-ufs-sshwork.XXXXXX")"
        local item base
        for item in "${stage_dir}"/*; do
            [[ -e "$item" ]] || continue
            base="$(basename "$item")"
            if [[ "$base" == "writable.ext4" || "$base" == "cidata.vfat" ]]; then
                if [[ "$os_type" == "Darwin" ]]; then
                    cp -c "$item" "${_FB_WORK_COPY}/${base}" 2>/dev/null || cp -f "$item" "${_FB_WORK_COPY}/${base}"
                else
                    cp -f "$item" "${_FB_WORK_COPY}/${base}"
                fi
            else
                ln -s "$item" "${_FB_WORK_COPY}/${base}"
            fi
        done
        _jupiter2_seed_staged_ssh "$_FB_WORK_COPY" "$resolved_ssh_key" "$cli_ssh_user" "$os_type"
        active_stage="$_FB_WORK_COPY"
    fi

    # Check fastboot USB-C FDL device visibility
    local fb_devs=""
    if [[ "$active_transport" == "libusb" ]]; then
        # Descriptor-only scan via libusb (zero bulk I/O before confirmation so BootROM DATA0/DATA1 toggle stays synced)
        fb_devs="$(python3 "$k3_py" detect 2>/dev/null || true)"
        if [[ -z "$fb_devs" ]]; then
            log_fatal "No USB-C fastboot device detected via libusb. Unplug PWR USB-C, connect USB-C data cable to the inner OTG port, hold the middle FDL button while plugging PWR USB-C back in, release FDL, and re-run (ensure 'brew install libusb' is installed)."
        fi
        log_info "Detected fastboot device (libusb): $(head -n1 <<< "$fb_devs")"
    else
        fb_devs="$(_jupiter2_wait_fb_ready "$fb_bin" 5 || true)"
        if [[ -z "$fb_devs" ]]; then
            if [[ "$os_type" == "Darwin" ]] && command -v ioreg >/dev/null 2>&1; then
                local ioreg_out=""
                ioreg_out="$(ioreg -p IOUSB -w0 -l 2>/dev/null || true)"
                if [[ "$ioreg_out" == *'"idVendor" = 13852'* ]]; then
                    log_fatal "Detected SpacemiT USB download gadget (0x361c) in macOS IOKit, but fastboot cannot see it because macOS leaves vendor-specific devices unconfigured (active_cfg=0). Install libusb ('brew install libusb') and use '--transport libusb', then re-run."
                fi
            fi
            log_fatal "No USB-C fastboot device detected ('fastboot devices' returned empty). Unplug PWR USB-C, connect USB-C data cable to the inner OTG port, hold the middle FDL button while plugging PWR USB-C back in, release FDL, and re-run."
        fi
        log_info "Detected fastboot device: $(head -n1 <<< "$fb_devs")"
    fi

    if [[ "$skip_confirm" != "true" ]]; then
        local scope_desc="onboard SPI NOR + UFS/NVMe storage"
        [[ "$nor_only" == "true" ]] && scope_desc="onboard SPI NOR firmware ONLY"
        [[ "$blk_only" == "true" ]] && scope_desc="UFS/NVMe block storage ONLY"
        printf "\033[1;33m[CONFIRM]\033[0m Flash %s on Milk-V Jupiter 2 via USB-C fastboot (%s)? [y/N]: " "$scope_desc" "$active_transport"
        local reply=""
        if [[ -r /dev/tty ]]; then
            read -r reply < /dev/tty || true
        else
            read -r reply || true
        fi
        case "$reply" in
            [Yy]|[Yy][Ee][Ss]) ;;
            *) log_fatal "Aborted by user." ;;
        esac
    fi

    if [[ "$active_transport" == "libusb" ]]; then
        local -a py_args=("$k3_py" flash --stage-dir "$active_stage")
        [[ "$nor_only" == "true" ]] && py_args+=(--nor-only)
        [[ "$blk_only" == "true" ]] && py_args+=(--blk-only)
        [[ "$skip_ec" == "true" ]] && py_args+=(--skip-ec)
        if ! python3 "${py_args[@]}"; then
            log_fatal "Persistent libusb fastboot flash failed."
        fi
        log_ok "${board_name} (ufs) fastboot flash complete!"
        if [[ -n "$post_notes" ]]; then
            printf "\n%s\n" "$post_notes"
        fi
        return 0
    fi

    # Step 1: BootROM -> RAM FSBL -> SuperSpeed -> RAM u-boot.itb fastboot server
    local fsbl_bin="${active_stage}/factory/FSBL.bin"
    [[ -f "$fsbl_bin" ]] || fsbl_bin="${active_stage}/FSBL.bin"
    local uboot_itb="${active_stage}/u-boot.itb"

    local ver_brom=""
    ver_brom="$(_jupiter2_getvar "$fb_bin" "version-brom")"
    if [[ -n "$ver_brom" ]]; then
        log_info "BootROM detected (version-brom=${ver_brom}); staging FSBL.bin into RAM..."
        _jupiter2_run_fb "$fb_bin" 3 "false" stage "$fsbl_bin"
        _jupiter2_run_fb "$fb_bin" 1 "false" continue
        sleep 2
        _jupiter2_wait_fb_ready "$fb_bin" 15 >/dev/null \
            || log_fatal "Timed out waiting for FSBL fastboot re-enumeration after staging FSBL.bin."
        _jupiter2_run_fb "$fb_bin" 1 "true" oem "speed:super-speed" || true
        sleep 1
        _jupiter2_wait_fb_ready "$fb_bin" 15 >/dev/null || true
        log_info "Staging temporary RAM u-boot.itb fastboot server..."
        _jupiter2_run_fb "$fb_bin" 3 "false" stage "$uboot_itb"
        _jupiter2_run_fb "$fb_bin" 1 "false" continue
        sleep 2
        _jupiter2_wait_fb_ready "$fb_bin" 20 >/dev/null \
            || log_fatal "Timed out waiting for U-Boot fastboot server re-enumeration after staging u-boot.itb."
    else
        log_info "Target already in U-Boot fastboot server mode; proceeding directly to partition flash."
    fi

    # Step 2: Optional Embedded Controller (EC) firmware update
    if [[ "$skip_ec" != "true" && -f "${active_stage}/ec.bin" ]]; then
        log_info "Staging optional EC firmware (ec.bin)..."
        if _jupiter2_run_fb "$fb_bin" 3 "true" stage "${active_stage}/ec.bin"; then
            _jupiter2_run_fb "$fb_bin" 1 "true" oem "ec:flash" || true
        fi
    fi

    # Step 3: Flash SPI NOR MTD partitions (BootROM SPL, ESOS, OpenSBI, EDK2 UEFI)
    if [[ "$blk_only" != "true" ]]; then
        _jupiter2_flash_part_table "$fb_bin" "$active_stage" "mtd-size" "SPI NOR MTD"
    else
        log_skip "Skipping SPI NOR MTD flash (--blk-only)"
    fi

    # Step 4: Flash UFS / block storage GPT partitions (esp, cidata, writable)
    if [[ "$nor_only" != "true" ]]; then
        _jupiter2_flash_part_table "$fb_bin" "$active_stage" "blk-size" "UFS/Block GPT"
    else
        log_skip "Skipping UFS/Block GPT flash (--nor-only)"
    fi

    log_info "Rebooting Milk-V Jupiter 2..."
    _jupiter2_run_fb "$fb_bin" 1 "true" reboot || true

    log_ok "${board_name} (ufs) fastboot flash complete!"
    if [[ -n "$post_notes" ]]; then
        printf "\n%s\n" "$post_notes"
    fi
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
    main "$@"
fi
