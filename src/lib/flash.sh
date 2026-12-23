#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Metadata-Driven Removable Media Flasher (macOS & Linux)
# Path: riscv-data-kit/src/lib/flash.sh
#
# Reads board flash specifications from `boards/<vendor>/<board>/media.json` and
# executes hardware-interlocked, cryptographically verified media preparation:
#   • mode = "raw"          : Stream-decompresses (.zst/.xz/.bz2/.gz/raw) to block dev,
#                             wipes stale backup GPT headers on reused cards, seeds
#                             cold-RTC clock floor (/usr/lib/clock-epoch +
#                             /etc/fake-hwclock.data + timesync), applies deterministic
#                             ext4 rootfs labels (rvdk_sd_root / rvdk_emmc_root),
#                             de-collides dual-media UUID + PARTUUID, and provisions
#                             SpacemiT/Ky eMMC hardware boot0 SPL.
#   • mode = "uboot_ext4"   : Builds U-Boot compatible ext4 stick (-O ^metadata_csum_seed,^orphan_file)
#   • mode = "sd_bootstrap" : Delegates on-board SD -> eMMC bootstrap to board script
#
# Security & Safety Interlocks:
#   • Fail-closed SHA-256 verification on all downloaded images (requires pinned
#     digest in media.json / --sha256, or explicit --allow-remote-sha256)
#   • Blocks macOS disk0/disk1 and Internal non-removable storage
#   • Blocks Linux OS/swap disks and non-removable/non-USB/MMC disks (unless --allow-non-removable)
#   • Enforces minimum capacity and 256 GiB backup-drive ceiling (unless --force)
#   • Trap-guarded temporary mount cleanup on Linux ext4 staging
# ==============================================================================

if [[ -n "${ZSH_VERSION:-}" ]]; then
    emulate -L ksh
    setopt PIPE_FAIL ERR_RETURN NO_UNSET
else
    set -Eeuo pipefail
fi

[[ -n "${_RVDK_FLASH_SH_LOADED:-}" ]] && return 0
_RVDK_FLASH_SH_LOADED=1

_FLASH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_FLASH_REPO_ROOT="$(cd "${_FLASH_LIB_DIR}/.." && pwd)"

# @RVDK_INLINE_LIBS: common storage_guard
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_FLASH_LIB_DIR" && -f "${_FLASH_LIB_DIR}/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_FLASH_LIB_DIR}/common.sh"
    fi
fi
if [[ -z "${_RVDK_STORAGE_GUARD_SH_LOADED:-}" ]]; then
    if [[ -n "$_FLASH_LIB_DIR" && -f "${_FLASH_LIB_DIR}/storage_guard.sh" ]]; then
        # shellcheck source=src/lib/storage_guard.sh
        source "${_FLASH_LIB_DIR}/storage_guard.sh"
    fi
fi
rvdk_log_init "RVDK:FLASH"

if [[ "$(uname -s)" == "Darwin" ]]; then
    for _rvdk_hb_dir in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin; do
        if [[ -d "$_rvdk_hb_dir" && ":${PATH}:" != *":${_rvdk_hb_dir}:"* ]]; then
            PATH="${PATH}:${_rvdk_hb_dir}"
        fi
    done
    unset _rvdk_hb_dir
    export PATH
fi

_rvdk_find_7z_bin() {
    local cand
    for cand in 7zz 7za 7z; do
        if command -v "$cand" >/dev/null 2>&1; then
            command -v "$cand"
            return 0
        fi
    done
    return 1
}

_rvdk_require_7z() {
    local os_type="$1"
    local label="${2:-7z archive}"
    if _rvdk_find_7z_bin >/dev/null 2>&1; then
        return 0
    fi
    if [[ "$os_type" != "Darwin" && "${DRY_RUN:-false}" != "true" ]] \
       && command -v apt-get >/dev/null 2>&1 \
       && { [[ "${EUID:-$(id -u)}" -eq 0 ]] || command -v sudo >/dev/null 2>&1; }; then
        log_info "7-Zip ('7zz'/'7za'/'7z') not found; installing '7zip' via apt-get..."
        _rvdk_run_priv apt-get -o Acquire::Check-Valid-Until=false -o DPkg::Lock::Timeout=120 update -qq || true
        if _rvdk_run_priv env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y 7zip \
           || _rvdk_run_priv env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y p7zip-full; then
            if _rvdk_find_7z_bin >/dev/null 2>&1; then
                log_ok "Installed 7-Zip ($(basename "$(_rvdk_find_7z_bin)"))"
                return 0
            fi
        fi
    fi
    if [[ "$os_type" == "Darwin" ]]; then
        log_fatal "Missing 7-Zip ('7zz'/'7za'/'7z') required to extract ${label}. Run: brew install sevenzip"
    else
        log_fatal "Missing 7-Zip ('7zz'/'7za'/'7z') required to extract ${label}. Run: sudo apt-get install 7zip (or p7zip-full)"
    fi
}

_rvdk_md5_file() {
    local f="$1"
    if command -v md5sum >/dev/null 2>&1; then
        md5sum "$f" | awk '{print tolower($1)}'
    elif command -v md5 >/dev/null 2>&1; then
        md5 -q "$f" | tr '[:upper:]' '[:lower:]'
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$f" <<'PY'
import hashlib, sys
h = hashlib.md5()
with open(sys.argv[1], "rb") as fh:
    for chunk in iter(lambda: fh.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
PY
    else
        log_fatal "No MD5 utility (md5sum/md5/python3) available to verify extracted image digest."
    fi
}

_rvdk_require_decompressor() {
    local img_file="$1"
    local os_type="$2"
    local req_bin="" brew_pkg="" apt_pkg=""
    case "$img_file" in
        *.zst) req_bin="zstd";  brew_pkg="zstd";  apt_pkg="zstd" ;;
        *.xz)  req_bin="xz";    brew_pkg="xz";    apt_pkg="xz-utils" ;;
        *.bz2) req_bin="bzip2"; brew_pkg="bzip2"; apt_pkg="bzip2" ;;
        *.gz)  req_bin="gzip";  brew_pkg="gzip";  apt_pkg="gzip" ;;
        *.7z|*.7z.[0-9][0-9][0-9])
            _rvdk_require_7z "$os_type" "$(basename "$img_file")"
            return 0
            ;;
        *)     return 0 ;;
    esac
    if ! command -v "$req_bin" >/dev/null 2>&1; then
        if [[ "$os_type" == "Darwin" ]]; then
            log_fatal "Missing '${req_bin}' required to decompress $(basename "$img_file"). Run: brew install ${brew_pkg}"
        else
            log_fatal "Missing '${req_bin}' required to decompress $(basename "$img_file"). Install '${apt_pkg}'."
        fi
    fi
}

_rvdk_run_priv() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

_rvdk_dev_priv() {
    local dev="$1"
    shift
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        "$@"
    elif [[ "$(uname -s)" == "Darwin" && -r "$dev" && -w "$dev" ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

_rvdk_darwin_raw_dev() {
    local dev="$1"
    if [[ "$(uname -s)" == "Darwin" && "$dev" == /dev/disk* ]]; then
        local raw="/dev/r${dev#/dev/}"
        if [[ -c "$raw" ]]; then
            printf '%s\n' "$raw"
            return 0
        fi
    fi
    printf '%s\n' "$dev"
}

_rvdk_darwin_unmount_disk() {
    local block_dev="$1"
    local quiet="${2:-false}"
    local out="" rc=0
    if [[ "$quiet" == "true" ]]; then
        diskutil unmountDisk force "$block_dev" >/dev/null 2>&1 \
            || _rvdk_run_priv diskutil unmountDisk force "$block_dev" >/dev/null 2>&1 \
            || return 1
        return 0
    fi
    if out="$(diskutil unmountDisk force "$block_dev" 2>&1)"; then
        [[ -n "$out" ]] && printf '%s\n' "$out"
        return 0
    fi
    rc=$?
    if out="$(_rvdk_run_priv diskutil unmountDisk force "$block_dev" 2>&1)"; then
        [[ -n "$out" ]] && printf '%s\n' "$out"
        return 0
    fi
    [[ -n "$out" ]] && printf '%s\n' "$out" >&2
    return "$rc"
}

_rvdk_flash_stream_raw_once() {
    local raw_dev="$1"
    local image_path="$2"
    local dd_bs="$3"
    shift 3
    local -a dd_pipe_args=("$@")

    case "$image_path" in
        *.zst) zstd -dc "$image_path" | _rvdk_dev_priv "$raw_dev" dd "${dd_pipe_args[@]}" ;;
        *.bz2) bzip2 -dc "$image_path" | _rvdk_dev_priv "$raw_dev" dd "${dd_pipe_args[@]}" ;;
        *.xz)  xz -dc "$image_path" | _rvdk_dev_priv "$raw_dev" dd "${dd_pipe_args[@]}" ;;
        *.gz)  gzip -dc "$image_path" | _rvdk_dev_priv "$raw_dev" dd "${dd_pipe_args[@]}" ;;
        *)     _rvdk_dev_priv "$raw_dev" dd if="$image_path" of="$raw_dev" bs="$dd_bs" status=progress ;;
    esac
}

_rvdk_flash_stream_raw() {
    local os_type="$1"
    local block_dev="$2"
    local raw_dev="$3"
    local image_path="$4"
    local dd_bs="$5"
    shift 5
    local -a dd_pipe_args=("$@")

    if [[ "$os_type" != "Darwin" ]]; then
        _rvdk_flash_stream_raw_once "$raw_dev" "$image_path" "$dd_bs" "${dd_pipe_args[@]}"
        return $?
    fi

    _rvdk_flash_register_cleanup
    local dd_err_log=""
    dd_err_log="$(mktemp "${TMPDIR:-/tmp}/rvdk_dd_err.XXXXXX")"
    _RVDK_TMPFILES+=("$dd_err_log")

    local max_attempts=8 attempt=1 dd_rc=0
    while (( attempt <= max_attempts )); do
        : > "$dd_err_log"
        dd_rc=0
        {
            _rvdk_flash_stream_raw_once "$raw_dev" "$image_path" "$dd_bs" "${dd_pipe_args[@]}" 2>&1 1>&3 \
                | tee "$dd_err_log" >&2
        } 3>&1 || dd_rc=$?

        if (( dd_rc == 0 )); then
            rm -f "$dd_err_log" 2>/dev/null || true
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "$dd_err_log"
            fi
            return 0
        fi

        if (( attempt < max_attempts )) && grep -qi "Resource busy" "$dd_err_log" 2>/dev/null; then
            log_warn "${raw_dev} returned Resource busy (macOS DiskArbitration/FSKit probe in flight); force-unmounting ${block_dev} and retrying (${attempt}/${max_attempts})..."
            _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            sleep 0.5
            attempt=$(( attempt + 1 ))
            continue
        fi

        if grep -qi "Resource busy" "$dd_err_log" 2>/dev/null; then
            rm -f "$dd_err_log" 2>/dev/null || true
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "$dd_err_log"
            fi
            log_fatal "${raw_dev} remained Resource busy after ${max_attempts} attempts. Inspect open handles with: sudo lsof ${block_dev}* ${raw_dev}* (close Disk Utility, Finder windows, or VM USB passthrough)."
        fi

        rm -f "$dd_err_log" 2>/dev/null || true
        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
            _rvdk_untrack_tmpfile "$dd_err_log"
        fi
        return "$dd_rc"
    done
    return "$dd_rc"
}

_RVDK_FLASH_TMP_MNT="${_RVDK_FLASH_TMP_MNT:-}"
_RVDK_FLASH_PART_FILE="${_RVDK_FLASH_PART_FILE:-}"
_RVDK_FLASH_BOOT0_SYS="${_RVDK_FLASH_BOOT0_SYS:-}"
_RVDK_FLASH_EXTRACT_TMP="${_RVDK_FLASH_EXTRACT_TMP:-}"
_RVDK_FLASH_STAGED_IMG=""

_rvdk_flash_cleanup() {
    if [[ -n "${_RVDK_FLASH_BOOT0_SYS:-}" && -f "${_RVDK_FLASH_BOOT0_SYS}" ]]; then
        printf '1\n' | _rvdk_run_priv tee "${_RVDK_FLASH_BOOT0_SYS}" >/dev/null 2>&1 || true
        _RVDK_FLASH_BOOT0_SYS=""
    fi
    if [[ -n "${_RVDK_FLASH_PART_FILE:-}" && -f "${_RVDK_FLASH_PART_FILE}" ]]; then
        rm -f "${_RVDK_FLASH_PART_FILE}" 2>/dev/null || true
        _RVDK_FLASH_PART_FILE=""
    fi
    if [[ -n "${_RVDK_FLASH_EXTRACT_TMP:-}" && -d "${_RVDK_FLASH_EXTRACT_TMP}" ]]; then
        rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
        _RVDK_FLASH_EXTRACT_TMP=""
    fi
    if [[ -n "${_RVDK_FLASH_TMP_MNT:-}" && -d "${_RVDK_FLASH_TMP_MNT}" ]]; then
        local _tf
        for _tf in ${_RVDK_TMPFILES[@]+"${_RVDK_TMPFILES[@]}"}; do
            if [[ -n "$_tf" && "$_tf" == "${_RVDK_FLASH_TMP_MNT}/"* ]]; then
                _rvdk_run_priv rm -f "$_tf" 2>/dev/null || true
            fi
        done
        if [[ -d "${_RVDK_FLASH_TMP_MNT}/boot" ]]; then
            _rvdk_run_priv umount "${_RVDK_FLASH_TMP_MNT}/boot" 2>/dev/null || true
        fi
        if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "${_RVDK_FLASH_TMP_MNT}" 2>/dev/null; then
            _rvdk_run_priv umount "${_RVDK_FLASH_TMP_MNT}" 2>/dev/null || _rvdk_run_priv umount -l "${_RVDK_FLASH_TMP_MNT}" 2>/dev/null || true
        else
            _rvdk_run_priv umount "${_RVDK_FLASH_TMP_MNT}" 2>/dev/null || true
        fi
        rmdir "${_RVDK_FLASH_TMP_MNT}" 2>/dev/null || true
        _RVDK_FLASH_TMP_MNT=""
    fi
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        if typeset -f _rvdk_cleanup_tmpfiles >/dev/null 2>&1; then
            _rvdk_cleanup_tmpfiles || true
        fi
    fi
}

_rvdk_flash_register_cleanup() {
    if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
        rvdk_register_cleanup _rvdk_flash_cleanup
    elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
        trap '_rvdk_flash_cleanup' EXIT
        trap '_rvdk_flash_cleanup; trap - EXIT INT; kill -INT $$' INT
        trap '_rvdk_flash_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
    fi
}

