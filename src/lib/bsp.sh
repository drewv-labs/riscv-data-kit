#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Layer 2 Silicon BSP Primitives Library
# Path: riscv-data-kit/src/lib/bsp.sh
#
# Shared idempotent primitives across ESWIN, SiFive, StarFive, SpacemiT,
# Tenstorrent, and UltraRISC silicon BSP scripts:
#   • Vendor U-Boot/DTB/UEFI dpkg confold protection & boot config backups
#   • SSH-safe wired NIC DHCP fallback persistence (never clobbers live routes)
#   • Deterministic SD/eMMC ext4 rootfs labeling (rvdk_sd_root / rvdk_emmc_root)
#   • Sleep/suspend/hibernate systemd target masking
#   • Persistent cpufreq performance governor (systemd + OpenWrt procd)
#   • KASLR-safe hardware PMU counter exposure (kptr_restrict=1 default)
# ==============================================================================

[[ -n "${_RVDK_BSP_SH_LOADED:-}" ]] && return 0
_RVDK_BSP_SH_LOADED=1

if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    _RVDK_BSP_LIB_DIR=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        _RVDK_BSP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
    if [[ -n "$_RVDK_BSP_LIB_DIR" && -f "${_RVDK_BSP_LIB_DIR}/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_RVDK_BSP_LIB_DIR}/common.sh"
    fi
    unset _RVDK_BSP_LIB_DIR
fi

rvdk_bsp_read_dt_model() {
    local dt="Unknown"
    if [[ -r /proc/device-tree/model ]]; then
        dt="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "Unknown")"
    fi
    echo "$dt"
}

rvdk_bsp_protect_dpkg() {
    local conf_path="$1"
    local label="${2:-vendor U-Boot/DTB}"
    if [[ "${RVDK_ARCH:-}" == "riscv32" || "${RVDK_MMU:-}" == "none" ]]; then
        log_skip "riscv32/nommu target (${RVDK_SOC:-espressif/esp32p4}); skipping APT/dpkg confold hook"
        return 0
    fi
    if ! command -v dpkg >/dev/null 2>&1 || ! command -v apt-get >/dev/null 2>&1 || [[ ! -d /etc/apt/apt.conf.d ]]; then
        log_skip "Non-APT rootfs (dpkg/apt-get absent); skipping dpkg confold hook"
        return 0
    fi
    local want='Dpkg::Options {
   "--force-confdef";
   "--force-confold";
};'
    if ! printf '%s\n' "$want" | cmp -s - "$conf_path" 2>/dev/null; then
        printf '%s\n' "$want" | rvdk_atomic_write "$conf_path" 0644
        log_ok "Configured dpkg confold protection for ${label} hooks (${conf_path})"
    else
        log_skip "${label} dpkg protection already active (${conf_path})"
    fi
}

rvdk_bsp_backup_boot_configs() {
    local backup_dir="${RVDK_BOOT_BACKUP_DIR:-/var/lib/rvdk/backups/boot}"
    local cfg encoded backup_path legacy_bak
    for cfg in "$@"; do
        [[ -n "$cfg" ]] || continue
        encoded="${cfg#/}"
        while [[ "$encoded" == /* ]]; do
            encoded="${encoded#/}"
        done
        encoded="${encoded//\//__}"
        backup_path="${backup_dir}/${encoded}.orig"
        legacy_bak="${cfg}.factory.bak"

        if [[ -f "$legacy_bak" && ! -L "$legacy_bak" ]]; then
            install -d -m 0755 "$backup_dir"
            if [[ ! -f "$backup_path" ]]; then
                cp -a "$legacy_bak" "$backup_path"
                log_ok "Migrated factory boot artifact to ${backup_path}"
            fi
            rm -f "$legacy_bak"
        elif [[ -f "$cfg" && ! -f "$backup_path" ]]; then
            install -d -m 0755 "$backup_dir"
            cp -a "$cfg" "$backup_path"
            log_ok "Backed up factory boot artifact to ${backup_path}"
        fi
    done
}

# Returns 0 when the NIC lacks a burned-in permanent hardware MAC address
# (e.g., UltraRISC UR-DP1000 stmmaceth reports `Permanent address: not set`
# while udev 99-default.link assigns a synthetic MAC with addr_assign_type=3).
# Netplan `match: macaddress:` compiles to `PermanentMACAddress=...`, which
# never matches such interfaces under systemd-networkd.
_rvdk_nic_lacks_permanent_mac() {
    local nic="$1"
    if command -v ethtool >/dev/null 2>&1; then
        local out="" perm=""
        out="$(ethtool -P "$nic" 2>/dev/null || true)"
        if [[ -n "$out" ]]; then
            perm="$(awk '{print tolower($NF)}' <<< "$out")"
            if [[ "$perm" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ && "$perm" != "00:00:00:00:00:00" ]]; then
                return 1
            fi
            return 0
        fi
    fi
    local assign_type=""
    assign_type="$(cat "/sys/class/net/${nic}/addr_assign_type" 2>/dev/null || true)"
    [[ -n "$assign_type" && "$assign_type" != "0" ]]
}

# Persist a fallback DHCP config ONLY when the node has no active network manager /
# default route ownership, preventing mid-SSH static IP drops during `netplan apply`.
# Exception: when stock cloud-init `/etc/netplan/50-cloud-init.yaml` pins `match: macaddress:`
# on a NIC with no permanent hardware MAC, replace it with a name-matched systemd-networkd
# stanza (using `netplan generate` if an active default route exists so SSH is never dropped).
rvdk_bsp_persist_wired_nic() {
    local prefix="$1"
    shift || true

    if [[ -f /etc/openwrt_release ]]; then
        log_skip "OpenWrt netifd manages network interfaces (/etc/config/network); leaving untouched"
        return 0
    fi
    if ! command -v ip >/dev/null 2>&1; then
        log_skip "iproute2 'ip' command absent; skipping NIC persistence"
        return 0
    fi

    local target_nic="${RVDK_PRIMARY_NIC:-}"
    if [[ -z "$target_nic" || "$target_nic" == wl* ]]; then
        target_nic=""
        local cand
        for cand in "$@"; do
            if ip link show "$cand" >/dev/null 2>&1; then
                target_nic="$cand"
                break
            fi
        done
    fi

    if [[ -z "$target_nic" ]] || ! ip link show "$target_nic" >/dev/null 2>&1; then
        log_skip "No candidate wired NIC ($*) detected; skipping NIC persistence"
        return 0
    fi

    if command -v netplan >/dev/null 2>&1 && [[ -d /etc/netplan ]]; then
        local ci_np="/etc/netplan/50-cloud-init.yaml"
        if [[ -f "$ci_np" ]] \
           && grep -qE '^[[:space:]]*macaddress:' "$ci_np" 2>/dev/null \
           && ! grep -qE '^[[:space:]]*(addresses|routes):' "$ci_np" 2>/dev/null \
           && _rvdk_nic_lacks_permanent_mac "$target_nic"; then
            rvdk_bsp_backup_boot_configs "$ci_np"
            mkdir -p /etc/cloud/cloud.cfg.d
            printf 'network: {config: disabled}\n' | rvdk_atomic_write "/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg" 0644
            rm -f "$ci_np"
            local np_file="/etc/netplan/01-${prefix}-${target_nic}.yaml"
            cat <<EOF | rvdk_atomic_write "$np_file" 0600
network:
  version: 2
  ethernets:
    ${target_nic}:
      renderer: networkd
      dhcp4: true
      dhcp-identifier: mac
      optional: true
EOF
            if command -v systemctl >/dev/null 2>&1; then
                systemctl enable systemd-networkd.service >/dev/null 2>&1 || true
            fi
            if ip -4 route show default 2>/dev/null | grep -q "dev ${target_nic}"; then
                netplan generate >/dev/null 2>&1 || true
                log_ok "Replaced broken MAC-matched ${ci_np} with name-matched systemd-networkd DHCP for ${target_nic} in ${np_file} (takes effect on reboot; active SSH preserved)"
            else
                netplan apply
                log_ok "Replaced broken MAC-matched ${ci_np} with name-matched systemd-networkd DHCP for ${target_nic} in ${np_file}"
            fi
            return 0
        fi

        # Never overwrite or re-apply Netplan if any existing YAML or NetworkManager already governs networking
        if grep -rqE "(${target_nic}|NetworkManager|ethernets:|macaddress:)" /etc/netplan/ 2>/dev/null; then
            log_skip "Netplan configuration already present in /etc/netplan/; preserving active network state"
            return 0
        fi
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager.service 2>/dev/null; then
            log_skip "NetworkManager is actively managing networking; skipping Netplan override"
            return 0
        fi
        if grep -rqE "(^|[[:space:]])Name=${target_nic}([[:space:]]|$)" /etc/systemd/network/ 2>/dev/null; then
            log_skip "systemd-networkd unit already configured for '${target_nic}'; preserving active network state"
            return 0
        fi

        local np_file="/etc/netplan/01-${prefix}-${target_nic}.yaml"
        cat <<EOF | rvdk_atomic_write "$np_file" 0600
network:
  version: 2
  ethernets:
    ${target_nic}:
      renderer: networkd
      dhcp4: true
      optional: true
EOF
        if command -v systemctl >/dev/null 2>&1; then
            systemctl enable systemd-networkd.service >/dev/null 2>&1 || true
        fi
        if ip -4 route show default 2>/dev/null | grep -q "dev ${target_nic}"; then
            netplan generate >/dev/null 2>&1 || true
            log_ok "Persisted fallback systemd-networkd DHCP for ${target_nic} in ${np_file} (takes effect on reboot; active SSH preserved)"
        else
            netplan apply
            log_ok "Persisted fallback DHCP configuration for ${target_nic} in ${np_file}"
        fi
    elif [[ -d /etc/network/interfaces.d ]]; then
        if grep -rqE "iface[[:space:]]+${target_nic}([[:space:]]|$)" /etc/network/ 2>/dev/null; then
            log_skip "Interface '${target_nic}' already persisted in /etc/network/"
        elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager.service 2>/dev/null; then
            log_skip "NetworkManager is active; skipping /etc/network/interfaces.d/${target_nic}"
        else
            cat <<EOF | rvdk_atomic_write "/etc/network/interfaces.d/${target_nic}" 0644
allow-hotplug ${target_nic}
iface ${target_nic} inet dhcp
EOF
            log_ok "Persisted ${target_nic} DHCP configuration in /etc/network/interfaces.d/${target_nic}"
        fi
    fi
}

_RVDK_BSP_TMP_MNT="${_RVDK_BSP_TMP_MNT:-}"
_RVDK_BSP_TMP_BOOT_MNT="${_RVDK_BSP_TMP_BOOT_MNT:-}"

_rvdk_bsp_cleanup_tmp_mnt() {
    if [[ -n "${_RVDK_BSP_TMP_BOOT_MNT:-}" && -d "${_RVDK_BSP_TMP_BOOT_MNT}" ]]; then
        if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "${_RVDK_BSP_TMP_BOOT_MNT}" 2>/dev/null; then
            umount "${_RVDK_BSP_TMP_BOOT_MNT}" 2>/dev/null || umount -l "${_RVDK_BSP_TMP_BOOT_MNT}" 2>/dev/null || true
        else
            umount "${_RVDK_BSP_TMP_BOOT_MNT}" 2>/dev/null || true
        fi
        _RVDK_BSP_TMP_BOOT_MNT=""
    fi
    if [[ -n "${_RVDK_BSP_TMP_MNT:-}" && -d "${_RVDK_BSP_TMP_MNT}" ]]; then
        if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "${_RVDK_BSP_TMP_MNT}" 2>/dev/null; then
            umount "${_RVDK_BSP_TMP_MNT}" 2>/dev/null || umount -l "${_RVDK_BSP_TMP_MNT}" 2>/dev/null || true
        else
            umount "${_RVDK_BSP_TMP_MNT}" 2>/dev/null || true
        fi
        rmdir "${_RVDK_BSP_TMP_MNT}" 2>/dev/null || true
    fi
    _RVDK_BSP_TMP_MNT=""
}

# Backwards-compatible wrapper delegating to unified helper in lib/common.sh.
_rvdk_bsp_rewrite_label_token() { _rvdk_rewrite_label_token "$@"; }

# Parse one `lsblk -P -b -o PATH,TYPE,FSTYPE,SIZE,LABEL` line safely without `eval`.
# Sets: _RVDK_LSBLK_PATH, _RVDK_LSBLK_TYPE, _RVDK_LSBLK_FSTYPE, _RVDK_LSBLK_SIZE, _RVDK_LSBLK_LABEL
_rvdk_bsp_parse_lsblk_line() {
    local rest="${1:-}"
    _RVDK_LSBLK_PATH=""
    _RVDK_LSBLK_TYPE=""
    _RVDK_LSBLK_FSTYPE=""
    _RVDK_LSBLK_SIZE=""
    _RVDK_LSBLK_LABEL=""

    local pair_re='^([A-Za-z_][A-Za-z0-9_]*)="(([^"\\]|\\.)*)"[[:space:]]*(.*)$'
    while [[ -n "$rest" ]]; do
        rest="${rest#"${rest%%[![:space:]]*}"}"
        [[ -z "$rest" ]] && break
        if [[ "$rest" =~ $pair_re ]]; then
            local k="${BASH_REMATCH[1]}"
            local v="${BASH_REMATCH[2]}"
            rest="${BASH_REMATCH[4]}"
            case "$k" in
                PATH)   _RVDK_LSBLK_PATH="$v" ;;
                TYPE)   _RVDK_LSBLK_TYPE="$v" ;;
                FSTYPE) _RVDK_LSBLK_FSTYPE="$v" ;;
                SIZE)   _RVDK_LSBLK_SIZE="$v" ;;
                LABEL)  _RVDK_LSBLK_LABEL="$v" ;;
            esac
        else
            break
        fi
    done
}

_rvdk_bsp_select_root_part() {
    local dev_path="$1"
    local best_pref="" best_size_dev="" best_size=0
    local _line p_lbl_lc

    while IFS= read -r _line; do
        [[ -z "$_line" ]] && continue
        _rvdk_bsp_parse_lsblk_line "$_line"
        [[ "$_RVDK_LSBLK_TYPE" == "part" && "$_RVDK_LSBLK_FSTYPE" == "ext4" ]] || continue
        [[ "$_RVDK_LSBLK_SIZE" =~ ^[0-9]+$ ]] || _RVDK_LSBLK_SIZE=0
        (( _RVDK_LSBLK_SIZE >= 268435456 )) || continue
        p_lbl_lc="$(tr '[:upper:]' '[:lower:]' <<< "${_RVDK_LSBLK_LABEL:-}")"
        case "$p_lbl_lc" in
            boot|bootfs|opi_boot|armbi_boot|efi) continue ;;
            opi_root|armbi_root|rootfs|cloudimg-rootfs|writable|rvdk_*_root) best_pref="$_RVDK_LSBLK_PATH" ;;
        esac
        if (( _RVDK_LSBLK_SIZE > best_size )); then
            best_size="$_RVDK_LSBLK_SIZE"
            best_size_dev="$_RVDK_LSBLK_PATH"
        fi
    done < <(lsblk -P -b -o PATH,TYPE,FSTYPE,SIZE,LABEL "$dev_path" 2>/dev/null || true)

    printf '%s\n' "${best_pref:-$best_size_dev}"
}

_rvdk_bsp_select_boot_part() {
    local dev_path="$1"
    local root_part="$2"
    local _line p_lbl_lc
    while IFS= read -r _line; do
        [[ -z "$_line" ]] && continue
        _rvdk_bsp_parse_lsblk_line "$_line"
        [[ "$_RVDK_LSBLK_TYPE" == "part" && -n "$_RVDK_LSBLK_PATH" && "$_RVDK_LSBLK_PATH" != "$root_part" ]] || continue
        p_lbl_lc="$(tr '[:upper:]' '[:lower:]' <<< "${_RVDK_LSBLK_LABEL:-}")"
        if [[ -z "$p_lbl_lc" ]]; then
            p_lbl_lc="$(blkid -s LABEL -o value "$_RVDK_LSBLK_PATH" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
        fi
        case "$p_lbl_lc" in
            boot|bootfs|opi_boot|armbi_boot)
                printf '%s\n' "$_RVDK_LSBLK_PATH"
                return 0
                ;;
        esac
    done < <(lsblk -P -b -o PATH,TYPE,FSTYPE,SIZE,LABEL "$dev_path" 2>/dev/null || true)
    return 0
}

_rvdk_bsp_rewrite_boot_configs() {
    local root_prefix="$1"
    local old_uuid="$2"
    local new_uuid="$3"
    local old_lbl="$4"
    local new_lbl="$5"

    local canon_root=""
    if [[ -n "$root_prefix" ]]; then
        canon_root="$(readlink -f "$root_prefix" 2>/dev/null || true)"
        [[ -n "$canon_root" ]] || return 1

        local check_dir canon_dir
        for check_dir in etc boot boot/extlinux boot/boot boot/boot/extlinux boot/spacemit boot/efi; do
            if [[ -e "${root_prefix}/${check_dir}" || -L "${root_prefix}/${check_dir}" ]]; then
                canon_dir="$(readlink -f "${root_prefix}/${check_dir}" 2>/dev/null || true)"
                if [[ -z "$canon_dir" || ( "$canon_dir" != "$canon_root" && "$canon_dir" != "${canon_root}/"* ) ]]; then
                    return 1
                fi
            fi
        done
    fi

    local rel_cfg cfg_path target_cfg canon_cfg content updated
    for rel_cfg in \
        etc/fstab \
        boot/orangepiEnv.txt \
        boot/armbianEnv.txt \
        boot/env_k1-x.txt \
        boot/spacemit/env_k1-x.txt \
        boot/extlinux/extlinux.conf \
        boot/boot/extlinux/extlinux.conf \
        boot/efi/extlinux.conf \
        boot/uEnv.txt; do
        cfg_path="${root_prefix}/${rel_cfg}"
        target_cfg="$cfg_path"
        if [[ -n "$root_prefix" && ( -e "$cfg_path" || -L "$cfg_path" ) ]]; then
            canon_cfg="$(readlink -f "$cfg_path" 2>/dev/null || true)"
            if [[ -z "$canon_cfg" || "$canon_cfg" != "${canon_root}/"* ]]; then
                return 1
            fi
            target_cfg="$canon_cfg"
        fi
        [[ -f "$target_cfg" && ! -L "$target_cfg" ]] || continue

        content="$(cat "$target_cfg" 2>/dev/null || true)"
        [[ -n "$content" ]] || continue
        updated="$content"

        if [[ -n "$old_uuid" && -n "$new_uuid" && "$old_uuid" != "$new_uuid" ]] && grep -qF "$old_uuid" <<< "$updated" 2>/dev/null; then
            updated="$(_rvdk_rewrite_literal "$old_uuid" "$new_uuid" <<< "$updated")"
        fi
        if [[ -n "$old_lbl" && -n "$new_lbl" && "$old_lbl" != "$new_lbl" ]] && grep -qF "LABEL=${old_lbl}" <<< "$updated" 2>/dev/null; then
            updated="$(_rvdk_rewrite_label_token "$old_lbl" "$new_lbl" <<< "$updated")"
        fi

        if [[ "$updated" != "$content" ]] && ! printf '%s\n' "$updated" | cmp -s - "$target_cfg" 2>/dev/null; then
            if ! printf '%s\n' "$updated" | rvdk_atomic_write "$target_cfg" 0644; then
                return 1
            fi
        fi
    done
    return 0
}

_rvdk_bsp_rollback_peer_configs() {
    local root_part="$1"
    local boot_slice="$2"
    local revert_from_uuid="$3"
    local revert_to_uuid="$4"
    local revert_from_lbl="$5"
    local revert_to_lbl="$6"

    _RVDK_BSP_TMP_MNT="$(mktemp -d "/tmp/rvdk_mmc_uuid.XXXXXX")"
    if ! mount "$root_part" "$_RVDK_BSP_TMP_MNT" 2>/dev/null; then
        log_err "Rollback failed: unable to remount ${root_part} to restore boot configs."
        _rvdk_bsp_cleanup_tmp_mnt
        return 1
    fi
    if [[ -n "$boot_slice" ]]; then
        if [[ -L "${_RVDK_BSP_TMP_MNT}/boot" || ! -d "${_RVDK_BSP_TMP_MNT}/boot" ]] || ! mount "$boot_slice" "${_RVDK_BSP_TMP_MNT}/boot" 2>/dev/null; then
            log_err "Rollback failed: unable to remount ${boot_slice} to restore /boot configs."
            _rvdk_bsp_cleanup_tmp_mnt
            return 1
        fi
        _RVDK_BSP_TMP_BOOT_MNT="${_RVDK_BSP_TMP_MNT}/boot"
    fi

    local rb_ok="true"
    if ! _rvdk_bsp_rewrite_boot_configs "$_RVDK_BSP_TMP_MNT" "$revert_from_uuid" "$revert_to_uuid" "$revert_from_lbl" "$revert_to_lbl"; then
        log_err "Rollback failed: unable to restore original boot configs on ${root_part}."
        rb_ok="false"
    fi
    sync
    if [[ -n "${_RVDK_BSP_TMP_BOOT_MNT:-}" ]]; then
        if ! umount "$_RVDK_BSP_TMP_BOOT_MNT" 2>/dev/null; then
            log_err "Rollback warning: failed to unmount ${_RVDK_BSP_TMP_BOOT_MNT} cleanly."
            rb_ok="false"
        else
            _RVDK_BSP_TMP_BOOT_MNT=""
        fi
    fi
    if [[ -n "${_RVDK_BSP_TMP_MNT:-}" ]]; then
        if ! umount "$_RVDK_BSP_TMP_MNT" 2>/dev/null; then
            log_err "Rollback warning: failed to unmount ${_RVDK_BSP_TMP_MNT} cleanly."
            rb_ok="false"
        else
            rmdir "$_RVDK_BSP_TMP_MNT" 2>/dev/null || true
            _RVDK_BSP_TMP_MNT=""
        fi
    fi
    _rvdk_bsp_cleanup_tmp_mnt
    [[ "$rb_ok" == "true" ]]
}

# Converge non-colliding ext4 rootfs labels (`rvdk_sd_root` vs `rvdk_emmc_root`)
# and repair duplicate UUIDs across dual-populated SD + eMMC SBCs.
rvdk_bsp_converge_mmc_root_labels() {
    if [[ "${RVDK_ARCH:-}" == "riscv32" || "${RVDK_MMU:-}" == "none" ]]; then
        log_skip "riscv32/nommu target; skipping ext4 SD/eMMC label convergence"
        return 0
    fi
    if [[ -f /etc/openwrt_release ]]; then
        log_skip "OpenWrt rootfs; skipping ext4 SD/eMMC label convergence"
        return 0
    fi
    if ! command -v e2label >/dev/null 2>&1 || ! command -v lsblk >/dev/null 2>&1 || ! command -v blkid >/dev/null 2>&1; then
        log_skip "e2label/lsblk/blkid not present; skipping SD/eMMC label convergence"
        return 0
    fi

    local live_root="" live_uuid=""
    if command -v findmnt >/dev/null 2>&1; then
        live_root="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
    fi
    [[ -n "$live_root" && -b "$live_root" ]] && live_uuid="$(blkid -s UUID -o value "$live_root" 2>/dev/null || true)"

    # Normalize unsafe vendor ext4 writeback journaling & 10-minute commit=600 windows on live root
    if [[ -n "$live_root" && -b "$live_root" ]] && [[ "$(blkid -s TYPE -o value "$live_root" 2>/dev/null || true)" == "ext4" ]]; then
        local live_durability=()
        if command -v tune2fs >/dev/null 2>&1; then
            local live_def_opts=""
            live_def_opts="$(tune2fs -l "$live_root" 2>/dev/null | awk -F': *' '/^Default mount options:/ {print $2; exit}' || true)"
            if [[ " $live_def_opts " == *" journal_data_writeback "* ]]; then
                if tune2fs -o ^journal_data_writeback,journal_data_ordered "$live_root" >/dev/null 2>&1; then
                    live_durability+=("data=ordered")
                fi
            fi
        fi
        if [[ -f /etc/fstab ]] && grep -Eq '^[[:space:]]*[^#[:space:]]+[[:space:]]+/[[:space:]]+ext4[[:space:]]+[^[:space:]]*commit=[0-9]{2,}' /etc/fstab 2>/dev/null; then
            local _fstab_clean
            _fstab_clean="$(_rvdk_strip_fstab_commit < /etc/fstab)"
            if ! printf '%s\n' "$_fstab_clean" | cmp -s - /etc/fstab 2>/dev/null; then
                printf '%s\n' "$_fstab_clean" | rvdk_atomic_write /etc/fstab 0644
                mount -o remount,commit=5 / 2>/dev/null || true
                live_durability+=("-commit=600")
            fi
        fi
        if (( ${#live_durability[@]} > 0 )); then
            log_ok "Hardened live ext4 rootfs durability on ${live_root} (${live_durability[*]})"
        fi
    fi

    local sys_mmc mmc_name dev_type want_lbl mmc_kind
    local found_any="false"
    for sys_mmc in /sys/block/mmcblk*; do
        [[ -e "$sys_mmc" ]] || continue
        mmc_name="$(basename "$sys_mmc")"
        [[ "$mmc_name" =~ ^mmcblk[0-9]+$ ]] || continue

        if [[ ! -r "${sys_mmc}/device/type" ]]; then
            log_warn "Cannot read ${sys_mmc}/device/type; skipping ${mmc_name} without guessing SD/eMMC identity."
            continue
        fi
        dev_type="$(tr -d '[:space:]' < "${sys_mmc}/device/type" 2>/dev/null || true)"
        case "$dev_type" in
            SDIO) continue ;;
            SD|SDcombo)
                mmc_kind="SD"
                want_lbl="rvdk_sd_root"
                ;;
            MMC)
                mmc_kind="eMMC"
                want_lbl="rvdk_emmc_root"
                ;;
            *)
                log_warn "Unrecognized MMC device/type '${dev_type:-<empty>}' at ${sys_mmc}/device/type; skipping ${mmc_name}."
                continue
                ;;
        esac

        local root_part=""
        if [[ -n "$live_root" && "$live_root" == "/dev/${mmc_name}p"* ]]; then
            local live_fstype=""
            live_fstype="$(blkid -s TYPE -o value "$live_root" 2>/dev/null || true)"
            [[ "$live_fstype" == "ext4" ]] && root_part="$live_root"
        else
            root_part="$(_rvdk_bsp_select_root_part "/dev/${mmc_name}")"
        fi

        [[ -n "$root_part" && -b "$root_part" ]] || continue
        found_any="true"

        local cur_lbl=""
        cur_lbl="$(e2label "$root_part" 2>/dev/null | tr -d '[:space:]' || true)"

        if [[ "$root_part" == "$live_root" ]]; then
            if [[ "$cur_lbl" != "$want_lbl" ]]; then
                if [[ -n "$cur_lbl" ]]; then
                    _rvdk_bsp_rewrite_boot_configs "" "" "" "$cur_lbl" "$want_lbl"
                fi
                e2label "$root_part" "$want_lbl"
                log_ok "Labeled ${mmc_kind} ext4 rootfs: ${root_part} -> ${want_lbl}"
            else
                log_skip "${mmc_kind} ext4 rootfs label already converged (${root_part} = ${want_lbl})"
            fi
            continue
        fi

        # Peer MMC device: mount rootfs + sibling /boot BEFORE mutating superblocks via tune2fs -U / e2label
        local peer_uuid="" peer_mnt=""
        peer_uuid="$(blkid -s UUID -o value "$root_part" 2>/dev/null || true)"
        if command -v findmnt >/dev/null 2>&1; then
            peer_mnt="$(findmnt -rn -S "$root_part" -o TARGET 2>/dev/null | head -n1 || true)"
        fi

        local need_uuid_fix="false" need_label_fix="false"
        if [[ -n "$live_uuid" && -n "$peer_uuid" && "$peer_uuid" == "$live_uuid" ]] && command -v tune2fs >/dev/null 2>&1 && command -v e2fsck >/dev/null 2>&1; then
            need_uuid_fix="true"
        fi
        if [[ "$cur_lbl" != "$want_lbl" ]]; then
            need_label_fix="true"
        fi

        if [[ "$need_uuid_fix" != "true" && "$need_label_fix" != "true" ]]; then
            log_skip "${mmc_kind} ext4 rootfs label already converged (${root_part} = ${want_lbl})"
            continue
        fi

        if [[ -n "$peer_mnt" ]]; then
            log_warn "Peer ${mmc_kind} ext4 rootfs ${root_part} is already mounted at ${peer_mnt}; aborting peer UUID/label convergence without altering superblocks."
            continue
        fi

        local new_uuid=""
        if [[ "$need_uuid_fix" == "true" ]]; then
            local fsck_rc=0
            e2fsck -pf "$root_part" >/dev/null 2>&1 || fsck_rc=$?
            if (( fsck_rc <= 1 )); then
                new_uuid="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)"
                if [[ -z "$new_uuid" || "$new_uuid" == "$peer_uuid" ]]; then
                    log_warn "Unable to generate unique UUID for peer ${root_part}; aborting peer UUID/label convergence without mounting or altering superblocks."
                    continue
                fi
            else
                log_warn "e2fsck returned ${fsck_rc} on ${root_part}; aborting peer UUID/label convergence without mounting or altering superblocks."
                continue
            fi
        fi

        local boot_slice="" boot_mnt=""
        boot_slice="$(_rvdk_bsp_select_boot_part "/dev/${mmc_name}" "$root_part")"
        if [[ -n "$boot_slice" ]] && command -v findmnt >/dev/null 2>&1; then
            boot_mnt="$(findmnt -rn -S "$boot_slice" -o TARGET 2>/dev/null | head -n1 || true)"
            if [[ -n "$boot_mnt" ]]; then
                log_warn "Peer ${mmc_kind} boot partition ${boot_slice} is already mounted at ${boot_mnt}; aborting peer UUID/label convergence without altering superblocks."
                continue
            fi
        fi

        if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
            rvdk_register_cleanup _rvdk_bsp_cleanup_tmp_mnt
        fi
        _RVDK_BSP_TMP_MNT="$(mktemp -d "/tmp/rvdk_mmc_uuid.XXXXXX")"
        if ! mount "$root_part" "$_RVDK_BSP_TMP_MNT" 2>/dev/null; then
            log_warn "Failed to mount peer ${mmc_kind} rootfs ${root_part}; aborting peer UUID/label convergence without altering superblocks."
            _rvdk_bsp_cleanup_tmp_mnt
            continue
        fi

        if [[ -n "$boot_slice" ]]; then
            if [[ -L "${_RVDK_BSP_TMP_MNT}/boot" || ! -d "${_RVDK_BSP_TMP_MNT}/boot" ]] || ! mount "$boot_slice" "${_RVDK_BSP_TMP_MNT}/boot" 2>/dev/null; then
                log_warn "Failed to mount peer ${mmc_kind} boot partition ${boot_slice}; aborting peer UUID/label convergence without altering superblocks."
                _rvdk_bsp_cleanup_tmp_mnt
                continue
            fi
            _RVDK_BSP_TMP_BOOT_MNT="${_RVDK_BSP_TMP_MNT}/boot"
        fi

        local rewrite_old_uuid="" rewrite_new_uuid="" rewrite_old_lbl="" rewrite_new_lbl=""
        if [[ "$need_uuid_fix" == "true" ]]; then
            rewrite_old_uuid="$peer_uuid"
            rewrite_new_uuid="$new_uuid"
        fi
        if [[ "$need_label_fix" == "true" && -n "$cur_lbl" ]]; then
            rewrite_old_lbl="$cur_lbl"
            rewrite_new_lbl="$want_lbl"
        fi

        if ! _rvdk_bsp_rewrite_boot_configs "$_RVDK_BSP_TMP_MNT" "$rewrite_old_uuid" "$rewrite_new_uuid" "$rewrite_old_lbl" "$rewrite_new_lbl"; then
            log_warn "Failed to update boot configs on peer ${mmc_kind} (${root_part}); aborting peer UUID/label convergence without altering superblocks."
            _rvdk_bsp_rewrite_boot_configs "$_RVDK_BSP_TMP_MNT" "$rewrite_new_uuid" "$rewrite_old_uuid" "$rewrite_new_lbl" "$rewrite_old_lbl" || true
            _rvdk_bsp_cleanup_tmp_mnt
            continue
        fi

        sync
        if [[ -n "${_RVDK_BSP_TMP_BOOT_MNT:-}" ]]; then
            if ! umount "$_RVDK_BSP_TMP_BOOT_MNT" 2>/dev/null; then
                log_warn "Failed to unmount peer ${mmc_kind} boot partition ${_RVDK_BSP_TMP_BOOT_MNT}; aborting superblock mutation."
                _rvdk_bsp_cleanup_tmp_mnt
                continue
            fi
            _RVDK_BSP_TMP_BOOT_MNT=""
        fi
        if ! umount "$_RVDK_BSP_TMP_MNT" 2>/dev/null; then
            log_warn "Failed to unmount peer ${mmc_kind} rootfs ${_RVDK_BSP_TMP_MNT}; aborting superblock mutation."
            _rvdk_bsp_cleanup_tmp_mnt
            continue
        fi
        rmdir "$_RVDK_BSP_TMP_MNT" 2>/dev/null || true
        _RVDK_BSP_TMP_MNT=""

        if [[ "$need_uuid_fix" == "true" ]]; then
            local post_fsck_rc=0
            e2fsck -pf "$root_part" >/dev/null 2>&1 || post_fsck_rc=$?
            if (( post_fsck_rc > 1 )); then
                log_err "Post-unmount e2fsck returned ${post_fsck_rc} on ${root_part}; reverting rewritten boot configs."
                _rvdk_bsp_rollback_peer_configs "$root_part" "$boot_slice" "$rewrite_new_uuid" "$rewrite_old_uuid" "$rewrite_new_lbl" "$rewrite_old_lbl" || true
                return 1
            fi
            if ! tune2fs -U "$new_uuid" "$root_part" >/dev/null; then
                log_err "tune2fs -U failed on ${root_part}; reverting rewritten boot configs."
                _rvdk_bsp_rollback_peer_configs "$root_part" "$boot_slice" "$rewrite_new_uuid" "$rewrite_old_uuid" "$rewrite_new_lbl" "$rewrite_old_lbl" || true
                return 1
            fi
            log_ok "De-collided duplicate ${mmc_kind} ext4 UUID on ${root_part} -> ${new_uuid}"
        fi
        if [[ "$need_label_fix" == "true" ]]; then
            if ! e2label "$root_part" "$want_lbl"; then
                if [[ -n "$rewrite_new_lbl" ]]; then
                    log_err "e2label failed on ${root_part}; reverting rewritten label configs."
                    _rvdk_bsp_rollback_peer_configs "$root_part" "$boot_slice" "" "" "$rewrite_new_lbl" "$rewrite_old_lbl" || true
                else
                    log_err "e2label failed on ${root_part}."
                fi
                return 1
            fi
            log_ok "Labeled ${mmc_kind} ext4 rootfs: ${root_part} -> ${want_lbl}"
        fi
        sync
    done

    if [[ "$found_any" != "true" ]]; then
        log_skip "No ext4 SD/eMMC root partitions detected for label convergence"
    fi
}

# Optional extra systemd units may be passed via "$@" (e.g., apt-daily timers)
# shellcheck disable=SC2120
rvdk_bsp_mask_sleep_targets() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_skip "systemd not present (procd); sleep target mask not required"
        return 0
    fi
    local units=(sleep.target suspend.target hibernate.target hybrid-sleep.target "$@")
    local need_mask="false"
    local u
    for u in "${units[@]}"; do
        [[ -z "$u" ]] && continue
        if [[ "$(systemctl is-enabled "$u" 2>/dev/null || true)" != "masked" ]]; then
            need_mask="true"
            break
        fi
    done

    if [[ "$need_mask" == "true" ]]; then
        systemctl mask "${units[@]}" >/dev/null 2>&1 || true
        log_ok "Masked unstable sleep/suspend/hibernate targets"
    else
        log_skip "Sleep/suspend targets already masked"
    fi
}

rvdk_bsp_lock_cpufreq_performance() {
    local unit_prefix="$1"
    local description="$2"

    # Prevent Armbian/OrangePi cpufrequtils hooks from resetting cpu0 back to ondemand
    if [[ -f /etc/default/cpufrequtils ]] && ! grep -Eq '^GOVERNOR="?performance"?$' /etc/default/cpufrequtils 2>/dev/null; then
        if grep -Eq '^GOVERNOR=' /etc/default/cpufrequtils 2>/dev/null; then
            local _cpufreq_cfg
            _cpufreq_cfg="$(sed 's/^GOVERNOR=.*/GOVERNOR="performance"/' /etc/default/cpufrequtils)"
            printf '%s\n' "$_cpufreq_cfg" | rvdk_atomic_write /etc/default/cpufrequtils 0644
        else
            {
                cat /etc/default/cpufrequtils
                printf '\nGOVERNOR="performance"\n'
            } | rvdk_atomic_write /etc/default/cpufrequtils 0644
        fi
        log_ok "Pinned /etc/default/cpufrequtils GOVERNOR=\"performance\""
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if command -v powerprofilesctl >/dev/null 2>&1; then
            if [[ "$(powerprofilesctl get 2>/dev/null || true)" != "performance" ]]; then
                powerprofilesctl set performance 2>/dev/null && log_ok "Pinned power-profiles-daemon to 'performance'" || true
            fi
        fi

        local gov_unit="/etc/systemd/system/${unit_prefix}-cpufreq-performance.service"
        local want_unit="[Unit]
Description=${description}
After=multi-user.target power-profiles-daemon.service ondemand.service cpufrequtils.service orangepi-hardware-optimize.service armbian-hardware-optimize.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ -x /usr/bin/powerprofilesctl ] && /usr/bin/powerprofilesctl set performance >/dev/null 2>&1 || true; for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do [ -f \"\$g\" ] && echo performance > \"\$g\" || true; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"

        if ! printf '%s\n' "$want_unit" | cmp -s - "$gov_unit" 2>/dev/null; then
            printf '%s\n' "$want_unit" | rvdk_atomic_write "$gov_unit" 0644
            systemctl daemon-reload
            systemctl enable --now "${unit_prefix}-cpufreq-performance.service" >/dev/null
            if [[ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
                log_ok "Enabled persistent performance governor service (${gov_unit})"
            else
                log_ok "Armed performance governor service (${gov_unit}; kernel uses firmware-fixed clock)"
            fi
        else
            systemctl start "${unit_prefix}-cpufreq-performance.service" 2>/dev/null || true
            log_skip "Performance governor service (${unit_prefix}) already active"
        fi
    elif [[ -f /etc/rc.common ]]; then
        local procd_gov="/etc/init.d/${unit_prefix}-cpufreq"
        local g
        for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
            [[ -f "$g" ]] && echo performance > "$g" 2>/dev/null || true
        done
        if [[ ! -x "$procd_gov" ]]; then
            cat <<'PROCD_EOF' | rvdk_atomic_write "$procd_gov" 0755
#!/bin/sh /etc/rc.common
START=95
start() {
    for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
        [ -f "$g" ] && echo performance > "$g" 2>/dev/null || true
    done
}
PROCD_EOF
            "$procd_gov" enable 2>/dev/null || true
            log_ok "Enabled OpenWrt procd performance governor (${procd_gov})"
        else
            log_skip "OpenWrt procd performance governor (${procd_gov}) already enabled"
        fi
    fi
}

# Unlock hardware PMU counters while preserving KASLR for unprivileged processes by default
# (kptr_restrict = 1 hides kallsyms from non-CAP_SYSLOG users while allowing root/perf profiling).
rvdk_bsp_unlock_pmu() {
    local sysctl_file="$1"
    local cpu_label="$2"
    local expose_kallsyms="${3:-false}"

    if [[ "${RVDK_ARCH:-}" == "riscv32" || "${RVDK_MMU:-}" == "none" ]] && [[ ! -d /proc/sys/kernel ]]; then
        log_skip "Non-Linux/nommu target without /proc/sys/kernel; skipping ${cpu_label} PMU sysctl"
        return 0
    fi

    local kptr_val="1"
    if [[ "$expose_kallsyms" == "true" ]]; then
        kptr_val="0"
        log_warn "Explicit --expose-kallsyms enabled (kptr_restrict=${kptr_val}): kernel symbol addresses exposed to unprivileged users!"
    fi

    mkdir -p /etc/sysctl.d
    local want_pmu="# Unlock ${cpu_label} hardware performance counters (KASLR preserved for unprivileged users via kptr_restrict=${kptr_val})
kernel.perf_event_paranoid = -1
kernel.kptr_restrict = ${kptr_val}"

    if ! printf '%s\n' "$want_pmu" | cmp -s - "$sysctl_file" 2>/dev/null; then
        printf '%s\n' "$want_pmu" | rvdk_atomic_write "$sysctl_file" 0644
        sysctl -p "$sysctl_file" >/dev/null 2>&1 || true
        log_ok "Unlocked ${cpu_label} PMU counters in ${sysctl_file} (kptr_restrict=${kptr_val})"
    else
        log_skip "${cpu_label} PMU sysctls already converged (${sysctl_file})"
    fi
}