_rvdk_flash_curl() {
    local url="$1"
    shift
    if [[ "$url" == https://* ]]; then
        curl --proto '=https' --tlsv1.2 "$@" "$url"
    else
        curl "$@" "$url"
    fi
}

_rvdk_flash_download_to_part() {
    local url="$1"
    local part_file="$2"

    _RVDK_FLASH_PART_FILE="$part_file"
    if [[ -f "$part_file" && ! -L "$part_file" ]]; then
        if _rvdk_flash_curl "$url" -fL --retry 3 -C - -o "$part_file"; then
            return 0
        fi
        log_warn "Resumed download failed for ${url}; purging stale ${part_file} and retrying from byte 0..."
        rm -f "$part_file" 2>/dev/null || true
    elif [[ -e "$part_file" || -L "$part_file" ]]; then
        rm -f "$part_file" 2>/dev/null || true
    fi
    _rvdk_flash_curl "$url" -fL --retry 3 -o "$part_file"
}

# Backwards-compatible wrapper delegating to unified helper in lib/common.sh.
_rvdk_flash_rewrite_label_token() { _rvdk_rewrite_label_token "$@"; }

_rvdk_udev_settle() {
    if command -v udevadm >/dev/null 2>&1; then
        _rvdk_run_priv udevadm settle 2>/dev/null || sleep 1
    else
        sleep 1
    fi
}

_rvdk_flash_unmount_dev_children() {
    local dev="$1"
    local include_base="${2:-false}"
    local child_part
    while IFS= read -r child_part; do
        [[ -n "$child_part" ]] || continue
        _rvdk_run_priv umount "$child_part" 2>/dev/null || true
    done < <(rvdk_list_child_partitions "$dev")
    if [[ "$include_base" == "true" ]]; then
        _rvdk_run_priv umount "$dev" 2>/dev/null || true
    fi
}

_rvdk_flash_dev_in_target_set() {
    local cand="$1"
    local base_dev="$2"
    shift 2
    local cand_real base_real item item_real
    cand_real="$(readlink -f "$cand" 2>/dev/null || printf '%s' "$cand")"
    base_real="$(readlink -f "$base_dev" 2>/dev/null || printf '%s' "$base_dev")"
    if [[ "$cand" == "$base_dev" || ( -n "$cand_real" && -n "$base_real" && "$cand_real" == "$base_real" ) ]]; then
        return 0
    fi
    for item in "$@"; do
        [[ -n "$item" ]] || continue
        if [[ "$cand" == "$item" ]]; then
            return 0
        fi
        item_real="$(readlink -f "$item" 2>/dev/null || printf '%s' "$item")"
        if [[ -n "$cand_real" && -n "$item_real" && "$cand_real" == "$item_real" ]]; then
            return 0
        fi
    done
    return 1
}

rvdk_flash_list() {
    local boards_root="${RVDK_BOARDS_DIR:-${_FLASH_REPO_ROOT}/boards}"
    if ! command -v python3 >/dev/null 2>&1; then
        log_fatal "python3 is required to inspect board media manifests."
    fi
    python3 - "$boards_root" << 'PY'
import glob, json, os, sys

boards_root = sys.argv[1]
paths = sorted(glob.glob(os.path.join(boards_root, "*", "*", "media.json")))
print("RVDK Board Media Catalog (boards/*/*/media.json):")
print("  {:<12} {:<26} {:<10} {:<12} {}".format("TAG", "BOARD", "MEDIUM", "MODE", "DESCRIPTION"))
print("  " + "-" * 90)
for p in paths:
    with open(p, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    tag = data.get("tag", "-")
    board = data.get("board", "-")
    media = data.get("media") or {}
    if not media:
        print("  {:<12} {:<26} {:<10} {:<12} {}".format(tag, board, "-", "-", "(Vendor / onboard storage)"))
        continue
    for m_name, spec in sorted(media.items()):
        mode = spec.get("mode", "uboot_ext4" if spec.get("uboot_payload") else "raw")
        desc = spec.get("description", "")
        print("  {:<12} {:<26} {:<10} {:<12} {}".format(tag, board, m_name, mode, desc))
PY
}

_rvdk_flash_resolve_manifest() {
    local query="$1"
    local boards_root="${RVDK_BOARDS_DIR:-${_FLASH_REPO_ROOT}/boards}"
    if typeset -f rvdk_normalize_board_id >/dev/null 2>&1; then
        query="$(rvdk_normalize_board_id "$query")"
    fi
    if [[ "$query" != *".."* && -f "${boards_root}/${query}/media.json" ]]; then
        printf '%s\n' "${boards_root}/${query}/media.json"
        return 0
    fi
    python3 - "$boards_root" "$query" << 'PY'
import glob, json, os, sys
boards_root, q = sys.argv[1], sys.argv[2].strip().lower()
aliases = {
    "p550": "sifive/p550",
    "premier-p550": "sifive/p550",
    "hifive-premier-p550": "sifive/p550",
    "sifive-p550": "sifive/p550",
    "sifive/p550": "sifive/p550",
    "sifive/hifive-premier-p550": "sifive/p550",
    "unmatched": "sifive/unmatched",
    "unmatchedb": "sifive/unmatched",
    "unmatched-b": "sifive/unmatched",
    "fu740": "sifive/unmatched",
    "hifive-unmatched": "sifive/unmatched",
    "sifive-unmatched": "sifive/unmatched",
    "sifive/unmatched": "sifive/unmatched",
    "megrez": "milkv/megrez",
    "milkv-megrez": "milkv/megrez",
    "milkv/megrez": "milkv/megrez",
    "milk-v/megrez": "milkv/megrez",
    "starpro64": "pine64/starpro64",
    "pine64/starpro64": "pine64/starpro64",
    "vf2-lite": "starfive/vf2-lite",
    "vf2lite": "starfive/vf2-lite",
    "visionfive2-lite": "starfive/vf2-lite",
    "visionfive-2-lite": "starfive/vf2-lite",
    "starfive-vf2-lite": "starfive/vf2-lite",
    "starfive/vf2-lite": "starfive/vf2-lite",
    "vf2": "starfive/vf2",
    "visionfive2": "starfive/vf2",
    "visionfive-2": "starfive/vf2",
    "starfive-vf2": "starfive/vf2",
    "starfive/vf2": "starfive/vf2",
    "starfive/visionfive2": "starfive/vf2",
    "mars": "milkv/mars",
    "milkv-mars": "milkv/mars",
    "milkv/mars": "milkv/mars",
    "milk-v/mars": "milkv/mars",
    "rv2": "orangepi/rv2",
    "opirv2": "orangepi/rv2",
    "orangepi-rv2": "orangepi/rv2",
    "orangepi/rv2": "orangepi/rv2",
    "r2s": "orangepi/r2s",
    "opir2s": "orangepi/r2s",
    "orangepi-r2s": "orangepi/r2s",
    "orangepi/r2s": "orangepi/r2s",
    "rv": "orangepi/rv",
    "opirv": "orangepi/rv",
    "orangepi-rv": "orangepi/rv",
    "orangepi/rv": "orangepi/rv",
    "f3": "bananapi/f3",
    "bpif3": "bananapi/f3",
    "bpi-f3": "bananapi/f3",
    "bananapi-f3": "bananapi/f3",
    "bananapi/f3": "bananapi/f3",
    "bananapi/bpi-f3": "bananapi/f3",
    "banana-pi/f3": "bananapi/f3",
    "cm6": "bananapi/cm6",
    "bpicm6": "bananapi/cm6",
    "bpi-cm6": "bananapi/cm6",
    "bananapi-cm6": "bananapi/cm6",
    "bananapi/cm6": "bananapi/cm6",
    "bananapi/bpi-cm6": "bananapi/cm6",
    "banana-pi/cm6": "bananapi/cm6",
    "jupiter2": "milkv/jupiter2",
    "jupiter-2": "milkv/jupiter2",
    "jptr2": "milkv/jupiter2",
    "milkv-jupiter2": "milkv/jupiter2",
    "milkv-jupiter-2": "milkv/jupiter2",
    "milkv/jupiter2": "milkv/jupiter2",
    "milk-v/jupiter2": "milkv/jupiter2",
    "milk-v/jupiter-2": "milkv/jupiter2",
    "jupiter": "milkv/jupiter",
    "jptr1": "milkv/jupiter",
    "jupiter1": "milkv/jupiter",
    "milkv-jupiter": "milkv/jupiter",
    "milkv/jupiter": "milkv/jupiter",
    "milk-v/jupiter": "milkv/jupiter",
    "aibox-k3": "firefly/aibox-k3",
    "aiboxk3": "firefly/aibox-k3",
    "firefly-k3": "firefly/aibox-k3",
    "firefly-aibox-k3": "firefly/aibox-k3",
    "firefly/aibox-k3": "firefly/aibox-k3",
    "titan": "milkv/titan",
    "dp1000": "milkv/titan",
    "milkv-titan": "milkv/titan",
    "milkv/titan": "milkv/titan",
    "milk-v/titan": "milkv/titan",
    "ultrarisc-titan": "milkv/titan",
    "ultrarisc/titan": "milkv/titan",
    "espressif-esp32p4": "waveshare/esp32-p4-wifi6",
    "espressif/esp32p4": "waveshare/esp32-p4-wifi6",
    "waveshare-esp32-p4-wifi6": "waveshare/esp32-p4-wifi6",
    "waveshare/esp32-p4-wifi6": "waveshare/esp32-p4-wifi6",
    "waveshare-esp32-p4": "waveshare/esp32-p4-wifi6",
    "waveshare/esp32-p4": "waveshare/esp32-p4-wifi6",
    "waveshare-p4": "waveshare/esp32-p4-wifi6",
    "waveshare/p4": "waveshare/esp32-p4-wifi6",
    "esp32-p4-wifi6": "waveshare/esp32-p4-wifi6",
    "esp32-p4-wifi6-dev-kit": "waveshare/esp32-p4-wifi6",
    "esp32-p4": "waveshare/esp32-p4-wifi6",
    "esp32p4": "waveshare/esp32-p4-wifi6",
    "p4": "waveshare/esp32-p4-wifi6",
    "atlantis": "tenstorrent/atlantis",
    "tt-atlantis": "tenstorrent/atlantis",
    "ascalon": "tenstorrent/atlantis",
    "tenstorrent-atlantis": "tenstorrent/atlantis",
    "tenstorrent/atlantis": "tenstorrent/atlantis",
    "blackhole": "tenstorrent/blackhole",
    "tt-blackhole": "tenstorrent/blackhole",
    "tenstorrent-blackhole": "tenstorrent/blackhole",
    "tenstorrent/blackhole": "tenstorrent/blackhole",
}
target = aliases.get(q, q)
for p in sorted(glob.glob(os.path.join(boards_root, "*", "*", "media.json"))):
    with open(p, "r", encoding="utf-8") as fh:
        d = json.load(fh)
    if d.get("board", "").lower() == target or d.get("tag", "").lower() == target:
        print(p)
        sys.exit(0)
sys.exit(1)
PY
}

_rvdk_flash_verify_sha256() {
    local img_file="$1"
    local sha_file="$2"
    local remote_sha_url="$3"
    local pinned_sha="$4"
    local skip_sha="$5"
    local owner_user="$6"
    local allow_remote_sha="${7:-false}"
    local allow_purge="${8:-false}"

    local expected=""
    if [[ -n "$pinned_sha" ]]; then
        expected="$(printf '%s' "$pinned_sha" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')"
    elif [[ "$allow_remote_sha" == "true" ]]; then
        if [[ ! -s "$sha_file" && -n "$remote_sha_url" ]]; then
            log_info "Fetching same-origin SHA-256 sidecar (${remote_sha_url}) (--allow-remote-sha256)..."
            _rvdk_flash_register_cleanup
            _RVDK_TMPFILES+=("${sha_file}.tmp")
            if ! _rvdk_flash_curl "$remote_sha_url" -fsSL --retry 3 -o "${sha_file}.tmp"; then
                rm -f "${sha_file}.tmp"
                if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                    _rvdk_untrack_tmpfile "${sha_file}.tmp"
                fi
                if [[ "$skip_sha" == "true" ]]; then
                    log_warn "SHA-256 manifest unavailable at ${remote_sha_url}; proceeding ONLY because --insecure-skip-sha256 was set."
                    return 0
                fi
                log_fatal "Fail-closed security check: unable to fetch SHA-256 digest from ${remote_sha_url}. Supply --sha256 <hex> or --insecure-skip-sha256."
            fi
            mv -f "${sha_file}.tmp" "$sha_file"
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "${sha_file}.tmp"
            fi
            chown "$owner_user" "$sha_file" 2>/dev/null || true
        fi
        if [[ -s "$sha_file" ]]; then
            expected="$(awk '{print tolower($1); exit}' "$sha_file")"
        fi
    fi

    if [[ -z "$expected" ]]; then
        if [[ "$skip_sha" == "true" ]]; then
            log_warn "Skipping SHA-256 verification (--insecure-skip-sha256 enabled)."
            return 0
        fi
        if [[ -n "$remote_sha_url" ]]; then
            log_fatal "Fail-closed security check: no pinned SHA-256 digest for ${img_file}. Pass --sha256 <hex>, --allow-remote-sha256 (to trust ${remote_sha_url}), or --insecure-skip-sha256."
        fi
        log_fatal "Fail-closed security check: no SHA-256 digest available for ${img_file}. Pass --sha256 <hex> or --insecure-skip-sha256."
    fi

    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        if [[ "$allow_purge" == "true" && -n "$sha_file" ]]; then
            rm -f "$sha_file" 2>/dev/null || true
        fi
        log_fatal "Invalid SHA-256 digest format '${expected}' for ${img_file}."
    fi

    local actual
    actual="$(rvdk_sha256_file "$img_file")"
    if [[ "$actual" != "$expected" ]]; then
        if [[ "$allow_purge" == "true" ]]; then
            rm -f "$img_file" 2>/dev/null || true
            if [[ -n "$sha_file" ]]; then
                rm -f "$sha_file" 2>/dev/null || true
            fi
            log_fatal "SHA-256 MISMATCH on ${img_file}! Expected ${expected}, got ${actual}. Purged untrusted image."
        fi
        log_fatal "SHA-256 MISMATCH on ${img_file}! Expected ${expected}, got ${actual}. Leaving source file untouched."
    fi
    log_ok "Verified SHA-256   : ${actual}"
}

_rvdk_flash_extract_7z_to_stage() {
    local first_archive="$1"
    local stage_dir="$2"
    local stage_stamp="$3"
    local target_img_name="$4"
    local source_fingerprint="$5"
    local expected_md5="$6"
    local skip_sha="$7"
    local owner_user="$8"
    local os_type="$9"

    _RVDK_FLASH_STAGED_IMG=""
    mkdir -p "$stage_dir"

    local staged_img=""
    if [[ -n "$target_img_name" ]]; then
        staged_img="${stage_dir}/${target_img_name}"
    elif [[ -f "$stage_stamp" ]]; then
        local _rec_src="" _rec_sha="" _rec_name=""
        read -r _rec_src _rec_sha _rec_name _ < "$stage_stamp" || true
        if [[ -n "$_rec_name" && "$_rec_name" != */* && "$_rec_name" != ".." && -f "${stage_dir}/${_rec_name}" ]]; then
            staged_img="${stage_dir}/${_rec_name}"
        fi
    fi

    local stage_reuse="false"
    if [[ -n "$staged_img" && -f "$staged_img" && ! -L "$staged_img" ]]; then
        if [[ -f "$stage_stamp" ]]; then
            local rec_src_sha="" rec_staged_sha="" cur_staged_sha=""
            read -r rec_src_sha rec_staged_sha _ < "$stage_stamp" || true
            if [[ "$rec_src_sha" =~ ^[0-9a-f]{64}$ && "$rec_staged_sha" =~ ^[0-9a-f]{64}$ && "$rec_src_sha" == "$source_fingerprint" ]]; then
                cur_staged_sha="$(rvdk_sha256_file "$staged_img")"
                if [[ "$cur_staged_sha" == "$rec_staged_sha" ]]; then
                    stage_reuse="true"
                else
                    log_warn "Staged image ${staged_img} failed SHA-256 verification (expected ${rec_staged_sha}, got ${cur_staged_sha}); re-extracting atomically."
                fi
            else
                log_warn "Staged image ${staged_img} does not match source archive digest; re-extracting atomically."
            fi
        else
            log_warn "Staged image ${staged_img} is missing verification sidecar (${stage_stamp}); re-extracting atomically."
        fi
    fi

    if [[ "$stage_reuse" == "true" ]]; then
        log_ok "Reusing verified extracted image: ${staged_img}"
        _RVDK_FLASH_STAGED_IMG="$staged_img"
        return 0
    fi

    _rvdk_require_7z "$os_type" "$(basename "$first_archive")"
    local sevenz_bin
    sevenz_bin="$(_rvdk_find_7z_bin)"

    _rvdk_flash_register_cleanup
    rm -f "$stage_stamp" 2>/dev/null || true
    find "$stage_dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +

    _RVDK_FLASH_EXTRACT_TMP="$(mktemp -d "${stage_dir}/.extract.XXXXXX")"
    log_info "Extracting $(basename "$first_archive") via $(basename "$sevenz_bin") into ${stage_dir}..."
    local extract_rc=0
    "$sevenz_bin" x -y "-o${_RVDK_FLASH_EXTRACT_TMP}" "$first_archive" >&2 || extract_rc=$?
    if (( extract_rc != 0 )); then
        rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
        _RVDK_FLASH_EXTRACT_TMP=""
        log_fatal "Failed to extract ${first_archive} with $(basename "$sevenz_bin") (exit ${extract_rc})."
    fi

    local extracted_file=""
    if [[ -n "$target_img_name" ]]; then
        if [[ -f "${_RVDK_FLASH_EXTRACT_TMP}/${target_img_name}" && ! -L "${_RVDK_FLASH_EXTRACT_TMP}/${target_img_name}" ]]; then
            extracted_file="${_RVDK_FLASH_EXTRACT_TMP}/${target_img_name}"
        else
            rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
            _RVDK_FLASH_EXTRACT_TMP=""
            log_fatal "Expected image '${target_img_name}' was not found inside $(basename "$first_archive")."
        fi
    else
        local -a found_imgs=()
        local cand_img
        while IFS= read -r cand_img; do
            [[ -n "$cand_img" ]] && found_imgs+=("$cand_img")
        done < <(find "${_RVDK_FLASH_EXTRACT_TMP}" -maxdepth 2 -type f \( -name '*.img' -o -name '*.raw' \) | sort)
        if (( ${#found_imgs[@]} != 1 )); then
            rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
            _RVDK_FLASH_EXTRACT_TMP=""
            log_fatal "Expected exactly 1 .img/.raw file inside $(basename "$first_archive"), found ${#found_imgs[@]}."
        fi
        extracted_file="${found_imgs[0]}"
        target_img_name="$(basename "$extracted_file")"
        staged_img="${stage_dir}/${target_img_name}"
    fi

    if [[ -n "$expected_md5" && "$skip_sha" != "true" ]]; then
        local expected_md5_lc actual_md5
        expected_md5_lc="$(printf '%s' "$expected_md5" | tr '[:upper:]' '[:lower:]')"
        actual_md5="$(_rvdk_md5_file "$extracted_file")"
        if [[ "$actual_md5" != "$expected_md5_lc" ]]; then
            rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
            _RVDK_FLASH_EXTRACT_TMP=""
            log_fatal "MD5 MISMATCH on extracted ${target_img_name}! Expected ${expected_md5_lc}, got ${actual_md5}. Purged corrupt extraction."
        fi
        log_ok "Verified MD5       : ${actual_md5} (${target_img_name})"
    fi

    mv -f "$extracted_file" "$staged_img"
    rm -rf "${_RVDK_FLASH_EXTRACT_TMP}" 2>/dev/null || true
    _RVDK_FLASH_EXTRACT_TMP=""

    local staged_sha256
    staged_sha256="$(rvdk_sha256_file "$staged_img")"
    printf '%s %s %s\n' "$source_fingerprint" "$staged_sha256" "$target_img_name" | rvdk_atomic_write "$stage_stamp" 0644
    chown "$owner_user" "$stage_stamp" 2>/dev/null || true
    chown -R "$owner_user" "$stage_dir" 2>/dev/null || true
    log_ok "Extracted & verified: ${staged_img}"
    _RVDK_FLASH_STAGED_IMG="$staged_img"
}

_rvdk_flash_verify_gpt_image() {
    local img_file="$1"
    local expected_sector="${2:-}"
    case "$img_file" in
        *.zst|*.xz|*.bz2|*.gz) return 0 ;;
    esac
    local verified_sec=""
    if ! verified_sec="$(python3 - "$img_file" "$expected_sector" <<'PY'
import struct, sys, zlib

img_path = sys.argv[1]
exp_raw = sys.argv[2].strip() if len(sys.argv) > 2 else ""
if exp_raw:
    candidates = [int(exp_raw)]
else:
    candidates = [512, 4096]

last_err = ""
with open(img_path, "rb") as fh:
    for sector in candidates:
        fh.seek(sector)
        hdr = fh.read(sector)
        if len(hdr) < 92 or hdr[0:8] != b"EFI PART":
            last_err = f"Missing 'EFI PART' GPT signature at LBA 1 (byte offset {sector})."
            continue
        header_size = struct.unpack_from("<I", hdr, 12)[0]
        header_crc32 = struct.unpack_from("<I", hdr, 16)[0]
        if header_size < 92 or header_size > sector:
            last_err = f"Invalid GPT header_size={header_size} at offset {sector}."
            continue
        calc_crc = zlib.crc32(hdr[:16] + b"\x00\x00\x00\x00" + hdr[20:header_size]) & 0xFFFFFFFF
        if calc_crc != header_crc32:
            last_err = (
                f"GPT primary header CRC32 mismatch at offset {sector} "
                f"(expected {header_crc32:#010x}, got {calc_crc:#010x})."
            )
            continue
        print(sector)
        sys.exit(0)

sys.stderr.write((last_err or "No valid UEFI/GPT header found.") + "\n")
sys.exit(1)
PY
)"; then
        log_fatal "Safety Interlock: ${img_file} does not contain a valid UEFI/GPT header at LBA 1${expected_sector:+ (${expected_sector}B LBA)}. Refusing to erase target disk!"
    fi
    log_ok "Verified GPT image : valid 'EFI PART' header & CRC32 at LBA 1 (${verified_sec}B LBA)"
}

# Relocate Secondary (Backup) GPT Header + Partition Entry Array to the true tail
# of a larger NVMe/block device after raw-streaming a smaller GPT image.
# Uses sgdisk -e on Linux when installed, or a zero-dependency 512B/4096B-aligned
# Python 3 CRC32-verified relocator on macOS (/dev/rdiskX) and minimal Linux hosts.
_rvdk_flash_fixup_gpt_backup() {
    local os_type="$1"
    local block_dev="$2"
    local raw_dev="$3"
    local disk_bytes="$4"
    local sector_bytes="${5:-512}"

    case "$sector_bytes" in
        512|4096) ;;
        *) sector_bytes=512 ;;
    esac

    if (( disk_bytes < 1048576 || disk_bytes % sector_bytes != 0 )); then
        log_warn "Skipping GPT backup relocation: unexpected target size (${disk_bytes} bytes, LBA=${sector_bytes}B)."
        return 0
    fi

    if [[ "$os_type" != "Darwin" ]] && command -v sgdisk >/dev/null 2>&1; then
        if _rvdk_run_priv sgdisk -e "$block_dev" >/dev/null 2>&1; then
            _rvdk_run_priv partprobe "$block_dev" 2>/dev/null || _rvdk_run_priv blockdev --rereadpt "$block_dev" 2>/dev/null || true
            _rvdk_udev_settle
            log_ok "Relocated backup GPT: ${block_dev} (sgdisk -e)"
            return 0
        fi
        log_warn "sgdisk -e failed on ${block_dev}; falling back to built-in GPT backup relocator..."
    fi

    if [[ "$os_type" == "Darwin" ]]; then
        _rvdk_darwin_unmount_disk "$block_dev" "true" || true
    fi

    local fix_out="" fix_rc=0 fix_attempt=1 fix_max_attempts=1
    [[ "$os_type" == "Darwin" ]] && fix_max_attempts=8
    while (( fix_attempt <= fix_max_attempts )); do
        fix_out=""
        fix_rc=0
        fix_out="$(_rvdk_dev_priv "$raw_dev" python3 - "$raw_dev" "$disk_bytes" "$sector_bytes" <<'PY'
import errno, os, struct, sys, zlib

dev_path = sys.argv[1]
disk_bytes = int(sys.argv[2])
SECTOR = int(sys.argv[3]) if len(sys.argv) > 3 else 512

def read_at(fd: int, offset: int, size: int) -> bytes:
    os.lseek(fd, offset, os.SEEK_SET)
    chunks = []
    remaining = size
    while remaining > 0:
        buf = os.read(fd, remaining)
        if not buf:
            raise IOError(f"Short read at offset {offset} (missing {remaining} bytes)")
        chunks.append(buf)
        remaining -= len(buf)
    return b"".join(chunks)

def write_at(fd: int, offset: int, data: bytes) -> None:
    os.lseek(fd, offset, os.SEEK_SET)
    view = memoryview(data)
    written = 0
    while written < len(data):
        n = os.write(fd, view[written:])
        if n <= 0:
            raise IOError(f"Short write at offset {offset + written}")
        written += n

def calc_header_crc(hdr: bytes, hdr_size: int) -> int:
    return zlib.crc32(hdr[:16] + b"\x00\x00\x00\x00" + hdr[20:hdr_size]) & 0xFFFFFFFF

try:
    fd = os.open(dev_path, os.O_RDWR)
except OSError as exc:
    if exc.errno == errno.EBUSY:
        sys.exit(75)
    raise
try:
    pri_sector = read_at(fd, SECTOR, SECTOR)
    if pri_sector[0:8] != b"EFI PART":
        print("NO_GPT")
        sys.exit(0)

    (
        sig,
        revision,
        hdr_size,
        hdr_crc,
        reserved,
        my_lba,
        alt_lba,
        first_usable,
        last_usable,
        disk_guid,
        part_entry_lba,
        num_entries,
        entry_size,
        part_crc,
    ) = struct.unpack_from("<8sIIIIQQQQ16sQIII", pri_sector, 0)

    if hdr_size < 92 or hdr_size > SECTOR or my_lba != 1 or num_entries == 0 or entry_size < 128 or part_entry_lba < 2:
        sys.stderr.write("Primary GPT header fields failed sanity checks; refusing to modify.\n")
        sys.exit(2)

    if calc_header_crc(pri_sector, hdr_size) != hdr_crc:
        sys.stderr.write("Primary GPT header CRC32 mismatch; refusing to modify.\n")
        sys.exit(2)

    part_bytes = num_entries * entry_size
    part_sectors = (part_bytes + SECTOR - 1) // SECTOR
    part_buf = read_at(fd, part_entry_lba * SECTOR, part_sectors * SECTOR)
    if (zlib.crc32(part_buf[:part_bytes]) & 0xFFFFFFFF) != part_crc:
        sys.stderr.write("Primary GPT partition entry array CRC32 mismatch; refusing to modify.\n")
        sys.exit(2)

    total_lbas = disk_bytes // SECTOR
    new_backup_lba = total_lbas - 1
    new_backup_part_lba = new_backup_lba - part_sectors
    new_last_usable = new_backup_part_lba - 1
    if new_last_usable < first_usable:
        sys.stderr.write("Target disk too small for relocated GPT layout.\n")
        sys.exit(2)

    if alt_lba == new_backup_lba and last_usable == new_last_usable:
        bak_sector = read_at(fd, new_backup_lba * SECTOR, SECTOR)
        if bak_sector[0:8] == b"EFI PART":
            bak_crc = struct.unpack_from("<I", bak_sector, 16)[0]
            if calc_header_crc(bak_sector, hdr_size) == bak_crc:
                print(f"SKIP {new_backup_lba} {new_last_usable}")
                sys.exit(0)

    pri_mut = bytearray(pri_sector)
    struct.pack_into("<Q", pri_mut, 32, new_backup_lba)
    struct.pack_into("<Q", pri_mut, 48, new_last_usable)
    struct.pack_into("<I", pri_mut, 16, 0)
    new_pri_crc = zlib.crc32(bytes(pri_mut[:hdr_size])) & 0xFFFFFFFF
    struct.pack_into("<I", pri_mut, 16, new_pri_crc)

    bak_mut = bytearray(pri_mut)
    struct.pack_into("<Q", bak_mut, 24, new_backup_lba)
    struct.pack_into("<Q", bak_mut, 32, 1)
    struct.pack_into("<Q", bak_mut, 72, new_backup_part_lba)
    struct.pack_into("<I", bak_mut, 16, 0)
    new_bak_crc = zlib.crc32(bytes(bak_mut[:hdr_size])) & 0xFFFFFFFF
    struct.pack_into("<I", bak_mut, 16, new_bak_crc)

    write_at(fd, new_backup_part_lba * SECTOR, part_buf)
    write_at(fd, new_backup_lba * SECTOR, bytes(bak_mut))
    write_at(fd, SECTOR, bytes(pri_mut))
    os.fsync(fd)
    print(f"OK {new_backup_lba} {new_last_usable}")
finally:
    os.close(fd)
PY
)" || fix_rc=$?
        if (( fix_rc == 75 && fix_attempt < fix_max_attempts )); then
            _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            sleep 0.5
            fix_attempt=$(( fix_attempt + 1 ))
            continue
        fi
        break
    done

    if (( fix_rc != 0 )); then
        log_warn "GPT backup header relocation failed on ${raw_dev} (rc=${fix_rc}); verify partition table before boot."
        return 0
    fi

    case "$fix_out" in
        OK\ *)
            local bak_lba usable_lba
            read -r _ bak_lba usable_lba <<< "$fix_out"
            if [[ "$os_type" == "Darwin" ]]; then
                _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            else
                _rvdk_run_priv partprobe "$block_dev" 2>/dev/null || _rvdk_run_priv blockdev --rereadpt "$block_dev" 2>/dev/null || true
                _rvdk_udev_settle
            fi
            log_ok "Relocated backup GPT: ${block_dev} (backup LBA ${bak_lba}, last usable LBA ${usable_lba})"
            ;;
        SKIP\ *)
            log_skip "Backup GPT header already aligned to tail of ${block_dev}"
            ;;
        NO_GPT)
            log_warn "Image on ${block_dev} is not GPT; skipped backup GPT header relocation."
            ;;
    esac
}

_rvdk_find_macos_e2fs_dir() {
    local brew_e2fs=""
    brew_e2fs="$(brew --prefix e2fsprogs 2>/dev/null || true)"
    if [[ -n "$brew_e2fs" && -d "${brew_e2fs}/sbin" ]]; then
        printf '%s\n' "${brew_e2fs}/sbin"
        return 0
    fi
    if [[ -d /opt/homebrew/opt/e2fsprogs/sbin ]]; then
        printf '%s\n' "/opt/homebrew/opt/e2fsprogs/sbin"
        return 0
    fi
    if [[ -d /usr/local/opt/e2fsprogs/sbin ]]; then
        printf '%s\n' "/usr/local/opt/e2fsprogs/sbin"
        return 0
    fi
    return 1
}

# Inspect a candidate partition device with tune2fs -l and print "<vol_name>|<fs_bytes>" if valid ext4
_rvdk_probe_ext4_superblock() {
    local tune2fs_bin="$1"
    local part_dev="$2"
    local info=""
    info="$(_rvdk_dev_priv "$part_dev" "$tune2fs_bin" -l "$part_dev" 2>/dev/null || true)"
    [[ -z "$info" ]] && return 1
    if ! grep -qiE 'Filesystem magic number:[[:space:]]*0xEF53' <<< "$info"; then
        return 1
    fi
    local vol_name block_cnt block_sz fs_bytes
    vol_name="$(awk -F': *' '/^Filesystem volume name:/ {print $2; exit}' <<< "$info" | xargs || true)"
    [[ "$vol_name" == "<none>" ]] && vol_name=""
    block_cnt="$(awk -F': *' '/^Block count:/ {print $2; exit}' <<< "$info" | tr -dc '0-9' || echo 0)"
    block_sz="$(awk -F': *' '/^Block size:/ {print $2; exit}' <<< "$info" | tr -dc '0-9' || echo 4096)"
    [[ -z "$block_cnt" ]] && block_cnt=0
    [[ -z "$block_sz" ]] && block_sz=4096
    fs_bytes=$(( block_cnt * block_sz ))
    printf '%s|%s\n' "$vol_name" "$fs_bytes"
    return 0
}

# Select the true ext4 rootfs partition across 1-part (p1 opi_root/armbi_root),
# 2-part (p1 boot + p2 rootfs), 4-part (VF2 p4), or 6-part (SpacemiT p5 bootfs + p6 rootfs) layouts.
_rvdk_select_ext4_root_slice() {
    local tune2fs_bin="$1"
    local preferred_idx="$2"
    shift 2

    local min_root_bytes=$(( 256 * 1024 * 1024 ))
    local best_pref_dev=""
    local best_size_dev=""
    local best_size_bytes=0
    local cand probe vol_lc fs_bytes

    if [[ "$preferred_idx" =~ ^[0-9]+$ && "$preferred_idx" -gt 0 ]]; then
        for cand in "$@"; do
            if [[ "$cand" =~ (s|p)?${preferred_idx}$ ]]; then
                if probe="$(_rvdk_probe_ext4_superblock "$tune2fs_bin" "$cand")"; then
                    vol_lc="$(tr '[:upper:]' '[:lower:]' <<< "${probe%%|*}")"
                    fs_bytes="${probe#*|}"
                    case "$vol_lc" in
                        boot|bootfs|opi_boot|armbi_boot|efi) ;;
                        *)
                            if (( fs_bytes >= min_root_bytes )); then
                                printf '%s\n' "$cand"
                                return 0
                            fi
                            ;;
                    esac
                fi
            fi
        done
    fi

    for cand in "$@"; do
        [[ -e "$cand" ]] || continue
        if ! probe="$(_rvdk_probe_ext4_superblock "$tune2fs_bin" "$cand")"; then
            continue
        fi
        vol_lc="$(tr '[:upper:]' '[:lower:]' <<< "${probe%%|*}")"
        fs_bytes="${probe#*|}"
        case "$vol_lc" in
            boot|bootfs|opi_boot|armbi_boot|efi)
                continue
                ;;
            opi_root|armbi_root|rootfs|cloudimg-rootfs|writable|rvdk_*_root)
                if (( fs_bytes >= min_root_bytes )); then
                    best_pref_dev="$cand"
                fi
                ;;
        esac
        if (( fs_bytes >= min_root_bytes && fs_bytes > best_size_bytes )); then
            best_size_bytes="$fs_bytes"
            best_size_dev="$cand"
        fi
    done

    if [[ -n "$best_pref_dev" ]]; then
        printf '%s\n' "$best_pref_dev"
        return 0
    fi
    if [[ -n "$best_size_dev" ]]; then
        printf '%s\n' "$best_size_dev"
        return 0
    fi
    return 1
}

# Harden vendor raw ext4 superblocks & fstab before first boot on reused media
_rvdk_harden_ext4_superblock() {
    local tune2fs_bin="$1"
    local e2fsck_bin="$2"
    local debugfs_bin="$3"
    local root_slice="$4"

    [[ -n "$tune2fs_bin" && -x "$tune2fs_bin" ]] || return 0

    local sb_info=""
    sb_info="$(_rvdk_dev_priv "$root_slice" "$tune2fs_bin" -l "$root_slice" 2>/dev/null || true)"
    [[ -z "$sb_info" ]] && return 0

    local feats="" def_opts="" sb_changed="false" notes=()
    feats="$(awk -F': *' '/^Filesystem features:/ {print $2; exit}' <<< "$sb_info" || true)"
    def_opts="$(awk -F': *' '/^Default mount options:/ {print $2; exit}' <<< "$sb_info" || true)"

    if [[ -n "$feats" && " $feats " != *" metadata_csum "* && " $feats " != *" uninit_bg "* ]]; then
        if _rvdk_dev_priv "$root_slice" "$tune2fs_bin" -O uninit_bg "$root_slice" >/dev/null 2>&1; then
            sb_changed="true"
            notes+=("+uninit_bg")
        fi
    fi

    if [[ " $def_opts " == *" journal_data_writeback "* ]]; then
        if _rvdk_dev_priv "$root_slice" "$tune2fs_bin" -o ^journal_data_writeback,journal_data_ordered "$root_slice" >/dev/null 2>&1; then
            sb_changed="true"
            notes+=("data=ordered")
        fi
    fi

    if [[ -n "$debugfs_bin" && -x "$debugfs_bin" ]]; then
        local cur_fstab=""
        cur_fstab="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat /etc/fstab" "$root_slice" 2>/dev/null || true)"
        if grep -Eq '^[[:space:]]*[^#[:space:]]+[[:space:]]+/[[:space:]]+ext4[[:space:]]+[^[:space:]]*commit=[0-9]{2,}' <<< "$cur_fstab"; then
            local stripped_fstab=""
            stripped_fstab="$(_rvdk_strip_fstab_commit <<< "$cur_fstab")"
            if [[ "$stripped_fstab" != "$cur_fstab" ]]; then
                _rvdk_flash_register_cleanup
                local tmp_fstab tmp_fcmds
                tmp_fstab="$(mktemp "/tmp/rvdk_fstab.XXXXXX")"
                tmp_fcmds="$(mktemp "/tmp/rvdk_fcmds.XXXXXX")"
                _RVDK_TMPFILES+=("$tmp_fstab" "$tmp_fcmds")
                printf '%s\n' "$stripped_fstab" > "$tmp_fstab"
                cat <<EOF > "$tmp_fcmds"
rm /etc/fstab
write ${tmp_fstab} /etc/fstab
sif /etc/fstab uid 0
sif /etc/fstab gid 0
sif /etc/fstab mode 0100644
EOF
                chmod 0644 "$tmp_fstab" "$tmp_fcmds"
                if _rvdk_dev_priv "$root_slice" "$debugfs_bin" -w -f "$tmp_fcmds" "$root_slice" >/dev/null 2>&1; then
                    sb_changed="true"
                    notes+=("-commit=600")
                fi
                rm -f "$tmp_fstab" "$tmp_fcmds"
                if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                    _rvdk_untrack_tmpfile "$tmp_fstab"
                    _rvdk_untrack_tmpfile "$tmp_fcmds"
                fi
            fi
        fi
    fi

    if [[ "$sb_changed" == "true" ]]; then
        if [[ -n "$e2fsck_bin" && -x "$e2fsck_bin" ]]; then
            local e2fsck_dev="" fsck_rc=0
            e2fsck_dev="$(_rvdk_darwin_raw_dev "$root_slice")"
            log_info "Running ext4 consistency check (${e2fsck_dev})..."
            _rvdk_dev_priv "$e2fsck_dev" "$e2fsck_bin" -pf "$e2fsck_dev" >/dev/null 2>&1 || fsck_rc=$?
            if (( fsck_rc > 1 )) && [[ "$e2fsck_dev" != "$root_slice" ]]; then
                fsck_rc=0
                _rvdk_dev_priv "$root_slice" "$e2fsck_bin" -pf "$root_slice" >/dev/null 2>&1 || fsck_rc=$?
            fi
            if (( fsck_rc > 1 )); then
                log_warn "e2fsck returned ${fsck_rc} while hardening ${e2fsck_dev}; verify media health."
            fi
        fi
        log_ok "Hardened ext4 rootfs : ${root_slice} (${notes[*]})"
    fi
}

# Seed host UTC timestamp into unmounted ext4 `/usr/lib/clock-epoch` (consumed by
# systemd PID 1 `clock_apply_epoch` at t=0 even without fake-hwclock or timesyncd),
# `/etc/fake-hwclock.data`, `/var/lib/systemd/timesync/clock`, and superblock
# check-time so batteryless RISC-V SBCs boot inside the valid TLS certificate window.
_rvdk_seed_ext4_rtc_floor() {
    local debugfs_bin="$1"
    local tune2fs_bin="$2"
    local root_slice="$3"

    local now_epoch=""
    now_epoch="$(date -u +%s 2>/dev/null || echo 0)"
    [[ "$now_epoch" =~ ^[0-9]+$ ]] && (( now_epoch >= 1767225600 )) || return 0

    local utc_now ts_fmt
    utc_now="$(date -u '+%Y-%m-%d %H:%M:%S')"
    ts_fmt="$(date -u '+%Y%m%d%H%M%S')"
    local seeded="false"

    if [[ -n "$debugfs_bin" && -x "$debugfs_bin" ]]; then
        local has_etc="" has_usr_lib="" has_timesync=""
        has_etc="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /etc" "$root_slice" 2>/dev/null || true)"
        has_usr_lib="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /usr/lib" "$root_slice" 2>/dev/null || true)"
        has_timesync="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /var/lib/systemd/timesync" "$root_slice" 2>/dev/null || true)"

        if grep -q "Type: directory" <<< "$has_etc" \
           || grep -q "Type: directory" <<< "$has_usr_lib" \
           || grep -q "Type: directory" <<< "$has_timesync"; then
            _rvdk_flash_register_cleanup
            local tmp_rtc tmp_empty tmp_cmds
            tmp_rtc="$(mktemp "/tmp/rvdk_rtc.XXXXXX")"
            tmp_empty="$(mktemp "/tmp/rvdk_ts.XXXXXX")"
            tmp_cmds="$(mktemp "/tmp/rvdk_dbg.XXXXXX")"
            _RVDK_TMPFILES+=("$tmp_rtc" "$tmp_empty" "$tmp_cmds")
            printf '%s\n' "$utc_now" > "$tmp_rtc"
            : > "$tmp_empty"
            : > "$tmp_cmds"
            if grep -q "Type: directory" <<< "$has_usr_lib"; then
                cat <<EOF >> "$tmp_cmds"
rm /usr/lib/clock-epoch
write ${tmp_empty} /usr/lib/clock-epoch
sif /usr/lib/clock-epoch uid 0
sif /usr/lib/clock-epoch gid 0
sif /usr/lib/clock-epoch mode 0100644
sif /usr/lib/clock-epoch mtime ${ts_fmt}
sif /usr/lib/clock-epoch ctime ${ts_fmt}
EOF
            fi
            if grep -q "Type: directory" <<< "$has_etc"; then
                cat <<EOF >> "$tmp_cmds"
rm /etc/fake-hwclock.data
write ${tmp_rtc} /etc/fake-hwclock.data
sif /etc/fake-hwclock.data uid 0
sif /etc/fake-hwclock.data gid 0
sif /etc/fake-hwclock.data mode 0100644
sif /etc/fake-hwclock.data mtime ${ts_fmt}
sif /etc/fake-hwclock.data ctime ${ts_fmt}
EOF
            fi
            if grep -q "Type: directory" <<< "$has_timesync"; then
                local ts_uid="0" ts_gid="0"
                ts_uid="$(awk '{for(i=1;i<=NF;i++) if($i=="User:") {print $(i+1); exit}}' <<< "$has_timesync" | tr -dc '0-9' || true)"
                ts_gid="$(awk '{for(i=1;i<=NF;i++) if($i=="Group:") {print $(i+1); exit}}' <<< "$has_timesync" | tr -dc '0-9' || true)"
                [[ "$ts_uid" =~ ^[0-9]+$ ]] || ts_uid="0"
                [[ "$ts_gid" =~ ^[0-9]+$ ]] || ts_gid="0"
                cat <<EOF >> "$tmp_cmds"
rm /var/lib/systemd/timesync/clock
write ${tmp_empty} /var/lib/systemd/timesync/clock
sif /var/lib/systemd/timesync/clock uid ${ts_uid}
sif /var/lib/systemd/timesync/clock gid ${ts_gid}
sif /var/lib/systemd/timesync/clock mode 0100644
sif /var/lib/systemd/timesync/clock mtime ${ts_fmt}
sif /var/lib/systemd/timesync/clock ctime ${ts_fmt}
EOF
            fi
            chmod 0644 "$tmp_rtc" "$tmp_empty" "$tmp_cmds"
            if _rvdk_dev_priv "$root_slice" "$debugfs_bin" -w -f "$tmp_cmds" "$root_slice" >/dev/null 2>&1; then
                seeded="true"
            fi
            rm -f "$tmp_rtc" "$tmp_empty" "$tmp_cmds"
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "$tmp_rtc"
                _rvdk_untrack_tmpfile "$tmp_empty"
                _rvdk_untrack_tmpfile "$tmp_cmds"
            fi
        fi
    fi

    if [[ -n "$tune2fs_bin" && -x "$tune2fs_bin" ]]; then
        if _rvdk_dev_priv "$root_slice" "$tune2fs_bin" -T now "$root_slice" >/dev/null 2>&1; then
            seeded="true"
        fi
    fi

    if [[ "$seeded" == "true" ]]; then
        log_ok "Seeded cold-RTC floor: ${root_slice} -> ${utc_now} UTC"
    fi
}

_rvdk_resolve_ssh_pubkey() {
    local spec="$1"
    local real_home="$2"
    local resolved=""

    if [[ "$spec" == "auto" ]]; then
        local cand
        for cand in \
            "${real_home}/.ssh/id_ed25519.pub" \
            "${real_home}/.ssh/id_rsa.pub" \
            "${real_home}/.ssh/id_ecdsa.pub"; do
            if [[ -f "$cand" && -r "$cand" ]]; then
                resolved="$cand"
                break
            fi
        done
        if [[ -z "$resolved" ]]; then
            log_fatal "Option '--ssh-key auto' found no readable public key in ${real_home}/.ssh/{id_ed25519,id_rsa,id_ecdsa}.pub. Pass --ssh-key /path/to/key.pub."
        fi
    else
        resolved="${spec/#\~/$real_home}"
        if [[ ! -f "$resolved" || ! -r "$resolved" ]]; then
            log_fatal "SSH public key file not found or unreadable: ${resolved}"
        fi
    fi

    if ! python3 - "$resolved" <<'PY'
import re, sys

key_re = re.compile(
    r"^(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\s+[A-Za-z0-9+/=]{20,}(?:\s+.*)?$"
)
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    lines = fh.read().splitlines()

valid = 0
for raw in lines:
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    if "PRIVATE KEY" in line:
        sys.stderr.write("Refusing to inject a PRIVATE key file! Pass a public key (.pub) instead.\n")
        sys.exit(2)
    if key_re.match(line):
        valid += 1

if valid == 0:
    sys.stderr.write("No valid OpenSSH public key lines found.\n")
    sys.exit(1)
PY
    then
        log_fatal "Invalid SSH public key file: ${resolved} (expected OpenSSH .pub file)."
    fi

    printf '%s\n' "$resolved"
}

# Patch a cloud-init #cloud-config user-data file to disable chpasswd forced expiry
# (sp_lstchg=0) while preserving factory credentials for local UART/sudo recovery.
# Exits 0 if modified, 3 if no forced expiry needed updating.
_rvdk_patch_cloud_init_userdata_expire() {
    local in_file="$1"
    local out_file="$2"
    [[ -r "$in_file" ]] || return 3

    local rc=0
    python3 - "$in_file" "$out_file" <<'PY' || rc=$?
import re
import sys

in_path, out_path = sys.argv[1], sys.argv[2]
raw = open(in_path, "r", encoding="utf-8", errors="replace").read()
stripped = raw.lstrip("\ufeff \t\r\n")
if not stripped.startswith("#cloud-config"):
    sys.exit(3)

newline = "\r\n" if "\r\n" in raw else "\n"
lines = raw.splitlines()
changed = False

# Helper for flow-style chpasswd: { ... }
flow_re = re.compile(r"^(\s*chpasswd\s*:\s*)\{(.*)\}(\s*(?:#.*)?)$")
block_re = re.compile(r"^(\s*)chpasswd\s*:\s*(?:#.*)?$")
expire_flow_re = re.compile(r"(\bexpire\s*:\s*)(true|yes|on|false|no|off)\b", re.IGNORECASE)
expire_line_re = re.compile(r"^(\s*expire\s*:\s*)(true|yes|on|false|no|off)(\s*(?:#.*)?)$", re.IGNORECASE)
password_top_re = re.compile(r"^password\s*:", re.IGNORECASE)

found_chpasswd = False
has_top_password = any(password_top_re.match(ln) for ln in lines)

i = 0
out_lines: list[str] = []
while i < len(lines):
    ln = lines[i]
    m_flow = flow_re.match(ln)
    if m_flow:
        found_chpasswd = True
        prefix, body, suffix = m_flow.group(1), m_flow.group(2), m_flow.group(3)
        m_exp = expire_flow_re.search(body)
        if m_exp:
            if m_exp.group(2).lower() in ("true", "yes", "on"):
                new_body = expire_flow_re.sub(r"\1false", body, count=1)
                ln = f"{prefix}{{{new_body}}}{suffix}"
                changed = True
        else:
            inner = body.strip()
            new_body = f" expire: false, {inner} " if inner else " expire: false "
            ln = f"{prefix}{{{new_body}}}{suffix}"
            changed = True
        out_lines.append(ln)
        i += 1
        continue

    m_blk = block_re.match(ln)
    if m_blk:
        found_chpasswd = True
        base_indent = len(m_blk.group(1))
        out_lines.append(ln)
        i += 1
        block_lines: list[str] = []
        while i < len(lines):
            cur = lines[i]
            if cur.strip() == "" or cur.lstrip().startswith("#"):
                block_lines.append(cur)
                i += 1
                continue
            cur_indent = len(cur) - len(cur.lstrip(" "))
            if cur_indent <= base_indent:
                break
            block_lines.append(cur)
            i += 1

        # Determine direct child indentation inside chpasswd: block
        child_indent: int | None = None
        for cur in block_lines:
            if cur.strip() == "" or cur.lstrip().startswith("#"):
                continue
            ci = len(cur) - len(cur.lstrip(" "))
            if child_indent is None or ci < child_indent:
                child_indent = ci
        if child_indent is None:
            child_indent = base_indent + 2

        saw_expire = False
        patched_block: list[str] = []
        in_scalar_block = False
        scalar_parent_indent = -1
        for cur in block_lines:
            if cur.strip() == "" or cur.lstrip().startswith("#"):
                patched_block.append(cur)
                continue
            ci = len(cur) - len(cur.lstrip(" "))
            if in_scalar_block:
                if ci > scalar_parent_indent:
                    patched_block.append(cur)
                    continue
                in_scalar_block = False

            if ci == child_indent:
                m_el = expire_line_re.match(cur)
                if m_el:
                    saw_expire = True
                    if m_el.group(2).lower() in ("true", "yes", "on"):
                        cur = f"{m_el.group(1)}false{m_el.group(3)}"
                        changed = True
                elif re.match(r"^\s*[A-Za-z0-9_-]+\s*:\s*[|>][+-]?\s*(?:#.*)?$", cur):
                    in_scalar_block = True
                    scalar_parent_indent = ci
            patched_block.append(cur)

        if not saw_expire:
            patched_block.insert(0, (" " * child_indent) + "expire: false")
            changed = True

        out_lines.extend(patched_block)
        continue

    out_lines.append(ln)
    i += 1

if not found_chpasswd and has_top_password:
    out_lines.extend(["chpasswd:", "  expire: false"])
    changed = True

if not changed:
    sys.exit(3)

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(newline.join(out_lines) + newline)
PY
    return "$rc"
}

# Best-effort offline patch of a FAT/vfat CIDATA NoCloud partition on the flashed media
# so cloud-init's cc_set_passwords never invokes `passwd -e` (zero boot race window).
_rvdk_seed_cidata_unexpire() {
    local os_type="$1"
    local block_dev="$2"
    shift 2
    local -a parts=("$@")
    (( ${#parts[@]} > 0 )) || return 0

    _rvdk_flash_register_cleanup
    local part=""
    for part in "${parts[@]}"; do
        [[ -n "$part" && -e "$part" ]] || continue

        local is_cidata="false"
        if [[ "$os_type" == "Darwin" ]]; then
            local dinfo="" vol_lbl="" fs_pers="" fs_bundle=""
            dinfo="$(diskutil info "$part" 2>/dev/null || true)"
            vol_lbl="$(awk -F: '/Volume Name:/ {sub(/^[ \t]+/, "", $2); print tolower($2); exit}' <<< "$dinfo")"
            fs_pers="$(awk -F: '/File System Personality:/ {sub(/^[ \t]+/, "", $2); print tolower($2); exit}' <<< "$dinfo")"
            fs_bundle="$(awk -F: '/Type \(Bundle\):/ {sub(/^[ \t]+/, "", $2); print tolower($2); exit}' <<< "$dinfo")"
            if [[ "$vol_lbl" == "cidata" && ( "$fs_bundle" == "msdos" || "$fs_pers" == *fat* ) ]]; then
                is_cidata="true"
            fi
        else
            local lbl="" fstype=""
            lbl="$(_rvdk_run_priv blkid -s LABEL -o value "$part" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            fstype="$(_rvdk_run_priv blkid -s TYPE -o value "$part" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            if [[ "$lbl" == "cidata" && ( "$fstype" == "vfat" || "$fstype" == "msdos" || "$fstype" == "fat" ) ]]; then
                is_cidata="true"
            fi
        fi

        [[ "$is_cidata" == "true" ]] || continue

        _RVDK_FLASH_TMP_MNT="$(mktemp -d "/tmp/rvdk_cidata.XXXXXX")"
        local mounted="false"
        if [[ "$os_type" == "Darwin" ]]; then
            diskutil unmount "$part" >/dev/null 2>&1 || true
            if _rvdk_dev_priv "$part" mount_msdos -o nobrowse "$part" "$_RVDK_FLASH_TMP_MNT" >/dev/null 2>&1; then
                mounted="true"
            fi
        else
            if _rvdk_run_priv mount "$part" "$_RVDK_FLASH_TMP_MNT" >/dev/null 2>&1; then
                mounted="true"
            fi
        fi

        if [[ "$mounted" != "true" ]]; then
            rmdir "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
            _RVDK_FLASH_TMP_MNT=""
            continue
        fi

        local canon_mnt=""
        canon_mnt="$(readlink -f "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true)"
        local ud_name="" ud_path="" canon_ud=""
        for ud_name in user-data user-data.txt; do
            ud_path="${_RVDK_FLASH_TMP_MNT}/${ud_name}"
            [[ ! -L "$ud_path" && -f "$ud_path" ]] || continue
            canon_ud="$(readlink -f "$ud_path" 2>/dev/null || true)"
            [[ -n "$canon_mnt" && -n "$canon_ud" && "$canon_ud" == "${canon_mnt}/"* ]] || continue

            local old_umask tmp_ud_in tmp_ud_out patch_rc=0
            old_umask="$(umask)"
            umask 077
            tmp_ud_in="$(mktemp "/tmp/rvdk_cidata_in.XXXXXX")"
            tmp_ud_out="$(mktemp "/tmp/rvdk_cidata_out.XXXXXX")"
            _RVDK_TMPFILES+=("$tmp_ud_in" "$tmp_ud_out")
            umask "$old_umask"

            if _rvdk_run_priv cat "$canon_ud" > "$tmp_ud_in" 2>/dev/null; then
                _rvdk_patch_cloud_init_userdata_expire "$tmp_ud_in" "$tmp_ud_out" || patch_rc=$?
                if (( patch_rc == 0 )) && [[ -s "$tmp_ud_out" ]]; then
                    if _rvdk_run_priv tee "$canon_ud" < "$tmp_ud_out" >/dev/null 2>&1; then
                        log_ok "Cleared CIDATA chpasswd forced-expiry (${part}:/${ud_name})"
                    fi
                fi
            fi

            rm -f "$tmp_ud_in" "$tmp_ud_out"
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "$tmp_ud_in"
                _rvdk_untrack_tmpfile "$tmp_ud_out"
            fi
        done

        sync
        if [[ "$os_type" == "Darwin" ]]; then
            diskutil unmount "$_RVDK_FLASH_TMP_MNT" >/dev/null 2>&1 || _rvdk_dev_priv "$part" umount "$_RVDK_FLASH_TMP_MNT" >/dev/null 2>&1 || true
        else
            _rvdk_run_priv umount "$_RVDK_FLASH_TMP_MNT" >/dev/null 2>&1 || true
        fi
        rmdir "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
        _RVDK_FLASH_TMP_MNT=""
    done

    if [[ "$os_type" == "Darwin" ]]; then
        _rvdk_darwin_unmount_disk "$block_dev" "true" || true
    fi
    return 0
}

# Offline ext4 SSH pre-seeding via debugfs (works on macOS + Linux without mounting):
#   1. Injects validated OpenSSH public key(s) into <home>/.ssh/authorized_keys (0700/0600)
#   2. Clears forced password expiry (sp_lstchg == 0 -> today UTC epoch day) in /etc/shadow
#      so first SSH login never triggers OpenSSH ControlMaster force_pwchange loops
#   3. Drops /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf to lock network SSH to pubkey-only
#      while preserving local sudo / serial UART recovery until Day-0 bootstrap provisions admin accounts.
_rvdk_seed_ext4_ssh_access() {
    local debugfs_bin="$1"
    local root_slice="$2"
    local ssh_key_file="$3"
    local ssh_user_hint="${4:-}"

    [[ -n "$ssh_key_file" ]] || return 0
    if [[ -z "$debugfs_bin" || ! -x "$debugfs_bin" ]]; then
        log_warn "debugfs not available; skipping offline --ssh-key pre-seeding on ${root_slice}."
        return 1
    fi

    local passwd_raw=""
    passwd_raw="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat /etc/passwd" "$root_slice" 2>/dev/null || true)"
    if [[ -z "$passwd_raw" ]]; then
        log_warn "Unable to read /etc/passwd from ${root_slice}; skipping offline --ssh-key pre-seeding."
        return 1
    fi

    local user_spec=""
    if ! user_spec="$(RVDK_SSH_PASSWD="$passwd_raw" python3 - "$ssh_user_hint" <<'PY'
import os, re, sys

hint = sys.argv[1].strip()
entries = []
for raw in os.environ.get("RVDK_SSH_PASSWD", "").splitlines():
    parts = raw.split(":")
    if len(parts) < 6:
        continue
    name, _, uid_s, gid_s, _, home = parts[:6]
    if not uid_s.isdigit() or not gid_s.isdigit():
        continue
    entries.append((name, int(uid_s), int(gid_s), home))

chosen = None
if hint:
    for e in entries:
        if e[0] == hint:
            chosen = e
            break
    if chosen is None:
        # On cloud-init images, the default non-root user (e.g. 'ubuntu') is created on first boot.
        for e in entries:
            if e[0] == "root" and e[1] == 0:
                chosen = e
                break
        if chosen is None:
            sys.stderr.write(f"Requested --ssh-user '{hint}' not found in target /etc/passwd.\n")
            sys.exit(2)
else:
    for e in entries:
        if e[0] == "ubuntu" and e[1] >= 1000 and e[3].startswith("/home/"):
            chosen = e
            break
    if chosen is None:
        for e in entries:
            if e[1] == 1000 and e[3].startswith("/home/"):
                chosen = e
                break
    if chosen is None:
        for e in entries:
            if e[0] == "root" and e[1] == 0:
                chosen = e
                break

if chosen is None:
    sys.stderr.write("Could not resolve a target SSH user in /etc/passwd.\n")
    sys.exit(1)

name, uid, gid, home = chosen
if not re.match(r"^/(?:home/[A-Za-z0-9._-]+|root)$", home):
    sys.stderr.write(f"Refusing unsafe home directory '{home}' for user '{name}'.\n")
    sys.exit(3)

print(f"{name}|{uid}|{gid}|{home}")
PY
)"; then
        log_warn "Skipping offline --ssh-key pre-seeding on ${root_slice}: could not resolve target account."
        return 1
    fi

    local target_user="" target_uid="" target_gid="" target_home=""
    IFS='|' read -r target_user target_uid target_gid target_home <<< "$user_spec"

    _rvdk_flash_register_cleanup
    local old_umask
    old_umask="$(umask)"
    umask 077

    local tmp_ak tmp_shadow_in tmp_shadow tmp_sshd tmp_cloud tmp_dropin tmp_cmds
    tmp_ak="$(mktemp "/tmp/rvdk_ak.XXXXXX")"
    tmp_shadow_in="$(mktemp "/tmp/rvdk_shadow_in.XXXXXX")"
    tmp_shadow="$(mktemp "/tmp/rvdk_shadow.XXXXXX")"
    tmp_sshd="$(mktemp "/tmp/rvdk_sshd.XXXXXX")"
    tmp_cloud="$(mktemp "/tmp/rvdk_cloud_ssh.XXXXXX")"
    tmp_dropin="$(mktemp "/tmp/rvdk_ci_dropin.XXXXXX")"
    tmp_cmds="$(mktemp "/tmp/rvdk_ssh_dbg.XXXXXX")"
    _RVDK_TMPFILES+=("$tmp_ak" "$tmp_shadow_in" "$tmp_shadow" "$tmp_sshd" "$tmp_cloud" "$tmp_dropin" "$tmp_cmds")
    umask "$old_umask"

    local ak_path="${target_home}/.ssh/authorized_keys"
    local existing_ak=""
    existing_ak="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat ${ak_path}" "$root_slice" 2>/dev/null || true)"

    if ! RVDK_SSH_EXISTING_AK="$existing_ak" python3 - "$ssh_key_file" "$tmp_ak" <<'PY'
import os, re, sys

key_re = re.compile(
    r"^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\s+([A-Za-z0-9+/=]{20,})(?:\s+.*)?$"
)
existing_lines = [ln.rstrip("\r\n") for ln in os.environ.get("RVDK_SSH_EXISTING_AK", "").splitlines() if ln.strip()]
seen = set()
merged = []
for ln in existing_lines:
    m = key_re.match(ln.strip())
    if m:
        sig = (m.group(1), m.group(2))
        if sig in seen:
            continue
        seen.add(sig)
    merged.append(ln)

added = 0
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = key_re.match(line)
        if not m:
            continue
        sig = (m.group(1), m.group(2))
        if sig not in seen:
            seen.add(sig)
            merged.append(line)
            added += 1

if not merged:
    sys.exit(1)

with open(sys.argv[2], "w", encoding="utf-8") as out:
    out.write("\n".join(merged) + "\n")
PY
    then
        rm -f "$tmp_ak" "$tmp_shadow_in" "$tmp_shadow" "$tmp_sshd" "$tmp_cloud" "$tmp_dropin" "$tmp_cmds"
        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
            _rvdk_untrack_tmpfile "$tmp_ak"
            _rvdk_untrack_tmpfile "$tmp_shadow_in"
            _rvdk_untrack_tmpfile "$tmp_shadow"
            _rvdk_untrack_tmpfile "$tmp_sshd"
            _rvdk_untrack_tmpfile "$tmp_cloud"
            _rvdk_untrack_tmpfile "$tmp_dropin"
            _rvdk_untrack_tmpfile "$tmp_cmds"
        fi
        log_warn "Failed to build authorized_keys payload from ${ssh_key_file}."
        return 1
    fi

    : > "$tmp_cmds"
    local stat_home="" stat_ssh_dir="" stat_parent=""
    if [[ "$target_home" == /home/* ]]; then
        stat_parent="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /home" "$root_slice" 2>/dev/null || true)"
        if ! grep -q "Type: directory" <<< "$stat_parent"; then
            cat <<EOF >> "$tmp_cmds"
mkdir /home
sif /home uid 0
sif /home gid 0
sif /home mode 040755
EOF
        fi
    fi

    stat_home="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat ${target_home}" "$root_slice" 2>/dev/null || true)"
    if ! grep -q "Type: directory" <<< "$stat_home"; then
        local home_mode="040755"
        [[ "$target_home" == "/root" ]] && home_mode="040700"
        cat <<EOF >> "$tmp_cmds"
mkdir ${target_home}
sif ${target_home} uid ${target_uid}
sif ${target_home} gid ${target_gid}
sif ${target_home} mode ${home_mode}
EOF
    fi

    stat_ssh_dir="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat ${target_home}/.ssh" "$root_slice" 2>/dev/null || true)"
    if ! grep -q "Type: directory" <<< "$stat_ssh_dir"; then
        printf 'mkdir %s/.ssh\n' "$target_home" >> "$tmp_cmds"
    fi
    cat <<EOF >> "$tmp_cmds"
sif ${target_home}/.ssh uid ${target_uid}
sif ${target_home}/.ssh gid ${target_gid}
sif ${target_home}/.ssh mode 040700
rm ${ak_path}
write ${tmp_ak} ${ak_path}
sif ${ak_path} uid ${target_uid}
sif ${ak_path} gid ${target_gid}
sif ${ak_path} mode 0100600
EOF

    local -a actions=("authorized_keys")

    local flash_epoch_day=""
    flash_epoch_day="$(python3 -c 'import time; d = int(time.time()) // 86400; print(d if d >= 20000 else 20500)')"
    [[ "$flash_epoch_day" =~ ^[0-9]+$ ]] || flash_epoch_day="20500"

    # Clear forced password expiry (sp_lstchg == 0) in /etc/shadow for target_user
    local stat_shadow=""
    if _rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat /etc/shadow" "$root_slice" > "$tmp_shadow_in" 2>/dev/null && [[ -s "$tmp_shadow_in" ]]; then
        local shadow_rc=0
        python3 - "$target_user" "$tmp_shadow_in" "$tmp_shadow" "$flash_epoch_day" <<'PY' || shadow_rc=$?
import sys

target = sys.argv[1]
today_days = sys.argv[4]
with open(sys.argv[2], "r", encoding="utf-8", errors="replace") as in_fh:
    lines = in_fh.read().splitlines()
changed = False
out_lines = []
for line in lines:
    parts = line.split(":")
    if len(parts) >= 3 and parts[0] == target and parts[2] in ("", "0"):
        parts[2] = today_days
        line = ":".join(parts)
        changed = True
    out_lines.append(line)

if not changed:
    sys.exit(3)

with open(sys.argv[3], "w", encoding="utf-8") as fh:
    fh.write("\n".join(out_lines) + "\n")
PY
        if (( shadow_rc == 0 )); then
            stat_shadow="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /etc/shadow" "$root_slice" 2>/dev/null || true)"
            local sh_uid="0" sh_gid="42"
            sh_uid="$(awk '{for(i=1;i<=NF;i++) if($i=="User:") {print $(i+1); exit}}' <<< "$stat_shadow" | tr -dc '0-9' || true)"
            sh_gid="$(awk '{for(i=1;i<=NF;i++) if($i=="Group:") {print $(i+1); exit}}' <<< "$stat_shadow" | tr -dc '0-9' || true)"
            [[ "$sh_uid" =~ ^[0-9]+$ ]] || sh_uid="0"
            [[ "$sh_gid" =~ ^[0-9]+$ ]] || sh_gid="42"
            cat <<EOF >> "$tmp_cmds"
rm /etc/shadow
write ${tmp_shadow} /etc/shadow
sif /etc/shadow uid ${sh_uid}
sif /etc/shadow gid ${sh_gid}
sif /etc/shadow mode 0100640
EOF
            actions+=("shadow-expiry-cleared")
        fi
    fi

    # Lock network SSH to pubkey-only via /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf
    local stat_sshd_d=""
    stat_sshd_d="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /etc/ssh/sshd_config.d" "$root_slice" 2>/dev/null || true)"
    if grep -q "Type: directory" <<< "$stat_sshd_d"; then
        {
            printf '# Provisioned offline by RVDK flasher (--ssh-key)\n'
            printf '# Keeps factory password off the network while preserving local sudo/UART recovery.\n'
            printf 'PubkeyAuthentication yes\n'
            printf 'PasswordAuthentication no\n'
            printf 'KbdInteractiveAuthentication no\n'
            if [[ "$target_user" == "root" ]]; then
                printf 'PermitRootLogin prohibit-password\n'
            fi
        } > "$tmp_sshd"
        cat <<EOF >> "$tmp_cmds"
rm /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf
write ${tmp_sshd} /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf
sif /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf uid 0
sif /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf gid 0
sif /etc/ssh/sshd_config.d/00-rvdk-flash-keyonly.conf mode 0100644
EOF
        actions+=("sshd-keyonly")
    fi

    # Cloud-init images (e.g., Ubuntu 24.04 with CIDATA NoCloud seed) create the default
    # non-root user (such as 'ubuntu') on first boot and run `set-passwords` in
    # `cloud-config.service` (which may apply CIDATA `chpasswd: { expire: True }`).
    # Drop /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg so cloud-init injects the SSH key into its
    # default user, patch any ext4-embedded NoCloud seed user-data, and install a self-cleaning
    # ExecStartPost/ExecStopPost drop-in on the stage running set-passwords (cloud-config.service)
    # using a literal epoch day (zero systemd % specifier or $ variable expansion hazards).
    local -a tmp_nocloud_files=()
    local stat_cloud_d=""
    stat_cloud_d="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /etc/cloud/cloud.cfg.d" "$root_slice" 2>/dev/null || true)"
    if grep -q "Type: directory" <<< "$stat_cloud_d"; then
        local cloud_cfg_raw="" cloud_default_user="ubuntu" ci_pw_unit="cloud-config.service"
        cloud_cfg_raw="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat /etc/cloud/cloud.cfg" "$root_slice" 2>/dev/null || true)"
        if [[ -n "$cloud_cfg_raw" ]]; then
            local parsed_meta="" parsed_cdu="" parsed_unit=""
            parsed_meta="$(RVDK_CLOUD_CFG="$cloud_cfg_raw" python3 - <<'PY'
import os, re

txt = os.environ.get("RVDK_CLOUD_CFG", "")
m = re.search(r"default_user:\s*\n(?:\s+#.*\n)*\s+name:\s*([a-z_][a-z0-9_-]{0,31})\b", txt)
user = m.group(1) if m else ""

stage_to_unit = {
    "cloud_init_modules": "cloud-init.service",
    "cloud_config_modules": "cloud-config.service",
    "cloud_final_modules": "cloud-final.service",
}
unit = "cloud-config.service"
cur_stage = ""
for raw in txt.splitlines():
    st = raw.strip()
    if not st or st.startswith("#"):
        continue
    if not raw.startswith((" ", "\t")):
        cur_stage = st.split(":", 1)[0].strip() if ":" in st else ""
        continue
    if cur_stage in stage_to_unit and re.match(r"^-\s*(?:\[\s*)?set[-_]passwords\b", st):
        unit = stage_to_unit[cur_stage]
        break

print(f"{user}|{unit}")
PY
)"
            IFS='|' read -r parsed_cdu parsed_unit <<< "$parsed_meta"
            [[ -n "$parsed_cdu" ]] && cloud_default_user="$parsed_cdu"
            [[ -n "$parsed_unit" ]] && ci_pw_unit="$parsed_unit"
        fi
        if [[ -n "$ssh_user_hint" && "$ssh_user_hint" != "root" ]]; then
            cloud_default_user="$ssh_user_hint"
        fi

        python3 - "$ssh_key_file" "$tmp_cloud" "$ssh_user_hint" <<'PY'
import json, re, sys

key_re = re.compile(
    r"^(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\s+[A-Za-z0-9+/=]{20,}(?:\s+.*)?$"
)
keys = []
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.strip()
        if line and not line.startswith("#") and key_re.match(line):
            keys.append(line)

lines = [
    "#cloud-config",
    "# Provisioned offline by RVDK flasher (--ssh-key)",
    "ssh_authorized_keys:",
]
for k in keys:
    lines.append(f"  - {json.dumps(k)}")
lines.extend([
    "chpasswd:",
    "  expire: false",
])
if sys.argv[3].strip() == "root":
    lines.append("disable_root: false")

with open(sys.argv[2], "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
        cat <<EOF >> "$tmp_cmds"
rm /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg
write ${tmp_cloud} /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg
sif /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg uid 0
sif /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg gid 0
sif /etc/cloud/cloud.cfg.d/99-rvdk-ssh.cfg mode 0100644
EOF
        actions+=("cloud-init-ssh")

        # Patch any ext4-embedded NoCloud user-data seeds so cc_set_passwords never expires the password
        local nc_path="" nc_stat=""
        for nc_path in /var/lib/cloud/seed/nocloud/user-data /var/lib/cloud/seed/nocloud-net/user-data; do
            nc_stat="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat ${nc_path}" "$root_slice" 2>/dev/null || true)"
            grep -q "Type: regular" <<< "$nc_stat" || continue
            local tmp_nc_in tmp_nc_out nc_rc=0
            old_umask="$(umask)"
            umask 077
            tmp_nc_in="$(mktemp "/tmp/rvdk_nc_in.XXXXXX")"
            tmp_nc_out="$(mktemp "/tmp/rvdk_nc_out.XXXXXX")"
            _RVDK_TMPFILES+=("$tmp_nc_in" "$tmp_nc_out")
            tmp_nocloud_files+=("$tmp_nc_in" "$tmp_nc_out")
            umask "$old_umask"
            if _rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "cat ${nc_path}" "$root_slice" > "$tmp_nc_in" 2>/dev/null && [[ -s "$tmp_nc_in" ]]; then
                _rvdk_patch_cloud_init_userdata_expire "$tmp_nc_in" "$tmp_nc_out" || nc_rc=$?
                if (( nc_rc == 0 )) && [[ -s "$tmp_nc_out" ]]; then
                    cat <<EOF >> "$tmp_cmds"
rm ${nc_path}
write ${tmp_nc_out} ${nc_path}
sif ${nc_path} uid 0
sif ${nc_path} gid 0
sif ${nc_path} mode 0100644
EOF
                    actions+=("nocloud-unexpire")
                fi
            fi
        done

        local stat_sysd=""
        stat_sysd="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat /etc/systemd/system" "$root_slice" 2>/dev/null || true)"
        if grep -q "Type: directory" <<< "$stat_sysd"; then
            local dropin_dir="/etc/systemd/system/${ci_pw_unit}.d"
            local dropin_path="${dropin_dir}/99-rvdk-ssh-unexpire.conf"
            local stat_ci_d=""
            stat_ci_d="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat ${dropin_dir}" "$root_slice" 2>/dev/null || true)"
            if ! grep -q "Type: directory" <<< "$stat_ci_d"; then
                cat <<EOF >> "$tmp_cmds"
mkdir ${dropin_dir}
sif ${dropin_dir} uid 0
sif ${dropin_dir} gid 0
sif ${dropin_dir} mode 040755
EOF
            fi
            cat <<EOF > "$tmp_dropin"
# Provisioned offline by RVDK flasher (--ssh-key)
# Clears CIDATA chpasswd forced-expiry right after ${ci_pw_unit} (set-passwords) and self-cleans.
[Service]
ExecStartPost=-/bin/sh -c '[ -f ${dropin_path} ] || exit 0; id "${cloud_default_user}" >/dev/null 2>&1 && chage -d ${flash_epoch_day} "${cloud_default_user}" 2>/dev/null || true; rm -f ${dropin_path}'
ExecStopPost=-/bin/sh -c '[ -f ${dropin_path} ] || exit 0; id "${cloud_default_user}" >/dev/null 2>&1 && chage -d ${flash_epoch_day} "${cloud_default_user}" 2>/dev/null || true; rm -f ${dropin_path}'
EOF
            cat <<EOF >> "$tmp_cmds"
rm ${dropin_path}
write ${tmp_dropin} ${dropin_path}
sif ${dropin_path} uid 0
sif ${dropin_path} gid 0
sif ${dropin_path} mode 0100644
EOF
            if [[ "$ci_pw_unit" != "cloud-init.service" ]]; then
                local legacy_dropin="/etc/systemd/system/cloud-init.service.d/99-rvdk-ssh-unexpire.conf"
                local stat_legacy=""
                stat_legacy="$(_rvdk_dev_priv "$root_slice" "$debugfs_bin" -R "stat ${legacy_dropin}" "$root_slice" 2>/dev/null || true)"
                if grep -q "Type: regular" <<< "$stat_legacy"; then
                    printf 'rm %s\n' "$legacy_dropin" >> "$tmp_cmds"
                fi
            fi
            actions+=("cloud-init-unexpire")
        fi
    fi

    local dbg_rc=0
    _rvdk_dev_priv "$root_slice" "$debugfs_bin" -w -f "$tmp_cmds" "$root_slice" >/dev/null 2>&1 || dbg_rc=$?

    rm -f "$tmp_ak" "$tmp_shadow_in" "$tmp_shadow" "$tmp_sshd" "$tmp_cloud" "$tmp_dropin" "$tmp_cmds"
    if (( ${#tmp_nocloud_files[@]} > 0 )); then
        rm -f "${tmp_nocloud_files[@]}"
    fi
    if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
        _rvdk_untrack_tmpfile "$tmp_ak"
        _rvdk_untrack_tmpfile "$tmp_shadow_in"
        _rvdk_untrack_tmpfile "$tmp_shadow"
        _rvdk_untrack_tmpfile "$tmp_sshd"
        _rvdk_untrack_tmpfile "$tmp_cloud"
        _rvdk_untrack_tmpfile "$tmp_dropin"
        _rvdk_untrack_tmpfile "$tmp_cmds"
        local _ncf=""
        for _ncf in "${tmp_nocloud_files[@]}"; do
            _rvdk_untrack_tmpfile "$_ncf"
        done
    fi

    if (( dbg_rc != 0 )); then
        log_warn "Offline --ssh-key debugfs update failed on ${root_slice} (rc=${dbg_rc}); verify target before first boot."
        return 1
    fi

    log_ok "Pre-seeded SSH access: ${target_user}@${root_slice} (${actions[*]})"
    return 0
}


_rvdk_flash_rewrite_target_configs() {
    local mnt_root="$1"
    local old_uuid="$2"
    local new_uuid="$3"
    local old_label="$4"
    local new_label="$5"
    local quiet="${6:-false}"

    local canon_root=""
    canon_root="$(readlink -f "$mnt_root" 2>/dev/null || true)"
    [[ -n "$canon_root" ]] || return 1

    local check_dir canon_dir
    for check_dir in etc boot boot/extlinux boot/boot boot/boot/extlinux boot/spacemit boot/efi boot/efi/EFI boot/efi/EFI/ubuntu boot/grub; do
        if [[ -e "${mnt_root}/${check_dir}" || -L "${mnt_root}/${check_dir}" ]]; then
            canon_dir="$(readlink -f "${mnt_root}/${check_dir}" 2>/dev/null || true)"
            if [[ -z "$canon_dir" || ( "$canon_dir" != "$canon_root" && "$canon_dir" != "${canon_root}/"* ) ]]; then
                log_err "Refusing post-flash config rewrite: /${check_dir} escapes target rootfs mount (${canon_root})."
                return 1
            fi
        fi
    done

    local -a cfg_list=(
        etc/fstab
        boot/orangepiEnv.txt
        boot/armbianEnv.txt
        boot/env_k1-x.txt
        boot/spacemit/env_k1-x.txt
        boot/extlinux/extlinux.conf
        boot/boot/extlinux/extlinux.conf
        boot/efi/extlinux.conf
        boot/efi/EFI/ubuntu/grub.cfg
        boot/grub/grub.cfg
        boot/uEnv.txt
    )

    local cfg_rel cfg_full canon_cfg
    for cfg_rel in "${cfg_list[@]}"; do
        cfg_full="${mnt_root}/${cfg_rel}"
        if [[ -L "$cfg_full" ]]; then
            log_err "Refusing post-flash config rewrite: target /${cfg_rel} is a symbolic link."
            return 1
        fi
        if [[ -e "$cfg_full" ]]; then
            canon_cfg="$(readlink -f "$cfg_full" 2>/dev/null || true)"
            canon_dir="$(readlink -f "$(dirname "$cfg_full")" 2>/dev/null || true)"
            if [[ -z "$canon_cfg" || "$canon_cfg" != "${canon_root}/"* || -z "$canon_dir" || ( "$canon_dir" != "$canon_root" && "$canon_dir" != "${canon_root}/"* ) ]]; then
                log_err "Refusing post-flash config rewrite: target /${cfg_rel} resolves outside ${canon_root}."
                return 1
            fi
        fi
    done

    for cfg_rel in "${cfg_list[@]}"; do
        cfg_full="${mnt_root}/${cfg_rel}"
        [[ ! -L "$cfg_full" && -f "$cfg_full" ]] || continue
        canon_cfg="$(readlink -f "$cfg_full" 2>/dev/null || true)"
        if [[ -z "$canon_cfg" || "$canon_cfg" != "${canon_root}/"* || ! -f "$canon_cfg" || -L "$canon_cfg" ]]; then
            return 1
        fi

        if [[ -n "$old_uuid" && -n "$new_uuid" && "$old_uuid" != "$new_uuid" ]] && _rvdk_run_priv grep -qF "$old_uuid" "$canon_cfg" 2>/dev/null; then
            local cur_cfg="" new_cfg="" cfg_dir="" cfg_tmp=""
            cur_cfg="$(_rvdk_run_priv cat "$canon_cfg" 2>/dev/null || true)"
            if [[ -n "$cur_cfg" ]]; then
                new_cfg="$(_rvdk_rewrite_literal "$old_uuid" "$new_uuid" <<< "$cur_cfg")"
                if [[ "$new_cfg" != "$cur_cfg" ]]; then
                    cfg_dir="$(dirname "$canon_cfg")"
                    cfg_tmp="$(_rvdk_run_priv mktemp "${cfg_dir}/.$(basename "$canon_cfg").rvdk.XXXXXX")"
                    _RVDK_TMPFILES+=("$cfg_tmp")
                    if printf '%s\n' "$new_cfg" | _rvdk_run_priv tee "$cfg_tmp" >/dev/null; then
                        _rvdk_run_priv chmod --reference="$canon_cfg" "$cfg_tmp" 2>/dev/null || _rvdk_run_priv chmod 0644 "$cfg_tmp" 2>/dev/null || true
                        _rvdk_run_priv mv -f "$cfg_tmp" "$canon_cfg"
                        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                            _rvdk_untrack_tmpfile "$cfg_tmp"
                        fi
                        if [[ "$quiet" != "true" ]]; then
                            log_ok "Updated root UUID in target /${cfg_rel}"
                        fi
                    else
                        _rvdk_run_priv rm -f "$cfg_tmp" 2>/dev/null || true
                        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                            _rvdk_untrack_tmpfile "$cfg_tmp"
                        fi
                        return 1
                    fi
                fi
            fi
        fi

        if [[ -n "$old_label" && -n "$new_label" && "$old_label" != "$new_label" ]] && _rvdk_run_priv grep -qF "LABEL=${old_label}" "$canon_cfg" 2>/dev/null; then
            local cur_cfg="" new_cfg="" cfg_dir="" cfg_tmp=""
            cur_cfg="$(_rvdk_run_priv cat "$canon_cfg" 2>/dev/null || true)"
            if [[ -n "$cur_cfg" ]]; then
                new_cfg="$(_rvdk_rewrite_label_token "$old_label" "$new_label" <<< "$cur_cfg")"
                if [[ "$new_cfg" != "$cur_cfg" ]]; then
                    cfg_dir="$(dirname "$canon_cfg")"
                    cfg_tmp="$(_rvdk_run_priv mktemp "${cfg_dir}/.$(basename "$canon_cfg").rvdk.XXXXXX")"
                    _RVDK_TMPFILES+=("$cfg_tmp")
                    if printf '%s\n' "$new_cfg" | _rvdk_run_priv tee "$cfg_tmp" >/dev/null; then
                        _rvdk_run_priv chmod --reference="$canon_cfg" "$cfg_tmp" 2>/dev/null || _rvdk_run_priv chmod 0644 "$cfg_tmp" 2>/dev/null || true
                        _rvdk_run_priv mv -f "$cfg_tmp" "$canon_cfg"
                        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                            _rvdk_untrack_tmpfile "$cfg_tmp"
                        fi
                        if [[ "$quiet" != "true" ]]; then
                            log_ok "Updated root LABEL in target /${cfg_rel} (${old_label} -> ${new_label})"
                        fi
                    else
                        _rvdk_run_priv rm -f "$cfg_tmp" 2>/dev/null || true
                        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                            _rvdk_untrack_tmpfile "$cfg_tmp"
                        fi
                        return 1
                    fi
                fi
            fi
        fi
    done
    return 0
}

_rvdk_flash_rollback_target_configs() {
    local root_slice="$1"
    local boot_slice="$2"
    local revert_from_uuid="$3"
    local revert_to_uuid="$4"
    local revert_from_lbl="$5"
    local revert_to_lbl="$6"

    _RVDK_FLASH_TMP_MNT="$(mktemp -d "/tmp/rvdk_postflash.XXXXXX")"
    if ! _rvdk_run_priv mount "$root_slice" "$_RVDK_FLASH_TMP_MNT"; then
        log_err "Rollback failed: unable to remount ${root_slice} to restore boot configs."
        rmdir "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
        _RVDK_FLASH_TMP_MNT=""
        return 1
    fi
    if [[ -n "$boot_slice" ]]; then
        if [[ -L "${_RVDK_FLASH_TMP_MNT}/boot" || ! -d "${_RVDK_FLASH_TMP_MNT}/boot" ]] || ! _rvdk_run_priv mount "$boot_slice" "${_RVDK_FLASH_TMP_MNT}/boot"; then
            log_err "Rollback failed: unable to remount ${boot_slice} to restore /boot configs."
            _rvdk_run_priv umount "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
            rmdir "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
            _RVDK_FLASH_TMP_MNT=""
            return 1
        fi
    fi

    local rb_ok="true"
    if ! _rvdk_flash_rewrite_target_configs "$_RVDK_FLASH_TMP_MNT" "$revert_from_uuid" "$revert_to_uuid" "$revert_from_lbl" "$revert_to_lbl" "true"; then
        log_err "Rollback failed: unable to restore original boot configs on ${root_slice}."
        rb_ok="false"
    fi
    sync
    if [[ -n "$boot_slice" ]]; then
        if ! _rvdk_run_priv umount "${_RVDK_FLASH_TMP_MNT}/boot"; then
            log_err "Rollback warning: failed to unmount ${boot_slice} cleanly."
            rb_ok="false"
        fi
    fi
    if ! _rvdk_run_priv umount "$_RVDK_FLASH_TMP_MNT"; then
        log_err "Rollback warning: failed to unmount ${root_slice} cleanly."
        rb_ok="false"
    fi
    rmdir "$_RVDK_FLASH_TMP_MNT" 2>/dev/null || true
    _RVDK_FLASH_TMP_MNT=""
    [[ "$rb_ok" == "true" ]]
}

_rvdk_flash_postprocess_raw() {
    local os_type="$1"
    local block_dev="$2"
    local root_part_hint="$3"
    local root_label="$4"
    local regen_uuid="$5"
    local emmc_boot0="$6"
    local board_arch="${7:-}"
    local ssh_key_file="${8:-}"
    local ssh_user_hint="${9:-}"

    if [[ -n "$root_label" && ! "$root_label" =~ ^[a-zA-Z0-9_.-]{1,16}$ ]]; then
        log_fatal "Invalid ext4 root label '${root_label}' (max 16 chars: [a-zA-Z0-9_.-])."
    fi

    if [[ "$os_type" == "Darwin" ]]; then
        local e2fs_sbin="" e2label_bin="" tune2fs_bin="" debugfs_bin="" e2fsck_bin=""
        if e2fs_sbin="$(_rvdk_find_macos_e2fs_dir)"; then
            e2label_bin="${e2fs_sbin}/e2label"
            tune2fs_bin="${e2fs_sbin}/tune2fs"
            debugfs_bin="${e2fs_sbin}/debugfs"
            e2fsck_bin="${e2fs_sbin}/e2fsck"
        else
            e2label_bin="$(command -v e2label || true)"
            tune2fs_bin="$(command -v tune2fs || true)"
            debugfs_bin="$(command -v debugfs || true)"
            e2fsck_bin="$(command -v e2fsck || true)"
        fi

        if [[ ! -x "$tune2fs_bin" ]]; then
            if [[ -n "$root_label" ]]; then
                log_warn "Homebrew e2fsprogs not found on macOS; skipping host e2label ('brew install e2fsprogs'). On-target 'sudo rvdk bsp' will apply '${root_label}'."
            fi
            return 0
        fi

        local slices=()
        local s_cand
        for _ in 1 2 3 4 5 6; do
            _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            slices=()
            for s_cand in "${block_dev}"s[0-9]*; do
                [[ -e "$s_cand" ]] && slices+=("$s_cand")
            done
            (( ${#slices[@]} > 0 )) && break
            sleep 1
        done

        if (( ${#slices[@]} == 0 )); then
            [[ -n "$root_label" && "$board_arch" != "riscv32" ]] && log_warn "No partition slices detected on ${block_dev} after image stream; skipping host ext4 hygiene."
            return 0
        fi

        local root_slice=""
        if ! root_slice="$(_rvdk_select_ext4_root_slice "$tune2fs_bin" "$root_part_hint" "${slices[@]}")"; then
            [[ -n "$root_label" && "$board_arch" != "riscv32" ]] && log_warn "Could not locate an ext4 rootfs slice on ${block_dev}; skipping host ext4 hygiene."
            return 0
        fi

        _rvdk_darwin_unmount_disk "$block_dev" "true" || true
        _rvdk_harden_ext4_superblock "$tune2fs_bin" "$e2fsck_bin" "$debugfs_bin" "$root_slice"

        if [[ -n "$root_label" && -x "$e2label_bin" ]]; then
            local cur_mac_lbl=""
            cur_mac_lbl="$(_rvdk_dev_priv "$root_slice" "$e2label_bin" "$root_slice" 2>/dev/null | tr -d '[:space:]' || true)"
            if [[ "$cur_mac_lbl" == "$root_label" ]]; then
                log_skip "Ext4 rootfs label already '${root_label}' on ${root_slice}"
            else
                log_warn "Skipping host e2label on macOS (${root_slice}: '${cur_mac_lbl:-<none>}' -> '${root_label}'): offline /etc/fstab & /boot/* patching is unavailable on macOS. On-target 'sudo rvdk bsp' will converge labels safely."
            fi
        fi

        _rvdk_seed_ext4_rtc_floor "$debugfs_bin" "$tune2fs_bin" "$root_slice"
        if [[ -n "$ssh_key_file" ]]; then
            _rvdk_seed_ext4_ssh_access "$debugfs_bin" "$root_slice" "$ssh_key_file" "$ssh_user_hint" || true
            _rvdk_seed_cidata_unexpire "Darwin" "$block_dev" "${slices[@]}" || true
        fi
        if [[ -n "$e2fsck_bin" && -x "$e2fsck_bin" ]]; then
            local e2fsck_dev="" fsck_rc=0
            e2fsck_dev="$(_rvdk_darwin_raw_dev "$root_slice")"
            log_info "Verifying ext4 rootfs (${e2fsck_dev})..."
            _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            _rvdk_dev_priv "$e2fsck_dev" "$e2fsck_bin" -p "$e2fsck_dev" >/dev/null 2>&1 || fsck_rc=$?
            if (( fsck_rc > 1 )) && [[ "$e2fsck_dev" != "$root_slice" ]]; then
                fsck_rc=0
                _rvdk_dev_priv "$root_slice" "$e2fsck_bin" -p "$root_slice" >/dev/null 2>&1 || fsck_rc=$?
            fi
            if (( fsck_rc > 1 )); then
                log_warn "e2fsck returned ${fsck_rc} on ${e2fsck_dev}; verify media health."
            fi
        fi
        sync
        return 0
    fi

    # Linux post-flash processing (partition re-read, UUID/PARTUUID de-collision, eMMC boot0 SPL, RTC floor, e2label)
    _rvdk_flash_register_cleanup
    _rvdk_run_priv partprobe "$block_dev" 2>/dev/null || _rvdk_run_priv blockdev --rereadpt "$block_dev" 2>/dev/null || true
    _rvdk_udev_settle

    _rvdk_flash_unmount_dev_children "$block_dev" "false"

    # De-collide MBR 32-bit disk identifier when regenerating UUID so PARTUUID (`ubootpart=`) is unique across SD & eMMC
    if [[ "$regen_uuid" == "true" ]] && command -v sfdisk >/dev/null 2>&1; then
        local pt_type=""
        pt_type="$(_rvdk_run_priv blkid -s PTTYPE -o value "$block_dev" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
        if [[ "$pt_type" == "dos" ]]; then
            local new_mbr_id=""
            new_mbr_id="0x$(od -An -N4 -tx4 /dev/urandom 2>/dev/null | tr -d '[:space:]' || printf '7276646b')"
            if _rvdk_run_priv sfdisk --disk-id "$block_dev" "$new_mbr_id" >/dev/null 2>&1; then
                _rvdk_run_priv partprobe "$block_dev" 2>/dev/null || _rvdk_run_priv blockdev --rereadpt "$block_dev" 2>/dev/null || true
                _rvdk_udev_settle
                log_ok "Assigned unique MBR disk identifier on ${block_dev}: ${new_mbr_id} (de-colliding PARTUUID)"
            fi
        fi
    fi

    local e2label_bin tune2fs_bin e2fsck_bin debugfs_bin
    e2label_bin="$(command -v e2label || echo /sbin/e2label)"
    tune2fs_bin="$(command -v tune2fs || echo /sbin/tune2fs)"
    e2fsck_bin="$(command -v e2fsck || echo /sbin/e2fsck)"
    debugfs_bin="$(command -v debugfs || echo /sbin/debugfs)"

    local linux_parts=()
    local lp_path
    while IFS= read -r lp_path; do
        [[ -n "$lp_path" && -b "$lp_path" ]] && linux_parts+=("$lp_path")
    done < <(rvdk_list_child_partitions "$block_dev")

    if (( ${#linux_parts[@]} == 0 )); then
        [[ -n "$root_label" && "$board_arch" != "riscv32" ]] && log_warn "No child partitions detected on ${block_dev}; skipping post-flash filesystem hygiene."
        return 0
    fi

    local root_slice=""
    if [[ -x "$tune2fs_bin" ]]; then
        root_slice="$(_rvdk_select_ext4_root_slice "$tune2fs_bin" "$root_part_hint" "${linux_parts[@]}" || true)"
    fi
    if [[ -z "$root_slice" ]]; then
        [[ -n "$root_label" && "$board_arch" != "riscv32" ]] && log_warn "Could not locate ext4 rootfs partition on ${block_dev}; skipping post-flash filesystem hygiene."
        return 0
    fi

    local old_uuid="" old_label=""
    old_uuid="$(_rvdk_run_priv blkid -s UUID -o value "$root_slice" 2>/dev/null || true)"
    old_label="$(_rvdk_run_priv blkid -s LABEL -o value "$root_slice" 2>/dev/null || true)"

    # Automatically trigger UUID regeneration if another block device on the host already shares old_uuid
    local uuid_collision="false"
    if [[ -n "$old_uuid" ]]; then
        local other_dev
        while IFS= read -r other_dev; do
            [[ -z "$other_dev" || "$other_dev" == "$root_slice" ]] && continue
            if _rvdk_flash_dev_in_target_set "$other_dev" "$block_dev" "${linux_parts[@]}"; then
                continue
            fi
            uuid_collision="true"
            break
        done < <(_rvdk_run_priv blkid -t "UUID=${old_uuid}" -o device 2>/dev/null || true)
    fi

    local new_uuid=""
    if [[ "$regen_uuid" == "true" || "$uuid_collision" == "true" ]]; then
        if [[ -x "$tune2fs_bin" && -x "$e2fsck_bin" ]]; then
            local fsck_rc=0
            _rvdk_run_priv "$e2fsck_bin" -pf "$root_slice" >/dev/null 2>&1 || fsck_rc=$?
            if (( fsck_rc <= 1 )); then
                new_uuid="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)"
                if [[ -z "$new_uuid" || "$new_uuid" == "$old_uuid" ]]; then
                    log_warn "Unable to generate unique UUID for ${root_slice}; preserving existing UUID."
                    new_uuid=""
                fi
            else
                log_warn "e2fsck returned ${fsck_rc} on ${root_slice}; preserving existing UUID."
                new_uuid=""
            fi
        fi
    fi

    local want_label_rewrite="false"
    if [[ -n "$old_label" && -n "$root_label" && "$old_label" != "$root_label" ]]; then
        want_label_rewrite="true"
    fi

    local need_mount="false"
    [[ -n "$new_uuid" ]] && need_mount="true"
    [[ "$emmc_boot0" == "true" && -b "${block_dev}boot0" ]] && need_mount="true"
    [[ "$want_label_rewrite" == "true" ]] && need_mount="true"

    local boot_slice=""
    if [[ "$need_mount" == "true" ]]; then
        # Detect separate /boot partition if the image uses a 2-partition layout
        local cand_p cand_lbl
        for cand_p in "${linux_parts[@]}"; do
            [[ "$cand_p" == "$root_slice" ]] && continue
            cand_lbl="$(_rvdk_run_priv blkid -s LABEL -o value "$cand_p" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            case "$cand_lbl" in
                boot|bootfs|opi_boot|armbi_boot)
                    boot_slice="$cand_p"
                    break
                    ;;
            esac
        done

        _RVDK_FLASH_TMP_MNT="$(mktemp -d "/tmp/rvdk_postflash.XXXXXX")"
        if ! _rvdk_run_priv mount "$root_slice" "$_RVDK_FLASH_TMP_MNT"; then
            log_fatal "Failed to mount flashed rootfs ${root_slice} during post-flash convergence."
        fi

        if [[ -n "$boot_slice" ]]; then
            if [[ -L "${_RVDK_FLASH_TMP_MNT}/boot" ]]; then
                log_fatal "Refusing to mount ${boot_slice}: /boot on ${root_slice} is a symbolic link."
            fi
            if [[ ! -d "${_RVDK_FLASH_TMP_MNT}/boot" ]]; then
                log_fatal "Failed to mount separate /boot partition ${boot_slice}: /boot directory missing on ${root_slice}."
            fi
            if ! _rvdk_run_priv mount "$boot_slice" "${_RVDK_FLASH_TMP_MNT}/boot"; then
                log_fatal "Failed to mount separate /boot partition ${boot_slice} during post-flash convergence."
            fi
        fi

        local rewrite_old_lbl="" rewrite_new_lbl=""
        if [[ "$want_label_rewrite" == "true" ]]; then
            rewrite_old_lbl="$old_label"
            rewrite_new_lbl="$root_label"
        fi

        if ! _rvdk_flash_rewrite_target_configs "$_RVDK_FLASH_TMP_MNT" "$old_uuid" "$new_uuid" "$rewrite_old_lbl" "$rewrite_new_lbl" "false"; then
            _rvdk_flash_rewrite_target_configs "$_RVDK_FLASH_TMP_MNT" "$new_uuid" "$old_uuid" "$rewrite_new_lbl" "$rewrite_old_lbl" "true" || true
            log_fatal "Failed to update target boot configuration files on ${root_slice}; aborted before mutating superblock."
        fi

        # SpacemiT K1/M1/Ky X1 hardware eMMC boot0 SPL provisioning (bootinfo_emmc.bin @ LBA 0 + FSBL.bin @ LBA 1)
        if [[ "$emmc_boot0" == "true" && -b "${block_dev}boot0" ]]; then
            local uboot_dir="" cand_uboot
            for cand_uboot in \
                "${_RVDK_FLASH_TMP_MNT}"/usr/lib/linux-u-boot-* \
                /usr/lib/linux-u-boot-*; do
                if [[ -f "${cand_uboot}/bootinfo_emmc.bin" && -f "${cand_uboot}/FSBL.bin" ]]; then
                    uboot_dir="$cand_uboot"
                    break
                fi
            done

            if [[ -n "$uboot_dir" ]]; then
                local boot0_dev="${block_dev}boot0"
                local boot0_sys
                boot0_sys="/sys/block/$(basename "$boot0_dev")/force_ro"
                if [[ -f "$boot0_sys" ]]; then
                    _RVDK_FLASH_BOOT0_SYS="$boot0_sys"
                    printf '0\n' | _rvdk_run_priv tee "$boot0_sys" >/dev/null
                fi
                _rvdk_run_priv dd if="${uboot_dir}/bootinfo_emmc.bin" of="$boot0_dev" bs=512 seek=0 conv=notrunc,fsync status=none
                _rvdk_run_priv dd if="${uboot_dir}/FSBL.bin" of="$boot0_dev" bs=512 seek=1 conv=notrunc,fsync status=none
                if [[ -f "$boot0_sys" ]]; then
                    printf '1\n' | _rvdk_run_priv tee "$boot0_sys" >/dev/null
                    _RVDK_FLASH_BOOT0_SYS=""
                fi
                log_ok "Programmed SpacemiT/Ky eMMC BootROM SPL (${boot0_dev} <- bootinfo_emmc.bin + FSBL.bin)"
            else
                log_warn "Could not find bootinfo_emmc.bin + FSBL.bin for ${block_dev}boot0; verify eMMC SPL before rebooting."
            fi
        fi

        sync
        if [[ -n "$boot_slice" ]]; then
            if ! _rvdk_run_priv umount "${_RVDK_FLASH_TMP_MNT}/boot"; then
                log_fatal "Failed to unmount separate /boot partition ${boot_slice} cleanly; aborting superblock mutation."
            fi
        fi
        if ! _rvdk_run_priv umount "$_RVDK_FLASH_TMP_MNT"; then
            log_fatal "Failed to unmount rootfs ${root_slice} cleanly; aborting superblock mutation."
        fi
        rmdir "$_RVDK_FLASH_TMP_MNT"
        _RVDK_FLASH_TMP_MNT=""
    fi

    if [[ -n "$new_uuid" ]]; then
        local rollback_from_lbl="" rollback_to_lbl=""
        if [[ "$want_label_rewrite" == "true" ]]; then
            rollback_from_lbl="$root_label"
            rollback_to_lbl="$old_label"
        fi
        local post_fsck_rc=0
        _rvdk_run_priv "$e2fsck_bin" -pf "$root_slice" >/dev/null 2>&1 || post_fsck_rc=$?
        if (( post_fsck_rc > 1 )); then
            log_err "Post-unmount e2fsck returned ${post_fsck_rc} on ${root_slice}; reverting rewritten boot configs."
            _rvdk_flash_rollback_target_configs "$root_slice" "$boot_slice" "$new_uuid" "$old_uuid" "$rollback_from_lbl" "$rollback_to_lbl" || true
            log_fatal "Aborted ext4 UUID update on ${root_slice} due to post-unmount e2fsck failure (rc=${post_fsck_rc})."
        fi
        if ! _rvdk_run_priv "$tune2fs_bin" -U "$new_uuid" "$root_slice" >/dev/null; then
            log_err "tune2fs -U failed on ${root_slice}; reverting rewritten boot configs."
            _rvdk_flash_rollback_target_configs "$root_slice" "$boot_slice" "$new_uuid" "$old_uuid" "$rollback_from_lbl" "$rollback_to_lbl" || true
            log_fatal "Aborted ext4 UUID update on ${root_slice} after tune2fs -U failure."
        fi
        log_ok "Assigned unique ext4 UUID on ${root_slice}: ${new_uuid} (preventing SD/eMMC UUID collision)"
    fi

    _rvdk_harden_ext4_superblock "$tune2fs_bin" "$e2fsck_bin" "$debugfs_bin" "$root_slice"

    if [[ -n "$root_label" && -x "$e2label_bin" ]]; then
        _rvdk_run_priv "$e2label_bin" "$root_slice" "$root_label"
        local linux_lbl=""
        linux_lbl="$(_rvdk_run_priv "$e2label_bin" "$root_slice" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "$linux_lbl" != "$root_label" ]] && log_fatal "Failed to verify ext4 label '${root_label}' on ${root_slice}."
        log_ok "Labeled ext4 rootfs : ${root_slice} -> ${linux_lbl}"
    fi

    _rvdk_seed_ext4_rtc_floor "$debugfs_bin" "$tune2fs_bin" "$root_slice"
    if [[ -n "$ssh_key_file" ]]; then
        _rvdk_seed_ext4_ssh_access "$debugfs_bin" "$root_slice" "$ssh_key_file" "$ssh_user_hint" || true
        _rvdk_seed_cidata_unexpire "Linux" "$block_dev" "${linux_parts[@]}" || true
    fi
    if [[ -x "$e2fsck_bin" ]]; then
        local post_rc=0
        log_info "Verifying ext4 rootfs (${root_slice})..."
        _rvdk_run_priv "$e2fsck_bin" -p "$root_slice" >/dev/null 2>&1 || post_rc=$?
        if (( post_rc > 1 )); then
            log_warn "e2fsck returned ${post_rc} on ${root_slice}; verify media health."
        fi
    fi
    sync
}

_rvdk_flash_format_bytes() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    LC_ALL=C awk -v b="$bytes" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GiB\n", b / 1073741824
        else if (b >= 1048576) printf "%.1f MiB\n", b / 1048576
        else if (b >= 1024) printf "%.1f KiB\n", b / 1024
        else printf "%d B\n", b
    }'
}

_rvdk_flash_normalize_dir_path() {
    local p="${1:-}"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\///}"
    done
    while [[ "$p" != "/" && "$p" == */ ]]; do
        p="${p%/}"
    done
    printf '%s\n' "$p"
}

rvdk_flash_purge_usage() {
    cat << 'EOF'
Usage:
  rvdk flash purge-cached-images [--dry-run]
  rvdk flash purge-cached-images <board> [--dry-run]
  rvdk flash purge-cached-images --target <board> [--dry-run]

Purges locally cached flash images, SHA-256/partial sidecars, and U-Boot
ext4 staging payloads on the workstation without touching non-flash module
caches (e.g. tailscale, go).

Options:
      --target <board>   Purge only cached images related to <board> (tag, alias, or vendor/board; e.g. rv2, vf2, p550)
  -n, --dry-run          Preview matching cached artifacts and reclaimable size without deleting
  -y, --yes              Accepted for compatibility (purge runs non-interactively)
  -h, --help             Show this help message
EOF
}

rvdk_flash_purge_cached_images() {
    local target_query=""
    local tval=""
    local dry_run="false"
    local want_help="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --target)
                [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--target' requires a board identifier (e.g., rv2, vf2, p550)."
                if [[ -n "$target_query" ]]; then
                    log_fatal "Only one target board may be specified (already set to '${target_query}', unexpected '${2}')."
                fi
                target_query="$2"
                shift 2
                ;;
            --target=*)
                tval="${1#*=}"
                [[ -z "$tval" ]] && log_fatal "Option '--target=' requires a board identifier (e.g., rv2, vf2, p550)."
                if [[ -n "$target_query" ]]; then
                    log_fatal "Only one target board may be specified (already set to '${target_query}', unexpected '${tval}')."
                fi
                target_query="$tval"
                shift
                ;;
            -n|--dry-run)
                dry_run="true"
                shift
                ;;
            -y|--yes)
                shift
                ;;
            -h|--help)
                want_help="true"
                shift
                ;;
            -*)
                log_fatal "Unknown flag for 'rvdk flash purge-cached-images': $1"
                ;;
            *)
                if [[ -n "$target_query" ]]; then
                    log_fatal "Only one target board may be specified (already set to '${target_query}', unexpected '${1}')."
                fi
                target_query="$1"
                shift
                ;;
        esac
    done

    if [[ "$want_help" == "true" ]]; then
        rvdk_flash_purge_usage
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_fatal "python3 is required to inspect board media manifests."
    fi

    local boards_root="${RVDK_BOARDS_DIR:-${_FLASH_REPO_ROOT}/boards}"
    local target_manifest="" target_board=""
    if [[ -n "$target_query" ]]; then
        if ! target_manifest="$(_rvdk_flash_resolve_manifest "$target_query")"; then
            log_fatal "Unknown board '${target_query}'. Run 'rvdk flash list' to view supported boards."
        fi
        target_board="$(python3 - "$target_manifest" << 'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = json.load(fh)
print(doc.get("board", ""))
PY
)"
    fi

    rvdk_resolve_caller
    local os_type
    os_type="$(uname -s)"

    local -a candidate_dirs=()
    if [[ -n "${RVDK_CACHE_DIR:-}" ]]; then
        rvdk_assert_safe_managed_dir "$RVDK_CACHE_DIR" "RVDK_CACHE_DIR"
        candidate_dirs+=("$(_rvdk_flash_normalize_dir_path "$RVDK_CACHE_DIR")")
    else
        candidate_dirs+=("/var/cache/rvdk")
        if [[ "$os_type" == "Darwin" ]]; then
            if [[ -n "${REAL_HOME:-}" && "$REAL_HOME" != "/" && ! -L "$REAL_HOME" ]]; then
                candidate_dirs+=("$(_rvdk_flash_normalize_dir_path "${REAL_HOME}/Library/Caches/rvdk")")
            fi
        else
            if [[ -n "${XDG_CACHE_HOME:-}" ]]; then
                local xdg_cand=""
                xdg_cand="$(_rvdk_flash_normalize_dir_path "${XDG_CACHE_HOME}/rvdk")"
                if ( rvdk_assert_safe_managed_dir "$xdg_cand" "XDG_CACHE_HOME" ) 2>/dev/null; then
                    candidate_dirs+=("$xdg_cand")
                else
                    log_warn "Ignoring unsafe XDG_CACHE_HOME='${XDG_CACHE_HOME}'; checking default cache directories only."
                fi
            fi
            if [[ -n "${REAL_HOME:-}" && "$REAL_HOME" != "/" && ! -L "$REAL_HOME" ]]; then
                candidate_dirs+=("$(_rvdk_flash_normalize_dir_path "${REAL_HOME}/.cache/rvdk")")
            fi
        fi
    fi

    local -a cache_dirs=()
    local cdir existing dup
    for cdir in ${candidate_dirs[@]+"${candidate_dirs[@]}"}; do
        [[ -n "$cdir" && -d "$cdir" && ! -L "$cdir" ]] || continue
        dup="false"
        for existing in ${cache_dirs[@]+"${cache_dirs[@]}"}; do
            if [[ "$existing" == "$cdir" ]]; then
                dup="true"
                break
            fi
        done
        [[ "$dup" == "false" ]] && cache_dirs+=("$cdir")
    done

    if (( ${#cache_dirs[@]} == 0 )); then
        if [[ -n "$target_board" ]]; then
            log_skip "No locally cached flash images found for ${target_board}"
        else
            log_skip "No locally cached flash images found"
        fi
        return 0
    fi

    _rvdk_flash_register_cleanup
    local tmp_plan
    tmp_plan="$(mktemp "${TMPDIR:-/tmp}/rvdk_purge_plan.XXXXXX")"
    _RVDK_TMPFILES+=("$tmp_plan")

    if ! python3 - "$boards_root" "$target_manifest" "${cache_dirs[@]}" > "$tmp_plan" << 'PY'
import glob
import json
import os
import re
import sys
from urllib.parse import urlparse

boards_root = sys.argv[1]
target_manifest = sys.argv[2]
cache_dirs = sys.argv[3:]

IMAGE_RE = re.compile(r"\.(?:img|raw|iso|bin)(?:\.(?:zst|xz|bz2|gz|7z(?:\.\d{3})?))?$", re.IGNORECASE)
SIDECAR_SUFFIXES = (".sha256.tmp", ".sha256", ".md5", ".part")
STAGE_STAMP_SUFFIX = ".rvdk-stage.sha256"


def safe_filename(raw: str) -> str:
    if not isinstance(raw, str):
        return ""
    name = raw.strip()
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        return ""
    if any(ord(ch) < 32 for ch in name):
        return ""
    return name


def url_basename(raw_url: str) -> str:
    if not isinstance(raw_url, str) or not raw_url.strip():
        return ""
    path = urlparse(raw_url.strip()).path
    return safe_filename(os.path.basename(path))


def strip_sidecar(name: str) -> str:
    for suffix in SIDECAR_SUFFIXES:
        if name.endswith(suffix):
            return name[: -len(suffix)]
    return name


def dir_size_bytes(path: str) -> int:
    total = 0
    for root, _dirs, files in os.walk(path, followlinks=False):
        for fn in files:
            fp = os.path.join(root, fn)
            try:
                if not os.path.islink(fp):
                    total += os.lstat(fp).st_size
            except OSError:
                pass
    return total


def build_board_tokens(board_id: str, tag: str) -> set[str]:
    tokens: set[str] = set()
    vendor, slug = (board_id.split("/", 1) + [""])[:2]
    if vendor and slug:
        tokens.add(f"{vendor}{slug}")
        tokens.add(f"{vendor}-{slug}")
        slug_compact = slug.replace("-", "")
        if slug_compact != slug:
            tokens.add(f"{vendor}{slug_compact}")
    if tag and len(tag) >= 3:
        tokens.add(tag)
    if slug and len(slug) >= 3:
        tokens.add(slug)
        slug_compact = slug.replace("-", "")
        if len(slug_compact) >= 4:
            tokens.add(slug_compact)
    return {t.lower() for t in tokens if t}


def token_to_regex(tok: str) -> re.Pattern[str]:
    parts = [re.escape(p) for p in tok.split("-") if p]
    body = "[-_]".join(parts)
    return re.compile(rf"(?<![a-z0-9]){body}(?![a-z0-9])", re.IGNORECASE)


board_images: dict[str, set[str]] = {}
board_stage_dirs: dict[str, set[str]] = {}
board_token_res: dict[str, list[tuple[int, re.Pattern[str]]]] = {}

all_manifest_images: set[str] = set()
all_stage_dirs: set[str] = set()
all_tags: set[str] = set()

target_board = ""
target_tag = ""

manifest_paths = sorted(glob.glob(os.path.join(boards_root, "*", "*", "media.json")))
if target_manifest and os.path.abspath(target_manifest) not in {os.path.abspath(p) for p in manifest_paths}:
    manifest_paths.append(target_manifest)

for mpath in manifest_paths:
    with open(mpath, "r", encoding="utf-8") as fh:
        doc = json.load(fh)
    b_id = str(doc.get("board", "")).strip().lower()
    b_tag = str(doc.get("tag", "")).strip().lower()
    if not b_id:
        continue
    if b_tag:
        all_tags.add(b_tag)

    imgs = board_images.setdefault(b_id, set())
    stages = board_stage_dirs.setdefault(b_id, set())

    media = doc.get("media") or {}
    for med_name, spec in media.items():
        if not isinstance(spec, dict):
            continue
        cands = [
            safe_filename(spec.get("image", "")),
            url_basename(spec.get("url", "")),
            url_basename(spec.get("fallback_url", "")),
        ]
        for part in spec.get("parts") or []:
            if isinstance(part, dict):
                cands.append(safe_filename(part.get("name", "")))
                cands.append(url_basename(part.get("url", "")))
        for cand in cands:
            if cand:
                imgs.add(cand)
                all_manifest_images.add(cand)
        if b_tag and med_name:
            sdir = f"{b_tag}-{str(med_name).strip().lower()}-stage"
            stages.add(sdir)
            all_stage_dirs.add(sdir)

    toks = build_board_tokens(b_id, b_tag)
    board_token_res[b_id] = sorted(
        ((len(t), token_to_regex(t)) for t in toks),
        key=lambda item: item[0],
        reverse=True,
    )

    if target_manifest and os.path.abspath(mpath) == os.path.abspath(target_manifest):
        target_board = b_id
        target_tag = b_tag

if target_manifest and not target_board:
    sys.stderr.write(f"Failed to read board identity from {target_manifest}\n")
    sys.exit(1)

other_manifest_images: set[str] = set()
other_stage_dirs: set[str] = set()
if target_board:
    for b_id, imgs in board_images.items():
        if b_id != target_board:
            other_manifest_images.update(imgs)
    for b_id, stages in board_stage_dirs.items():
        if b_id != target_board:
            other_stage_dirs.update(stages)


def infer_stale_board(base_name: str) -> str:
    best_len = 0
    best_boards: set[str] = set()
    for b_id, patterns in board_token_res.items():
        for tok_len, pat in patterns:
            if tok_len < best_len:
                break
            if pat.search(base_name):
                if tok_len > best_len:
                    best_len = tok_len
                    best_boards = {b_id}
                elif tok_len == best_len:
                    best_boards.add(b_id)
                break
    if len(best_boards) == 1:
        return next(iter(best_boards))
    return ""


def stage_dir_matches(name: str) -> bool:
    if not target_board:
        if name in all_stage_dirs:
            return True
        if name.endswith("-stage"):
            return any(name.startswith(f"{t}-") for t in all_tags if t)
        return False
    if name in board_stage_dirs.get(target_board, set()):
        return True
    if target_tag and name.startswith(f"{target_tag}-") and name.endswith("-stage"):
        return name not in other_stage_dirs
    return False


def file_matches(name: str) -> bool:
    if name.endswith(STAGE_STAMP_SUFFIX):
        if not target_board:
            return True
        stem = name[: -len(STAGE_STAMP_SUFFIX)]
        return stage_dir_matches(stem)

    base = strip_sidecar(name)
    if not target_board:
        if base in all_manifest_images:
            return True
        return bool(IMAGE_RE.search(base))

    if base in board_images.get(target_board, set()):
        return True
    if base in other_manifest_images:
        return False
    if not IMAGE_RE.search(base):
        return False
    return infer_stale_board(base) == target_board


records: list[tuple[str, int, str]] = []
for cdir in cache_dirs:
    try:
        entries = sorted(os.scandir(cdir), key=lambda e: e.name)
    except OSError:
        continue
    for entry in entries:
        try:
            if entry.is_symlink():
                continue
            full_path = os.path.join(cdir, entry.name)
            if entry.is_dir(follow_symlinks=False):
                if stage_dir_matches(entry.name):
                    records.append(("dir", dir_size_bytes(full_path), full_path))
            elif entry.is_file(follow_symlinks=False):
                if file_matches(entry.name):
                    records.append(("file", entry.stat(follow_symlinks=False).st_size, full_path))
        except OSError:
            continue

out = sys.stdout.buffer
for kind, size_bytes, full_path in records:
    out.write(f"{kind}\0{size_bytes}\0{full_path}\0".encode("utf-8"))
PY
    then
        rm -f "$tmp_plan" 2>/dev/null || true
        if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
            _rvdk_untrack_tmpfile "$tmp_plan"
        fi
        log_fatal "Failed to inspect cached flash images."
    fi

    local item_kind="" item_bytes="" item_path=""
    local total_count=0 total_bytes=0
    local human_sz="" item_label="" allowed_dir="" rel_name="" path_ok="false"

    while IFS= read -r -d '' item_kind && IFS= read -r -d '' item_bytes && IFS= read -r -d '' item_path; do
        [[ -n "$item_path" ]] || continue
        path_ok="false"
        for allowed_dir in "${cache_dirs[@]}"; do
            if [[ "$item_path" == "${allowed_dir}/"* ]]; then
                rel_name="${item_path#"${allowed_dir}/"}"
                if [[ -n "$rel_name" && "$rel_name" != */* && "$rel_name" != "." && "$rel_name" != ".." ]]; then
                    path_ok="true"
                    break
                fi
            fi
        done
        if [[ "$path_ok" != "true" || -L "$item_path" ]]; then
            log_warn "Skipping unsafe cache entry: ${item_path}"
            continue
        fi

        human_sz="$(_rvdk_flash_format_bytes "$item_bytes")"
        if [[ "$item_kind" == "dir" ]]; then
            item_label="staging cache"
        else
            item_label="cached image"
        fi

        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would purge ${item_label}: ${item_path} (${human_sz})"
        else
            if [[ "$item_kind" == "dir" ]]; then
                if ! rm -rf -- "$item_path" 2>/dev/null; then
                    if [[ "${EUID:-$(id -u)}" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
                        _rvdk_run_priv rm -rf -- "$item_path" || log_fatal "Failed to purge cached staging directory: ${item_path}"
                    else
                        log_fatal "Failed to purge cached staging directory: ${item_path}"
                    fi
                fi
            else
                if ! rm -f -- "$item_path" 2>/dev/null; then
                    if [[ "${EUID:-$(id -u)}" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
                        _rvdk_run_priv rm -f -- "$item_path" || log_fatal "Failed to purge cached image artifact: ${item_path}"
                    else
                        log_fatal "Failed to purge cached image artifact: ${item_path}"
                    fi
                fi
            fi
            if [[ -e "$item_path" || -L "$item_path" ]]; then
                log_fatal "Failed to purge cached artifact: ${item_path}"
            fi
            log_ok "Purged ${item_label}: ${item_path} (${human_sz})"
        fi

        total_count=$(( total_count + 1 ))
        total_bytes=$(( total_bytes + item_bytes ))
    done < "$tmp_plan"

    rm -f "$tmp_plan" 2>/dev/null || true
    if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
        _rvdk_untrack_tmpfile "$tmp_plan"
    fi

    if (( total_count == 0 )); then
        if [[ -n "$target_board" ]]; then
            log_skip "No locally cached flash images found for ${target_board}"
        else
            log_skip "No locally cached flash images found"
        fi
        return 0
    fi

    local total_human
    total_human="$(_rvdk_flash_format_bytes "$total_bytes")"
    if [[ "$dry_run" == "true" ]]; then
        if [[ -n "$target_board" ]]; then
            log_info "[DRY-RUN] Would purge ${total_count} cached artifact(s) for ${target_board} (${total_human} reclaimable)."
        else
            log_info "[DRY-RUN] Would purge ${total_count} cached artifact(s) (${total_human} reclaimable)."
        fi
    else
        if [[ -n "$target_board" ]]; then
            log_ok "Purged ${total_count} cached artifact(s) for ${target_board} (${total_human} reclaimed)."
        else
            log_ok "Purged ${total_count} cached artifact(s) (${total_human} reclaimed)."
        fi
    fi
}

rvdk_flash_usage() {
    cat << 'EOF'
Usage:
  rvdk flash list
  rvdk flash purge-cached-images [<board> | --target <board>] [--dry-run]
  rvdk flash <board_tag_or_vendor/board> <medium> <disk_number_or_path> [options]

Options:
  -d, --device <disk>          Target disk number (macOS: 4 or /dev/disk4) or block path (Linux: /dev/sdX, /dev/nvmeXn1, /dev/mmcblk2)
  -i, --image <path>           Flash a local image file instead of cached/mirror image
      --sha256 <hex64>         Expected SHA-256 digest for custom or remote image
      --allow-remote-sha256    Trust same-origin .sha256 sidecar when media.json has no pinned digest
      --root-label <label>     Override post-flash ext4 root filesystem label (max 16 chars)
      --no-root-label          Skip post-flash ext4 root filesystem labeling
      --ssh-key <path|auto>    Pre-seed OpenSSH pubkey offline into ext4 rootfs, clear shadow expiry & enable key-only SSH
      --ssh-user <name>        Target account for --ssh-key pre-seeding (default: auto-detect ubuntu/UID 1000/root)
      --insecure-skip-sha256   Bypass mandatory SHA-256 verification (NOT recommended)
      --allow-non-removable    Allow fixed external enclosures (macOS) or direct PCIe NVMe/SATA drives (Linux; still blocks OS/swap disks)
  -t, --tune <data|ai|iot>     Target DeepTune profile (sd_bootstrap media)
      --hostname <name>        Optional target hostname override (sd_bootstrap media)
      --stage-dir <dir>        Stage config/artifacts directory (sd_bootstrap media)
      --stage-only [<dir>]     Stage artifacts without touching block devices (sd_bootstrap media)
      --nor-only               Flash SPI NOR firmware partitions only (fastboot media)
      --blk-only               Flash UFS/block GPT & rootfs partitions only (fastboot media)
      --skip-ec                Skip optional Embedded Controller firmware update (fastboot media)
  -n, --dry-run                Run safety interlocks & print flash plan without downloading or modifying disks
      --force                  Override the large-drive safety ceiling (256 GiB default; 2048 GiB for NVMe)
  -y, --yes                    Skip interactive confirmation prompt
  -h, --help                   Show this help message
EOF
}

rvdk_flash_main() {
    if [[ "${1:-}" == "list" || "${1:-}" == "--list" ]]; then
        rvdk_flash_list
        return 0
    fi
    if [[ "${1:-}" == "purge-cached-images" ]]; then
        shift
        rvdk_flash_purge_cached_images "$@"
        return $?
    fi

    local board_query=""
    local medium=""
    local target_arg=""
    local image_path=""
    local cli_sha256=""
    local cli_root_label=""
    local cli_ssh_key="${RVDK_FLASH_SSH_KEY:-}"
    local cli_ssh_user="${RVDK_FLASH_SSH_USER:-}"
    local bootstrap_hostname=""
    local bootstrap_tune=""
    local bootstrap_stage_dir=""
    local bootstrap_stage_only="false"
    local fastboot_nor_only="false"
    local fastboot_blk_only="false"
    local fastboot_skip_ec="false"
    local dry_run="false"
    local want_help="false"
    local skip_root_label="false"
    local allow_remote_sha256="false"
    local skip_sha256="false"
    local allow_non_removable="false"
    local force_large_disk="false"
    local skip_confirm="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --board)                 [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; board_query="${2:-}"; shift 2 ;;
            --medium)                [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; medium="${2:-}"; shift 2 ;;
            -d|--device)             [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; target_arg="${2:-}"; shift 2 ;;
            -i|--image)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; image_path="${2:-}"; shift 2 ;;
            --sha256)                [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_sha256="${2:-}"; shift 2 ;;
            --allow-remote-sha256)   allow_remote_sha256="true"; shift ;;
            --root-label)            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_root_label="${2:-}"; shift 2 ;;
            --no-root-label)         skip_root_label="true"; shift ;;
            --ssh-key)               [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_key="${2:-}"; shift 2 ;;
            --ssh-key=*)             cli_ssh_key="${1#*=}"; [[ -z "$cli_ssh_key" ]] && log_fatal "Option '--ssh-key=' requires an argument."; shift ;;
            --ssh-user)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_user="${2:-}"; shift 2 ;;
            --ssh-user=*)            cli_ssh_user="${1#*=}"; [[ -z "$cli_ssh_user" ]] && log_fatal "Option '--ssh-user=' requires an argument."; shift ;;
            --hostname)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; bootstrap_hostname="${2:-}"; shift 2 ;;
            --hostname=*)            bootstrap_hostname="${1#*=}"; [[ -z "$bootstrap_hostname" ]] && log_fatal "Option '--hostname=' requires an argument."; shift ;;
            -t|--tune)               [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; bootstrap_tune="${2:-}"; shift 2 ;;
            --tune=*)                bootstrap_tune="${1#*=}"; [[ -z "$bootstrap_tune" ]] && log_fatal "Option '--tune=' requires an argument."; shift ;;
            --stage-dir)             [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; bootstrap_stage_dir="${2:-}"; shift 2 ;;
            --stage-dir=*)           bootstrap_stage_dir="${1#*=}"; [[ -z "$bootstrap_stage_dir" ]] && log_fatal "Option '--stage-dir=' requires an argument."; shift ;;
            --stage-only=*)          bootstrap_stage_only="true"; bootstrap_stage_dir="${1#*=}"; [[ -z "$bootstrap_stage_dir" ]] && log_fatal "Option '--stage-only=' requires an argument."; shift ;;
            --stage-only)
                bootstrap_stage_only="true"
                if [[ -n "${2:-}" && "${2:-}" != -* && -z "$bootstrap_stage_dir" && ! "${2:-}" =~ ^(/dev/|[0-9]+$) ]]; then
                    bootstrap_stage_dir="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            --nor-only)              fastboot_nor_only="true"; shift ;;
            --blk-only)              fastboot_blk_only="true"; shift ;;
            --skip-ec)               fastboot_skip_ec="true"; shift ;;
            -n|--dry-run)            dry_run="true"; shift ;;
            --insecure-skip-sha256)  skip_sha256="true"; shift ;;
            --allow-non-removable)   allow_non_removable="true"; shift ;;
            --force)                 force_large_disk="true"; shift ;;
            -y|--yes)                skip_confirm="true"; shift ;;
            -h|--help)               want_help="true"; shift ;;
            -*)                      log_fatal "Unknown flag: $1" ;;
            *)
                if [[ -z "$board_query" ]]; then
                    board_query="$1"
                elif [[ -z "$medium" ]]; then
                    medium="$1"
                elif [[ -z "$target_arg" ]]; then
                    target_arg="$1"
                else
                    log_fatal "Unexpected positional argument: $1 (use --image /path/to/img for custom images)"
                fi
                shift
                ;;
        esac
    done

    if [[ "$want_help" == "true" && ( -z "$board_query" || -z "$medium" ) ]]; then
        rvdk_flash_usage
        return 0
    fi
    if [[ -z "$board_query" || -z "$medium" ]]; then
        rvdk_flash_usage
        exit 1
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_fatal "python3 is required to parse board media manifests."
    fi

    local manifest_path=""
    if ! manifest_path="$(_rvdk_flash_resolve_manifest "$board_query")"; then
        log_fatal "Unknown board '${board_query}'. Run 'rvdk flash list' to view supported boards."
    fi

    local parsed_spec
    if ! parsed_spec="$(python3 - "$manifest_path" "$medium" << 'PY'
import json, sys
path, med = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as fh:
    doc = json.load(fh)
media = doc.get("media") or {}
if med not in media:
    avail = ", ".join(sorted(media.keys())) if media else "none"
    sys.stderr.write(f"Unsupported medium '{med}' for {doc.get('board')}. Available: {avail}\n")
    sys.exit(2)
m = media[med]
mode = m.get("mode") or ("uboot_ext4" if m.get("uboot_payload") else "raw")
raw_min_img = m.get("min_image_mib")
min_img_val = 100 if raw_min_img is None else raw_min_img
raw_min_size = m.get("min_size_gib")
min_size_val = 8 if raw_min_size is None else raw_min_size
raw_max_safe = m.get("max_safe_gib")
max_safe_val = 256 if raw_max_safe is None else raw_max_safe
parts_lines = []
for part in m.get("parts") or []:
    if isinstance(part, dict):
        p_name = str(part.get("name", "")).replace("|", "").replace("\n", "").strip()
        p_url = str(part.get("url", "")).replace("|", "").replace("\n", "").strip()
        p_sha = str(part.get("sha256", "")).replace("|", "").replace("\n", "").strip()
        if p_name and p_url:
            parts_lines.append(f"{p_name}|{p_url}|{p_sha}")
fields = [
    doc.get("board", ""),
    doc.get("tag", ""),
    doc.get("name", ""),
    doc.get("arch", "") or "",
    mode,
    m.get("script", ""),
    m.get("image", ""),
    m.get("sha256", ""),
    m.get("url", ""),
    m.get("fallback_url", ""),
    m.get("fallback_sha256", ""),
    m.get("uboot_payload", ""),
    m.get("fs_label", ""),
    str(m.get("root_part", "auto")),
    m.get("root_label", ""),
    "true" if m.get("regenerate_root_uuid") else "false",
    "true" if m.get("emmc_uboot_boot0") else "false",
    str(min_size_val),
    str(min_img_val),
    str(max_safe_val),
    m.get("extracted_md5", ""),
    "true" if m.get("require_512b_sector") else "false",
    "true" if m.get("require_4kn_sector") else "false",
    "true" if m.get("gpt_fixup") else "false",
    "\n".join(parts_lines),
    "\n".join(m.get("post_flash_notes") or []),
]
for item in fields[:-2]:
    print(item.replace("\n", " "))
print("---PARTS---")
if fields[-2]:
    print(fields[-2])
print("---NOTES---")
if fields[-1]:
    print(fields[-1])
PY
)"; then
        log_fatal "Failed to resolve medium '${medium}' in ${manifest_path}."
    fi

    local board_id board_tag board_name board_arch flash_mode script_rel default_img manifest_sha custom_url fallback_url fallback_sha uboot_payload fs_label root_part manifest_root_label regen_root_uuid emmc_uboot_boot0 min_size_gib min_image_mib max_safe_gib extracted_md5 require_512b_sector require_4kn_sector gpt_fixup
    {
        IFS= read -r board_id
        IFS= read -r board_tag
        IFS= read -r board_name
        IFS= read -r board_arch
        IFS= read -r flash_mode
        IFS= read -r script_rel
        IFS= read -r default_img
        IFS= read -r manifest_sha
        IFS= read -r custom_url
        IFS= read -r fallback_url
        IFS= read -r fallback_sha
        IFS= read -r uboot_payload
        IFS= read -r fs_label
        IFS= read -r root_part
        IFS= read -r manifest_root_label
        IFS= read -r regen_root_uuid
        IFS= read -r emmc_uboot_boot0
        IFS= read -r min_size_gib
        IFS= read -r min_image_mib
        IFS= read -r max_safe_gib
        IFS= read -r extracted_md5
        IFS= read -r require_512b_sector
        IFS= read -r require_4kn_sector
        IFS= read -r gpt_fixup
    } <<< "$parsed_spec"
    local _after_parts="${parsed_spec#*---PARTS---}"
    local manifest_parts="${_after_parts%%---NOTES---*}"
    manifest_parts="${manifest_parts#$'\n'}"
    manifest_parts="${manifest_parts%$'\n'}"
    local post_notes="${parsed_spec#*---NOTES---}"
    post_notes="${post_notes#$'\n'}"

    local effective_root_label="${cli_root_label:-$manifest_root_label}"
    [[ "$skip_root_label" == "true" ]] && effective_root_label=""

    if [[ "$flash_mode" == "sd_bootstrap" && "${RVDK_FLASH_FORCE_RAW:-0}" == "1" ]]; then
        flash_mode="raw"
    fi

    if [[ "$flash_mode" == "sd_bootstrap" ]]; then
        local manifest_dir bootstrap_script
        manifest_dir="$(cd "$(dirname "$manifest_path")" && pwd)"
        bootstrap_script="${manifest_dir}/${script_rel}"
        [[ -z "$script_rel" || ! -f "$bootstrap_script" ]] && log_fatal "sd_bootstrap mode requires an existing 'script' in ${manifest_path}."
        local fwd_args=()
        [[ "$want_help" == "true" ]] && fwd_args+=("--help")
        [[ -n "$target_arg" ]] && fwd_args+=("--device" "$target_arg")
        [[ -n "$image_path" ]] && fwd_args+=("--image" "$image_path")
        [[ -n "$cli_sha256" ]] && fwd_args+=("--sha256" "$cli_sha256")
        [[ "$allow_remote_sha256" == "true" ]] && fwd_args+=("--allow-remote-sha256")
        [[ "$skip_sha256" == "true" ]] && fwd_args+=("--insecure-skip-sha256")
        [[ "$allow_non_removable" == "true" ]] && fwd_args+=("--allow-non-removable")
        [[ -n "$effective_root_label" ]] && fwd_args+=("--root-label" "$effective_root_label")
        [[ -n "$bootstrap_hostname" ]] && fwd_args+=("--hostname" "$bootstrap_hostname")
        [[ -n "$bootstrap_tune" ]] && fwd_args+=("--tune" "$bootstrap_tune")
        [[ -n "$bootstrap_stage_dir" ]] && fwd_args+=("--stage-dir" "$bootstrap_stage_dir")
        [[ "$bootstrap_stage_only" == "true" ]] && fwd_args+=("--stage-only")
        [[ "$dry_run" == "true" ]] && fwd_args+=("--dry-run")
        [[ "$force_large_disk" == "true" ]] && fwd_args+=("--force")
        [[ "$skip_confirm" == "true" ]] && fwd_args+=("--yes")
        exec bash "$bootstrap_script" ${fwd_args[@]+"${fwd_args[@]}"}
    fi

    if [[ "$flash_mode" == "fastboot" ]]; then
        local fb_manifest_dir fb_script
        fb_manifest_dir="$(cd "$(dirname "$manifest_path")" && pwd)"
        fb_script="${fb_manifest_dir}/${script_rel}"
        [[ -z "$script_rel" || ! -f "$fb_script" ]] && log_fatal "fastboot mode requires an existing 'script' in ${manifest_path}."
        local fb_args=()
        [[ "$want_help" == "true" ]] && fb_args+=("--help")
        [[ -n "$image_path" ]] && fb_args+=("--image" "$image_path")
        [[ -n "$cli_sha256" ]] && fb_args+=("--sha256" "$cli_sha256")
        [[ "$allow_remote_sha256" == "true" ]] && fb_args+=("--allow-remote-sha256")
        [[ "$skip_sha256" == "true" ]] && fb_args+=("--insecure-skip-sha256")
        [[ -n "$cli_ssh_key" ]] && fb_args+=("--ssh-key" "$cli_ssh_key")
        [[ -n "$cli_ssh_user" ]] && fb_args+=("--ssh-user" "$cli_ssh_user")
        [[ "$fastboot_nor_only" == "true" ]] && fb_args+=("--nor-only")
        [[ "$fastboot_blk_only" == "true" ]] && fb_args+=("--blk-only")
        [[ "$fastboot_skip_ec" == "true" ]] && fb_args+=("--skip-ec")
        [[ "$dry_run" == "true" ]] && fb_args+=("--dry-run")
        [[ "$force_large_disk" == "true" ]] && fb_args+=("--force")
        [[ "$skip_confirm" == "true" ]] && fb_args+=("--yes")
        exec bash "$fb_script" ${fb_args[@]+"${fb_args[@]}"}
    fi

    if [[ "$want_help" == "true" ]]; then
        rvdk_flash_usage
        return 0
    fi

    if [[ "${RVDK_FLASH_FORCE_RAW:-0}" != "1" ]] && [[ -n "$bootstrap_hostname" || -n "$bootstrap_tune" || -n "$bootstrap_stage_dir" || "$bootstrap_stage_only" == "true" ]]; then
        log_fatal "--hostname, --tune, --stage-dir, and --stage-only are only supported for 'sd_bootstrap' media manifests."
    fi
    if [[ "$fastboot_nor_only" == "true" || "$fastboot_blk_only" == "true" || "$fastboot_skip_ec" == "true" ]]; then
        log_fatal "--nor-only, --blk-only, and --skip-ec are only supported for 'fastboot' media manifests."
    fi

    if [[ -z "$target_arg" ]]; then
        log_fatal "Missing target disk identifier for ${board_name} (${medium}). Run 'diskutil list external physical' (macOS) or 'lsblk' (Linux), then pass <disk>."
    fi

    rvdk_resolve_caller
    local os_type
    os_type="$(uname -s)"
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
    local mirror_url="${RVDK_MIRROR_URL:-https://github.com/drewv-labs/riscv-data-kit/releases/download/rvdk-v2}"
    [[ "$min_size_gib" =~ ^[0-9]+$ ]] || min_size_gib=8
    [[ "$min_image_mib" =~ ^[1-9][0-9]*$ ]] || min_image_mib=100
    [[ "$max_safe_gib" =~ ^[1-9][0-9]*$ ]] || max_safe_gib=256
    local min_bytes=$(( min_size_gib * 1024 * 1024 * 1024 ))
    local min_image_bytes=$(( min_image_mib * 1024 * 1024 ))
    local max_safe_bytes=$(( max_safe_gib * 1024 * 1024 * 1024 ))

    # ==========================================================================
    # 1. PLATFORM-SPECIFIC DEVICE RESOLUTION & HARDWARE SAFETY INTERLOCKS
    # ==========================================================================
    local block_dev="" raw_dev="" media_name="" disk_bytes=0 mkfs_ext4="" disk_num="" logical_sector_bytes=0

    if [[ "$os_type" == "Darwin" ]]; then
        disk_num="$target_arg"
        disk_num="${disk_num#/dev/}"
        disk_num="${disk_num#r}"
        disk_num="${disk_num#disk}"
        case "$disk_num" in
            ""|*[!0-9]*)
                log_fatal "Invalid macOS disk identifier '${target_arg}' (expected disk number like '4' or '/dev/disk4')."
                ;;
        esac
        if (( disk_num == 0 || disk_num == 1 )); then
            log_fatal "Safety Interlock: /dev/disk${disk_num} is reserved for macOS internal system storage. Aborting!"
        fi

        block_dev="/dev/disk${disk_num}"
        raw_dev="/dev/rdisk${disk_num}"

        local root_info="" root_phys_store="" root_whole_disk=""
        root_info="$(diskutil info / 2>/dev/null || true)"
        if [[ -n "$root_info" ]] && grep -qE '^[[:space:]]*Mount Point:[[:space:]]*/$' <<< "$root_info"; then
            root_phys_store="$(awk '/^[[:space:]]*APFS Physical Store:[[:space:]]*/ { sub(/^[[:space:]]*APFS Physical Store:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$root_info")"
            root_whole_disk="$(awk '/^[[:space:]]*Part of Whole:[[:space:]]*/ { sub(/^[[:space:]]*Part of Whole:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$root_info")"
            root_phys_store="${root_phys_store%%s[0-9]*}"
            if [[ -n "$root_phys_store" && "$root_phys_store" == "disk${disk_num}" ]] || [[ -n "$root_whole_disk" && "$root_whole_disk" == "disk${disk_num}" ]]; then
                log_fatal "Safety Interlock: ${block_dev} backs the active macOS root volume ('/'). Aborting!"
            fi
        fi

        local disk_info
        disk_info="$(diskutil info "$block_dev" 2>/dev/null || true)"
        [[ -z "$disk_info" ]] && log_fatal "Device ${block_dev} does not exist. Check 'diskutil list external physical'."

        local is_internal is_removable is_virtual io_content disk_size_line block_size_line protocol_str
        is_internal="$(awk '/^[[:space:]]*Device Location:[[:space:]]*/ { sub(/^[[:space:]]*Device Location:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        is_removable="$(awk '/^[[:space:]]*Removable Media:[[:space:]]*/ { sub(/^[[:space:]]*Removable Media:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        is_virtual="$(awk '/^[[:space:]]*Virtual:[[:space:]]*/ { sub(/^[[:space:]]*Virtual:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        io_content="$(awk '/^[[:space:]]*Content \(IOContent\):[[:space:]]*/ { sub(/^[[:space:]]*Content \(IOContent\):[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        protocol_str="$(awk '/^[[:space:]]*Protocol:[[:space:]]*/ { sub(/^[[:space:]]*Protocol:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        media_name="$(awk '/^[[:space:]]*Device \/ Media Name:[[:space:]]*/ { sub(/^[[:space:]]*Device \/ Media Name:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        disk_size_line="$(awk '/^[[:space:]]*Disk Size:[[:space:]]*/ { sub(/^[[:space:]]*Disk Size:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        block_size_line="$(awk '/^[[:space:]]*Device Block Size:[[:space:]]*/ { sub(/^[[:space:]]*Device Block Size:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' <<< "$disk_info")"
        disk_bytes="$(grep -oE '\([0-9]+ Bytes\)' <<< "$disk_size_line" | tr -dc '0-9' || echo 0)"
        [[ -z "$disk_bytes" ]] && disk_bytes=0
        logical_sector_bytes="$(grep -oE '[0-9]+' <<< "$block_size_line" | head -n1 || echo 0)"
        [[ -z "$logical_sector_bytes" ]] && logical_sector_bytes=0

        if [[ "$io_content" == *APFS* || "$media_name" == *APFS* || "$media_name" == *Synthesized* ]]; then
            log_fatal "Safety Interlock: ${block_dev} (${media_name:-unknown}) rejected (APFS/synthesized container). Aborting."
        fi
        if [[ "$is_internal" != "External" || "$is_virtual" == "Yes" ]]; then
            log_fatal "Safety Interlock: ${block_dev} (${media_name:-unknown}) rejected (location=${is_internal:-unknown}, removable=${is_removable:-unknown}, virtual=${is_virtual:-unknown}); requires External, non-Virtual media! Aborting."
        fi
        if [[ "$medium" == "nvme" || "$allow_non_removable" == "true" ]]; then
            if [[ "$is_removable" != "Removable" && "$is_removable" != "Fixed" ]]; then
                log_fatal "Safety Interlock: ${block_dev} (${media_name:-unknown}) rejected (location=${is_internal:-unknown}, removable=${is_removable:-unknown}, virtual=${is_virtual:-unknown}); requires External physical media! Aborting."
            fi
        elif [[ "$is_removable" != "Removable" ]]; then
            log_fatal "Safety Interlock: ${block_dev} (${media_name:-unknown}) rejected (location=${is_internal:-unknown}, removable=${is_removable:-unknown}, virtual=${is_virtual:-unknown}); requires External, non-Virtual, Removable media! Aborting."
        fi

        if [[ "$flash_mode" == "uboot_ext4" ]]; then
            local e2fs_sbin=""
            e2fs_sbin="$(_rvdk_find_macos_e2fs_dir || true)"
            mkfs_ext4="${e2fs_sbin}/mkfs.ext4"
            [[ ! -x "$mkfs_ext4" ]] && log_fatal "macOS requires Homebrew e2fsprogs to build U-Boot ext4 media. Run: brew install e2fsprogs"
        fi

        local sector_tag=""
        (( logical_sector_bytes > 0 )) && sector_tag=" | ${logical_sector_bytes}B LBA"
        log_info "Target macOS Media : ${block_dev} -> ${raw_dev} (${media_name}${protocol_str:+ | ${protocol_str}} | ${disk_size_line}${sector_tag})"
    else
        case "$target_arg" in
            ""|*[!0-9]*) ;;
            *) log_fatal "On Linux, specify the full block device path (e.g., /dev/sdX, /dev/nvmeXn1, or /dev/mmcblk2)." ;;
        esac
        block_dev="$target_arg"
        raw_dev="$target_arg"

        case "$block_dev" in
            *boot[0-9]|*rpmb)
                log_fatal "Specify the parent MMC block device (e.g., /dev/mmcblk2), not hardware sub-partition '${block_dev}'."
                ;;
        esac

        if [[ "$block_dev" == /* || -b "$block_dev" ]] && rvdk_device_backs_os_or_swap "$block_dev"; then
            log_fatal "Safety Interlock: ${block_dev} backs a critical OS filesystem or active SWAP! Aborting."
        fi

        [[ ! -b "$block_dev" ]] && log_fatal "Block device not found: ${block_dev}"

        local dev_type=""
        dev_type="$(lsblk -dn -o TYPE "$block_dev" 2>/dev/null | head -n1 | xargs || true)"
        if [[ "$dev_type" == "part" ]]; then
            log_fatal "Specify a whole-disk block device, not partition '${block_dev}'."
        fi

        if [[ "$allow_non_removable" != "true" ]]; then
            local rm_flag hotplug_flag tran_type dev_base is_mmc_target="false"
            rm_flag="$(lsblk -dn -o RM "$block_dev" 2>/dev/null | head -n1 | tr -dc '0-9' || echo 0)"
            hotplug_flag="$(lsblk -dn -o HOTPLUG "$block_dev" 2>/dev/null | head -n1 | tr -dc '0-9' || echo 0)"
            tran_type="$(lsblk -dn -o TRAN "$block_dev" 2>/dev/null | head -n1 | tr '[:upper:]' '[:lower:]' | xargs || true)"
            dev_base="$(basename "$block_dev")"
            if [[ "$dev_base" == mmcblk[0-9]* ]] && [[ "$medium" == "sd" || "$medium" == "emmc" ]]; then
                is_mmc_target="true"
            fi
            if [[ "${rm_flag:-0}" != "1" && "${hotplug_flag:-0}" != "1" && "$tran_type" != "usb" && "$tran_type" != "mmc" && "$is_mmc_target" != "true" ]]; then
                if [[ "$medium" == "nvme" && "$tran_type" == "nvme" ]]; then
                    log_fatal "Safety Interlock: ${block_dev} is a direct PCIe NVMe disk (RM=${rm_flag:-0}, TRAN=nvme). Pass --allow-non-removable if targeting this internal/direct M.2 slot intentionally (OS/boot/swap disks remain strictly blocked)."
                fi
                log_fatal "Safety Interlock: ${block_dev} is not flagged as removable/USB/MMC (RM=${rm_flag:-0}, HOTPLUG=${hotplug_flag:-0}, TRAN=${tran_type:-none}). Pass --allow-non-removable if intentional."
            fi
        fi

        disk_bytes="$(lsblk -b -dn -o SIZE "$block_dev" 2>/dev/null | head -n1 | tr -dc '0-9' || echo 0)"
        [[ -z "$disk_bytes" ]] && disk_bytes=0
        logical_sector_bytes="$(lsblk -dn -o LOG-SEC "$block_dev" 2>/dev/null | head -n1 | tr -dc '0-9' || echo 0)"
        if [[ -z "$logical_sector_bytes" || "$logical_sector_bytes" == "0" ]]; then
            local _sys_lbs=""
            _sys_lbs="/sys/block/$(basename "$block_dev")/queue/logical_block_size"
            if [[ -r "$_sys_lbs" ]]; then
                logical_sector_bytes="$(tr -dc '0-9' < "$_sys_lbs" || echo 0)"
            elif command -v blockdev >/dev/null 2>&1; then
                logical_sector_bytes="$(_rvdk_run_priv blockdev --getss "$block_dev" 2>/dev/null | tr -dc '0-9' || echo 0)"
            fi
        fi
        [[ -z "$logical_sector_bytes" ]] && logical_sector_bytes=0
        media_name="$(lsblk -dn -o VENDOR,MODEL,SIZE "$block_dev" 2>/dev/null | xargs || echo "$block_dev")"
        if [[ "$flash_mode" == "uboot_ext4" ]]; then
            mkfs_ext4="$(command -v mkfs.ext4 || echo /sbin/mkfs.ext4)"
            [[ ! -x "$mkfs_ext4" ]] && log_fatal "mkfs.ext4 (e2fsprogs) is required to build U-Boot ext4 media."
        fi

        local sector_tag=""
        (( logical_sector_bytes > 0 )) && sector_tag=" | ${logical_sector_bytes}B LBA"
        log_info "Target Linux Media : ${raw_dev} (${media_name}${sector_tag})"
    fi

    local resolved_ssh_key=""
    if [[ -n "$cli_ssh_user" && ! "$cli_ssh_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        log_fatal "Invalid --ssh-user '${cli_ssh_user}' (expected POSIX username)."
    fi
    if [[ -n "$cli_ssh_key" ]]; then
        resolved_ssh_key="$(_rvdk_resolve_ssh_pubkey "$cli_ssh_key" "$REAL_HOME")"
        if [[ "$flash_mode" == "raw" ]]; then
            if [[ "$os_type" == "Darwin" ]]; then
                local _e2fs_chk=""
                _e2fs_chk="$(_rvdk_find_macos_e2fs_dir || true)"
                if [[ ! -x "${_e2fs_chk}/debugfs" ]] && ! command -v debugfs >/dev/null 2>&1; then
                    log_fatal "macOS requires Homebrew e2fsprogs (debugfs) for --ssh-key offline pre-seeding. Run: brew install e2fsprogs"
                fi
            elif ! command -v debugfs >/dev/null 2>&1 && [[ ! -x /sbin/debugfs ]]; then
                log_fatal "Linux requires e2fsprogs (debugfs) for --ssh-key offline pre-seeding. Run: sudo apt-get install e2fsprogs"
            fi
        fi
        log_info "SSH Key Pre-Seed   : ${resolved_ssh_key}${cli_ssh_user:+ (user=${cli_ssh_user})}"
    fi

    if [[ "$require_512b_sector" == "true" && "$require_4kn_sector" == "true" ]]; then
        log_fatal "Manifest error in ${manifest_path}: require_512b_sector and require_4kn_sector are mutually exclusive."
    fi
    if [[ "$require_512b_sector" == "true" ]] && (( logical_sector_bytes > 0 && logical_sector_bytes != 512 )); then
        log_fatal "Safety Interlock: ${block_dev} (${media_name}) uses ${logical_sector_bytes}-byte logical sectors (4Kn), but ${board_name} (${medium}) GPT image requires 512-byte logical sectors (512e). Reformat the NVMe namespace to 512B LBA first on Linux (inspect with 'sudo nvme id-ns -H ${block_dev}', then 'sudo nvme format ${block_dev} --lbaf=0')."
    fi
    if [[ "$require_4kn_sector" == "true" ]] && (( logical_sector_bytes > 0 && logical_sector_bytes != 4096 )); then
        log_fatal "Safety Interlock: ${block_dev} (${media_name}) uses ${logical_sector_bytes}-byte logical sectors (512e), but ${board_name} (${medium}) GPT image requires 4096-byte logical sectors (4Kn). Reformat the NVMe namespace to 4096B LBA first on Linux (inspect with 'sudo nvme id-ns -H ${block_dev}', then 'sudo nvme format ${block_dev} --lbaf=<4kn_idx>'), or use USB-C fastboot ('rvdk flash ${board_tag} ufs') to flash onboard SPI NOR + UFS/NVMe directly."
    fi

    if (( disk_bytes > 0 && disk_bytes < min_bytes )); then
        log_fatal "Target media (${media_name}) is smaller than minimum ${min_size_gib} GiB required for ${board_name}."
    fi

    if (( disk_bytes > max_safe_bytes )) && [[ "$force_large_disk" != "true" ]]; then
        log_fatal "Safety Interlock: ${block_dev} (${media_name}) exceeds ${max_safe_gib} GiB. Pass --force if wiping a large drive is intentional."
    fi

    if [[ "$dry_run" == "true" ]]; then
        local plan_source=""
        if [[ -n "$image_path" ]]; then
            image_path="${image_path/#\~/$REAL_HOME}"
            [[ ! -f "$image_path" ]] && log_fatal "Custom image file not found: ${image_path}"
            local dry_img_bytes
            dry_img_bytes="$(wc -c < "$image_path" | tr -dc '0-9')"
            [[ -z "$dry_img_bytes" ]] && dry_img_bytes=0
            if [[ "$image_path" != *.7z && "$image_path" != *.7z.[0-9][0-9][0-9] ]] && (( dry_img_bytes < min_image_bytes )); then
                log_fatal "Safety Interlock: ${image_path} is only ${dry_img_bytes} bytes (< ${min_image_mib} MiB). Refusing to write!"
            fi
            plan_source="custom=${image_path}"
        elif [[ -n "$manifest_parts" ]]; then
            local part_cnt=0 _pl
            while IFS= read -r _pl; do
                [[ -n "$_pl" ]] && part_cnt=$(( part_cnt + 1 ))
            done <<< "$manifest_parts"
            plan_source="multipart=${part_cnt}x7z -> ${default_img}"
        else
            plan_source="manifest=${default_img:-<none>}"
        fi
        local sector_display="unknown"
        (( logical_sector_bytes > 0 )) && sector_display="${logical_sector_bytes}B"
        log_ok "[DRY-RUN] Safety interlocks passed for ${board_id} (${medium}) -> ${block_dev} (${media_name}, sector=${sector_display}, mode=${flash_mode}, ${plan_source}, gpt_fixup=${gpt_fixup}${resolved_ssh_key:+, ssh_key=${resolved_ssh_key}}); zero downloads or disk writes performed."
        return 0
    fi

    # ==========================================================================
    # 2. RESOLVE IMAGE & FAIL-CLOSED SHA-256 VERIFICATION
    # ==========================================================================
    _rvdk_flash_register_cleanup

    if [[ -n "$image_path" ]]; then
        image_path="${image_path/#\~/$REAL_HOME}"
        [[ ! -f "$image_path" ]] && log_fatal "Custom image file not found: ${image_path}"
        log_info "Using custom image : ${image_path}"
        if [[ -n "$cli_sha256" ]]; then
            _rvdk_flash_verify_sha256 "$image_path" "" "" "$cli_sha256" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "false"
        fi
        case "$image_path" in
            *.7z|*.7z.[0-9][0-9][0-9])
                local custom_fp_input="" custom_fp="" custom_stage_dir="" custom_stage_stamp=""
                if [[ "$image_path" == *.7z.[0-9][0-9][0-9] ]]; then
                    local vol_prefix="${image_path%.[0-9][0-9][0-9]}"
                    local vol_file
                    for vol_file in "${vol_prefix}".[0-9][0-9][0-9]; do
                        [[ -f "$vol_file" ]] || continue
                        custom_fp_input+="$(rvdk_sha256_file "$vol_file") $(basename "$vol_file")"$'\n'
                    done
                else
                    custom_fp_input="$(rvdk_sha256_file "$image_path") $(basename "$image_path")"$'\n'
                fi
                custom_fp="$(printf '%s' "$custom_fp_input" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
                mkdir -p "$cache_dir"
                custom_stage_dir="${cache_dir}/${board_tag}-${medium}-stage"
                custom_stage_stamp="${cache_dir}/${board_tag}-${medium}-stage.rvdk-stage.sha256"
                _rvdk_flash_extract_7z_to_stage "$image_path" "$custom_stage_dir" "$custom_stage_stamp" "" "$custom_fp" "" "$skip_sha256" "$REAL_USER" "$os_type"
                image_path="$_RVDK_FLASH_STAGED_IMG"
                ;;
        esac
    elif [[ -n "$manifest_parts" ]]; then
        [[ -z "$default_img" ]] && log_fatal "Multi-part manifest for ${board_id} (${medium}) requires target 'image' filename."
        mkdir -p "$cache_dir"
        local part_line p_name p_url p_sha p_path p_primary_url p_active_url first_part_path=""
        local combined_sha_input=""
        while IFS= read -r part_line; do
            [[ -n "$part_line" ]] || continue
            IFS='|' read -r p_name p_url p_sha <<< "$part_line"
            p_path="${cache_dir}/${p_name}"
            p_primary_url="${mirror_url}/${p_name}"
            p_active_url="$p_primary_url"
            [[ -z "$first_part_path" ]] && first_part_path="$p_path"
            if [[ -f "$p_path" ]]; then
                log_ok "Found cached volume: ${p_path}"
            else
                log_info "Downloading ${p_primary_url}..."
                if _rvdk_flash_download_to_part "$p_primary_url" "${p_path}.part"; then
                    mv -f "${p_path}.part" "$p_path"
                    _RVDK_FLASH_PART_FILE=""
                    chown "$REAL_USER" "$p_path" 2>/dev/null || true
                    log_ok "Cached volume      : ${p_path}"
                elif [[ -n "$p_url" && "$p_url" != "$p_primary_url" ]]; then
                    rm -f "${p_path}.part" 2>/dev/null || true
                    _RVDK_FLASH_PART_FILE=""
                    log_warn "Primary mirror unreachable; falling back to ${p_url}..."
                    p_active_url="$p_url"
                    if ! _rvdk_flash_download_to_part "$p_url" "${p_path}.part"; then
                        rm -f "${p_path}.part" 2>/dev/null || true
                        _RVDK_FLASH_PART_FILE=""
                        log_fatal "Failed to download volume ${p_url}."
                    fi
                    mv -f "${p_path}.part" "$p_path"
                    _RVDK_FLASH_PART_FILE=""
                    chown "$REAL_USER" "$p_path" 2>/dev/null || true
                    log_ok "Cached fallback volume: ${p_path}"
                else
                    rm -f "${p_path}.part" 2>/dev/null || true
                    _RVDK_FLASH_PART_FILE=""
                    log_fatal "Failed to download volume ${p_primary_url}."
                fi
            fi
            _rvdk_flash_verify_sha256 "$p_path" "${p_path}.sha256" "${p_active_url}.sha256" "$p_sha" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "true"
            combined_sha_input+="${p_sha:-$(rvdk_sha256_file "$p_path")} ${p_name}"$'\n'
        done <<< "$manifest_parts"

        local parts_fingerprint=""
        parts_fingerprint="$(printf '%s' "$combined_sha_input" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
        local mp_stage_dir="${cache_dir}/${board_tag}-${medium}-stage"
        local mp_stage_stamp="${cache_dir}/${board_tag}-${medium}-stage.rvdk-stage.sha256"
        _rvdk_flash_extract_7z_to_stage "$first_part_path" "$mp_stage_dir" "$mp_stage_stamp" "$default_img" "$parts_fingerprint" "$extracted_md5" "$skip_sha256" "$REAL_USER" "$os_type"
        image_path="$_RVDK_FLASH_STAGED_IMG"
        if [[ -n "$cli_sha256" ]]; then
            _rvdk_flash_verify_sha256 "$image_path" "" "" "$cli_sha256" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "false"
        fi
    else
        [[ -z "$default_img" ]] && log_fatal "No default image configured for ${board_id} (${medium}). Pass --image /path/to/img."
        mkdir -p "$cache_dir"
        image_path="${cache_dir}/${default_img}"
        local sha_path="${image_path}.sha256"
        local primary_url="${custom_url:-${mirror_url}/${default_img}}"
        local active_url="$primary_url"
        local active_pinned_sha="${cli_sha256:-$manifest_sha}"

        if [[ -f "$image_path" ]]; then
            log_ok "Found cached image : ${image_path}"
        elif [[ -n "$fallback_url" && -f "${cache_dir}/$(basename "$fallback_url")" ]]; then
            image_path="${cache_dir}/$(basename "$fallback_url")"
            sha_path="${image_path}.sha256"
            active_url="$fallback_url"
            active_pinned_sha="${cli_sha256:-$fallback_sha}"
            log_ok "Found cached upstream image: ${image_path}"
        else
            log_info "Downloading ${primary_url}..."
            if _rvdk_flash_download_to_part "$primary_url" "${image_path}.part"; then
                mv -f "${image_path}.part" "$image_path"
                _RVDK_FLASH_PART_FILE=""
                chown "$REAL_USER" "$image_path" 2>/dev/null || true
                log_ok "Cached ${image_path}"
            elif [[ -n "$fallback_url" ]]; then
                rm -f "${image_path}.part" 2>/dev/null || true
                _RVDK_FLASH_PART_FILE=""
                log_warn "Primary mirror unreachable; falling back to ${fallback_url}..."
                image_path="${cache_dir}/$(basename "$fallback_url")"
                sha_path="${image_path}.sha256"
                active_url="$fallback_url"
                active_pinned_sha="${cli_sha256:-$fallback_sha}"
                if ! _rvdk_flash_download_to_part "$fallback_url" "${image_path}.part"; then
                    rm -f "${image_path}.part" 2>/dev/null || true
                    _RVDK_FLASH_PART_FILE=""
                    log_fatal "Failed to download ${fallback_url}."
                fi
                mv -f "${image_path}.part" "$image_path"
                _RVDK_FLASH_PART_FILE=""
                chown "$REAL_USER" "$image_path" 2>/dev/null || true
                log_ok "Cached fallback image ${image_path}"
            else
                rm -f "${image_path}.part" 2>/dev/null || true
                _RVDK_FLASH_PART_FILE=""
                log_fatal "Failed to download ${primary_url}."
            fi
        fi

        _rvdk_flash_verify_sha256 "$image_path" "$sha_path" "${active_url}.sha256" "$active_pinned_sha" "$skip_sha256" "$REAL_USER" "$allow_remote_sha256" "true"
    fi

    _rvdk_require_decompressor "$image_path" "$os_type"

    local img_size_bytes
    img_size_bytes="$(wc -c < "$image_path" | tr -dc '0-9')"
    if (( img_size_bytes < min_image_bytes )); then
        log_fatal "Safety Interlock: ${image_path} is only ${img_size_bytes} bytes (< ${min_image_mib} MiB). Refusing to write!"
    fi
    case "$image_path" in
        *.zst|*.xz|*.bz2|*.gz) ;;
        *)
            if (( disk_bytes > 0 && img_size_bytes > disk_bytes )); then
                log_fatal "Safety Interlock: ${image_path} (${img_size_bytes} bytes) exceeds target ${block_dev} capacity (${disk_bytes} bytes). Use a larger drive!"
            fi
            ;;
    esac

    local expected_gpt_sector=""
    if [[ "$require_4kn_sector" == "true" ]]; then
        expected_gpt_sector="4096"
    elif [[ "$require_512b_sector" == "true" ]]; then
        expected_gpt_sector="512"
    elif (( logical_sector_bytes == 4096 || logical_sector_bytes == 512 )); then
        expected_gpt_sector="$logical_sector_bytes"
    fi

    if [[ "$gpt_fixup" == "true" ]]; then
        _rvdk_flash_verify_gpt_image "$image_path" "$expected_gpt_sector"
    fi

    if [[ "$skip_confirm" != "true" ]]; then
        printf "\033[1;33m[CONFIRM]\033[0m Erase %s (%s) and write %s (%s)? [y/N]: " \
            "$block_dev" "$media_name" "$(basename "$image_path")" "$flash_mode"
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

    # ==========================================================================
    # 3. EXECUTE FLASH STRATEGY (raw vs uboot_ext4)
    # ==========================================================================

    local need_sudo="true"
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        need_sudo="false"
    elif [[ "$os_type" == "Darwin" && -r "$raw_dev" && -w "$raw_dev" ]]; then
        need_sudo="false"
    fi

    if [[ "$flash_mode" == "uboot_ext4" ]]; then
        [[ -z "$uboot_payload" ]] && log_fatal "uboot_ext4 mode requires 'uboot_payload' in ${manifest_path}."
        if [[ -z "$fs_label" ]]; then
            local upper_tag
            upper_tag="$(printf '%s' "$board_tag" | tr '[:lower:]-' '[:upper:]_')"
            fs_label="${upper_tag:0:8}_REC"
        fi

        local stage_dir="${cache_dir}/${board_tag}-${medium}-stage"
        mkdir -p "$stage_dir"
        local staged_img="${stage_dir}/${uboot_payload}"
        local stage_stamp="${cache_dir}/${board_tag}-${medium}-stage.rvdk-stage.sha256"

        if [[ "$image_path" == "$staged_img" ]]; then
            log_info "Using uncompressed payload at ${staged_img}"
        else
            local src_sha256 stage_reuse="false"
            src_sha256="$(rvdk_sha256_file "$image_path")"
            if [[ -f "$staged_img" ]]; then
                if [[ -f "$stage_stamp" ]]; then
                    local rec_src_sha="" rec_staged_sha="" cur_staged_sha=""
                    read -r rec_src_sha rec_staged_sha _ < "$stage_stamp" || true
                    if [[ "$rec_src_sha" =~ ^[0-9a-f]{64}$ && "$rec_staged_sha" =~ ^[0-9a-f]{64}$ && "$rec_src_sha" == "$src_sha256" ]]; then
                        cur_staged_sha="$(rvdk_sha256_file "$staged_img")"
                        if [[ "$cur_staged_sha" == "$rec_staged_sha" ]]; then
                            stage_reuse="true"
                        else
                            log_warn "Staged payload ${staged_img} failed SHA-256 verification (expected ${rec_staged_sha}, got ${cur_staged_sha}); re-decompressing atomically."
                        fi
                    else
                        log_warn "Staged payload ${staged_img} does not match source archive SHA-256; re-decompressing atomically."
                    fi
                else
                    log_warn "Staged payload ${staged_img} is missing verification sidecar (${stage_stamp}); re-decompressing atomically."
                fi
            fi

            if [[ "$stage_reuse" == "true" ]]; then
                rm -f "${staged_img}.rvdk-stage.sha256" 2>/dev/null || true
                log_ok "Reusing verified decompressed staging payload: ${staged_img}"
            else
                log_info "Decompressing U-Boot payload to ${staged_img}..."
                _rvdk_flash_register_cleanup
                rm -f "$stage_stamp" 2>/dev/null || true
                find "$stage_dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
                local tmp_img decomp_rc=0
                tmp_img="$(mktemp "${staged_img}.tmp.XXXXXX")"
                _RVDK_TMPFILES+=("$tmp_img")
                case "$image_path" in
                    *.zst) zstd -dc "$image_path" > "$tmp_img" || decomp_rc=$? ;;
                    *.xz)  xz -dc "$image_path" > "$tmp_img" || decomp_rc=$? ;;
                    *.bz2) bzip2 -dc "$image_path" > "$tmp_img" || decomp_rc=$? ;;
                    *.gz)  gzip -dc "$image_path" > "$tmp_img" || decomp_rc=$? ;;
                    *)     cp "$image_path" "$tmp_img" || decomp_rc=$? ;;
                esac
                if (( decomp_rc != 0 )); then
                    rm -f "$tmp_img" 2>/dev/null || true
                    if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                        _rvdk_untrack_tmpfile "$tmp_img"
                    fi
                    log_fatal "Failed to decompress U-Boot payload from ${image_path} (exit ${decomp_rc})."
                fi
                mv -f "$tmp_img" "$staged_img"
                if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                    _rvdk_untrack_tmpfile "$tmp_img"
                fi
                local staged_sha256
                staged_sha256="$(rvdk_sha256_file "$staged_img")"
                printf '%s %s\n' "$src_sha256" "$staged_sha256" | rvdk_atomic_write "$stage_stamp" 0644
                chown "$REAL_USER" "$stage_stamp" 2>/dev/null || true
                chown -R "$REAL_USER" "$stage_dir" 2>/dev/null || true
                log_ok "Staged payload: ${staged_img}"
            fi
        fi

        [[ "$need_sudo" == "true" ]] && sudo -v
        if [[ "$os_type" == "Darwin" ]]; then
            # On macOS, running `mkfs.ext4 -d` directly against `/dev/rdiskN` emits millions
            # of uncoalesced 4 KiB synchronous USB writes (~1.5 MB/s -> ~85 min for 7.8 GiB).
            # Build the ext4 filesystem image on local SSD first, then stream sequentially at
            # `bs=4m` with live progress via `_rvdk_flash_stream_raw`.
            _rvdk_flash_register_cleanup
            local stage_bytes=0 _sf="" _sf_sz=""
            while IFS= read -r _sf; do
                [[ -n "$_sf" ]] || continue
                _sf_sz="$(stat -f%z "$_sf" 2>/dev/null || wc -c < "$_sf" | tr -dc '0-9')"
                [[ "$_sf_sz" =~ ^[0-9]+$ ]] && stage_bytes=$(( stage_bytes + _sf_sz ))
            done < <(find "$stage_dir" -type f)

            local ext4_overhead=$(( stage_bytes / 16 ))
            (( ext4_overhead < 268435456 )) && ext4_overhead=268435456
            local ext4_bytes=$(( stage_bytes + ext4_overhead ))
            # Align up to 4 MiB boundary so `dd bs=4m` writes exact full blocks to /dev/rdiskN
            ext4_bytes=$(( ((ext4_bytes + 4194303) / 4194304) * 4194304 ))
            if (( disk_bytes > 0 && ext4_bytes > disk_bytes )); then
                local clamped_bytes=$(( (disk_bytes / 4194304) * 4194304 ))
                if (( clamped_bytes < stage_bytes + 67108864 )); then
                    log_fatal "Target media (${media_name}) is too small for staged U-Boot ext4 payload (${stage_bytes} bytes)."
                fi
                ext4_bytes="$clamped_bytes"
            fi
            local ext4_blocks=$(( ext4_bytes / 4096 ))
            local ext4_mib=$(( ext4_bytes / 1048576 ))

            local ext4_tmp_base="${cache_dir}"
            [[ -d "$ext4_tmp_base" && -w "$ext4_tmp_base" ]] || ext4_tmp_base="${TMPDIR:-/tmp}"
            local tmp_ext4_img=""
            tmp_ext4_img="$(mktemp "${ext4_tmp_base}/.rvdk-${board_tag}-ext4.XXXXXX")"
            _RVDK_TMPFILES+=("$tmp_ext4_img")

            log_info "Building local U-Boot ext4 image (${fs_label}, ${ext4_mib} MiB) before streaming..."
            local mkfs_rc=0
            "$mkfs_ext4" -F -b 4096 -m 0 -i 262144 -L "$fs_label" \
                -O ^metadata_csum_seed,^orphan_file \
                -d "$stage_dir" \
                "$tmp_ext4_img" "$ext4_blocks" || mkfs_rc=$?
            if (( mkfs_rc != 0 )); then
                rm -f "$tmp_ext4_img" 2>/dev/null || true
                if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                    _rvdk_untrack_tmpfile "$tmp_ext4_img"
                fi
                return "$mkfs_rc"
            fi

            log_info "Unmounting ${block_dev} and streaming ${ext4_mib} MiB ext4 image to ${raw_dev} (bs=4m)..."
            _rvdk_darwin_unmount_disk "$block_dev"
            local stream_rc=0
            _rvdk_flash_stream_raw "$os_type" "$block_dev" "$raw_dev" "$tmp_ext4_img" "4m" \
                "of=${raw_dev}" "bs=4m" "status=progress" || stream_rc=$?
            rm -f "$tmp_ext4_img" 2>/dev/null || true
            if typeset -f _rvdk_untrack_tmpfile >/dev/null 2>&1; then
                _rvdk_untrack_tmpfile "$tmp_ext4_img"
            fi
            (( stream_rc == 0 )) || return "$stream_rc"
            sync
            diskutil eject "$block_dev"
        else
            log_info "Unmounting ${block_dev}, formatting U-Boot ext4 (${fs_label}), and staging payload..."
            _rvdk_flash_unmount_dev_children "$block_dev" "true"
            _rvdk_run_priv wipefs -a "$block_dev"
            _rvdk_run_priv "$mkfs_ext4" -F -b 4096 -L "$fs_label" \
                -O ^metadata_csum_seed,^orphan_file \
                "$block_dev"

            _RVDK_FLASH_TMP_MNT="$(mktemp -d "/tmp/rvdk_${board_tag}_usb.XXXXXX")"
            _rvdk_run_priv mount "$block_dev" "$_RVDK_FLASH_TMP_MNT"
            _rvdk_run_priv cp -v "$staged_img" "${_RVDK_FLASH_TMP_MNT}/${uboot_payload}"
            sync
            _rvdk_run_priv umount "$_RVDK_FLASH_TMP_MNT"
            rmdir "$_RVDK_FLASH_TMP_MNT"
            _RVDK_FLASH_TMP_MNT=""
            _rvdk_run_priv eject "$block_dev" 2>/dev/null || true
        fi
    elif [[ "$flash_mode" == "raw" ]]; then
        [[ "$need_sudo" == "true" ]] && sudo -v

        if [[ "$os_type" == "Darwin" ]]; then
            log_info "Unmounting ${block_dev} via diskutil..."
            _rvdk_darwin_unmount_disk "$block_dev"
        else
            log_info "Unmounting active partitions on ${block_dev}..."
            _rvdk_flash_unmount_dev_children "$block_dev" "true"
        fi

        # Clear stale backup GPT header at the tail of reused media so MBR first-boot resize expands cleanly.
        # Skip when gpt_fixup=true because _rvdk_flash_fixup_gpt_backup rewrites the tail backup GPT after
        # streaming (and on macOS a separate write+close on /dev/rdiskN triggers an IOKit/FSKit reprobe).
        if [[ "$os_type" != "Darwin" ]] && command -v wipefs >/dev/null 2>&1; then
            _rvdk_run_priv wipefs -af "$block_dev" >/dev/null 2>&1 || true
        fi
        if [[ "$gpt_fixup" != "true" ]] && (( disk_bytes >= 4194304 && disk_bytes % 512 == 0 )); then
            local tail_bs=512 tail_count=2048 tail_seek=0
            if (( disk_bytes % 1048576 == 0 )); then
                tail_bs=1048576
                tail_count=1
            elif (( disk_bytes % 65536 == 0 )); then
                tail_bs=65536
                tail_count=16
            elif (( disk_bytes % 4096 == 0 )); then
                tail_bs=4096
                tail_count=256
            fi
            tail_seek=$(( (disk_bytes / tail_bs) - tail_count ))
            _rvdk_dev_priv "$raw_dev" dd if=/dev/zero of="$raw_dev" bs="$tail_bs" seek="$tail_seek" count="$tail_count" status=none 2>/dev/null || true
            if [[ "$os_type" == "Darwin" ]]; then
                sleep 0.5
                _rvdk_darwin_unmount_disk "$block_dev" "true" || true
            fi
        fi

        local dd_bs="4M"
        [[ "$os_type" == "Darwin" ]] && dd_bs="4m"
        local dd_pipe_args=("of=${raw_dev}" "bs=${dd_bs}" "status=progress")
        if dd if=/dev/zero of=/dev/null bs=512 count=1 iflag=fullblock status=none 2>/dev/null; then
            dd_pipe_args+=("iflag=fullblock")
        fi

        log_info "Streaming image to ${raw_dev} (bs=${dd_bs})..."
        _rvdk_flash_stream_raw "$os_type" "$block_dev" "$raw_dev" "$image_path" "$dd_bs" "${dd_pipe_args[@]}"

        log_info "Flushing write buffers (sync)..."
        sync

        if [[ "$gpt_fixup" == "true" ]]; then
            local fixup_sector="${expected_gpt_sector:-512}"
            if (( logical_sector_bytes == 4096 || logical_sector_bytes == 512 )); then
                fixup_sector="$logical_sector_bytes"
            fi
            _rvdk_flash_fixup_gpt_backup "$os_type" "$block_dev" "$raw_dev" "$disk_bytes" "$fixup_sector"
            sync
        fi

        _rvdk_flash_postprocess_raw \
            "$os_type" \
            "$block_dev" \
            "$root_part" \
            "$effective_root_label" \
            "$regen_root_uuid" \
            "$emmc_uboot_boot0" \
            "$board_arch" \
            "$resolved_ssh_key" \
            "$cli_ssh_user"

        if [[ "$os_type" == "Darwin" ]]; then
            diskutil eject "$block_dev"
        elif [[ "$(basename "$block_dev")" != mmcblk* && "$(basename "$block_dev")" != nvme* ]]; then
            _rvdk_run_priv eject "$block_dev" 2>/dev/null || true
        fi
    else
        log_fatal "Unsupported flash mode '${flash_mode}' in ${manifest_path}."
    fi

    log_ok "${board_name} (${medium}) media is ready on ${block_dev}!"
    if [[ -n "$post_notes" ]]; then
        printf "\n%s\n" "$post_notes"
    fi
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
    rvdk_flash_main "$@"
fi
