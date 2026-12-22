#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Workload & DeepTune Reset (`rvdk reset`)
# Path: riscv-data-kit/src/utils/reset.sh
#
# Tears down RVDK-managed workload services, PostgreSQL packages/config,
# local/upstream PGDG APT sources, and RVDK workload/DeepTune drop-ins so a
# node returns to a clean Day-0 baseline without removing RVDK itself.
#
#   • Removed / Reset:
#       - Workload services stopped & disabled (`postgresql`, `postgresql@*`,
#         `mosquitto`, `ntfy`, `nfs-kernel-server`, `nfs-server`, `nfs-ganesha`)
#       - PostgreSQL 18+/19+ & `postgresql-common` packages purged via APT
#         along with `/etc/postgresql*`, `/var/lib/postgresql`, `/var/log/postgresql`
#       - Local PGDG cache `/var/lib/rvdk/pgdg-riscv64` (unless `--keep-pg-cache`)
#       - PGDG APT sources (`pgdg.list`, `rvdk-local-pgdg*.list`), PGDG key,
#         and stale `_var_lib_rvdk_pgdg-riscv64*` APT list caches
#       - RVDK workload configs & systemd drop-ins (`90-rvdk-stateful.conf`,
#         `99-rvdk-broker.conf`, `rvdk-vaults.exports`, `90-rvdk-qos.conf`,
#         `90-rvdk-runtime.conf`, RVDK-authored `/etc/ganesha/ganesha.conf`)
#       - Workload & DeepTune sysctls (`89-rvdk-io-uring.conf`,
#         `90-rvdk-pg18-hugepages.conf`, `95-rvdk-deeptune.conf`), udev rules
#         (`95-rvdk-deeptune-io.rules`, `60-rvdk-titan-nvme.rules`), DeepTune
#         units (`rvdk-thp-tune.service`, `eic7700x-thp-tune.service`,
#         `rvdk-titan-net-tune.service`, `/etc/init.d/rvdk-thp-tune`), and
#         DeepTune state (`/etc/rvdk/deeptune.env`, `/var/lib/rvdk/deeptune.conf`)
#
#   • Hard Safety Boundary (NEVER touched):
#       RVDK CLI & engine (`/usr/bin/rvdk`, `/usr/local/bin/rvdk`,
#       `/usr/local/share/rvdk/engine`), `/etc/rvdk/kit.env`, `/etc/rvdk/config.env`,
#       `/var/lib/rvdk/backups`, OS/BSP protections (`rvdk-net-guard`,
#       `90-*-bsp-protect`, PMU sysctls), Tailscale (`tailscaled`), user
#       accounts, SSH keys, `/etc/hostname`, primary NIC configs, `/etc/fstab`,
#       and formatted LVM/NVMe/RAID storage volumes.
#
# Usage:
#   sudo rvdk reset [--keep-pg-cache] [--dry-run] [-y]
#   curl -fsSL https://rvdk.drewv-labs.dev/utils/reset.sh | sudo bash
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
    printf '[FAIL] %s\n' "This script requires bash. When piping over stdin, run: curl ... | sudo bash" >&2
    exit 1
fi
set -Eeuo pipefail

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [[ -n "${ZSH_VERSION:-}" && "${0:-}" != "zsh" && "${0:-}" != "-zsh" && -f "${0:-}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/.." && pwd)"

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:RESET]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG=C LC_ALL=C; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _owner="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_owner" ]] && chown "$_owner" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
    fi
fi

if ! typeset -f rvdk_assert_safe_managed_dir >/dev/null 2>&1; then
    rvdk_assert_safe_managed_dir() {
        local raw_path="${1:-}"
        local var_name="${2:-PATH}"

        if [[ -z "$raw_path" || "$raw_path" != /* ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' must be a non-empty absolute path."
        fi
        if [[ "$raw_path" =~ [[:cntrl:]] ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' contains control characters."
        fi

        local norm="$raw_path"
        while [[ "$norm" == *//* ]]; do
            norm="${norm//\/\///}"
        done
        while [[ "$norm" != "/" && "$norm" == */ ]]; do
            norm="${norm%/}"
        done

        if [[ "$norm" == "/" ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' resolves to root '/'."
        fi

        local comp_count=0 seg rest="${norm#/}"
        while [[ -n "$rest" ]]; do
            if [[ "$rest" == */* ]]; then
                seg="${rest%%/*}"
                rest="${rest#*/}"
            else
                seg="$rest"
                rest=""
            fi
            [[ -z "$seg" ]] && continue
            if [[ "$seg" == "." || "$seg" == ".." ]]; then
                log_fatal "Unsafe ${var_name}: '${raw_path}' contains '.' or '..' traversal segment."
            fi
            comp_count=$(( comp_count + 1 ))
        done

        if [[ -L "$raw_path" || -L "$norm" ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' is a symbolic link."
        fi

        if (( comp_count < 2 )); then
            log_fatal "Unsafe ${var_name}: '${raw_path}' must have at least 2 path components."
        fi

        case "$norm" in
            /usr|/usr/local|/usr/local/share|/var|/var/cache|/var/lib|/etc|/home|/root|/opt|/tmp)
                log_fatal "Unsafe ${var_name}: '${raw_path}' is a protected system directory."
                ;;
        esac

        return 0
    }
fi

_rvdk_reset_normalize_path() {
    local p="${1:-}"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\///}"
    done
    while [[ "$p" != "/" && "$p" == */ ]]; do
        p="${p%/}"
    done
    printf '%s\n' "$p"
}

_rvdk_reset_has_symlink_component() {
    local norm_p="${1:-}"
    [[ -n "$norm_p" && "$norm_p" == /* ]] || return 0
    local cur="" seg rest="${norm_p#/}"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" == */* ]]; then
            seg="${rest%%/*}"
            rest="${rest#*/}"
        else
            seg="$rest"
            rest=""
        fi
        [[ -z "$seg" ]] && continue
        cur="${cur}/${seg}"
        if [[ -L "$cur" ]]; then
            return 0
        fi
    done
    return 1
}

_rvdk_reset_collect_pg_packages() {
    command -v dpkg-query >/dev/null 2>&1 || return 0
    (dpkg-query -W -f='${Status}\t${Package}\n' 'postgresql*' 2>/dev/null || true) \
        | awk -F'\t' '$1 !~ /not-installed/ && $2 ~ /^postgresql(-(client|server-dev|doc|plperl|plpython3|pltcl))?-(1[89]|[2-9][0-9])(-|$)|^postgresql-(client-)?common(-|$)/ { print $2 }' \
        | LC_ALL=C sort -u
}

print_reset_help() {
    cat <<'EOF'
Usage:
  sudo rvdk reset [options]

Description:
  Tear down RVDK-managed workload services (PostgreSQL, Mosquitto, ntfy,
  NFSv4/Ganesha), purge PostgreSQL 18+/19+ APT packages & PGDG source lists,
  and remove RVDK workload and DeepTune drop-ins while preserving the RVDK
  CLI/engine, /etc/rvdk/kit.env, OS/BSP protections, Tailscale, users,
  network configuration, and storage volumes.

Options:
      --keep-pg-cache    Preserve local PostgreSQL .deb cache under /var/lib/rvdk/pgdg-riscv64
  -n, --dry-run          Preview every service, package, and drop-in that would be reset (no root needed)
  -y, --yes              Accepted for non-interactive CLI symmetry (reset is non-interactive by default)
  -h, --help             Show this help message and exit
EOF
}

main() {
    rvdk_log_init "RVDK:RESET"

    local keep_pg_cache="false"
    local dry_run="false"
    local orig_args=("$@")

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keep-pg-cache) keep_pg_cache="true"; shift ;;
            -n|--dry-run)    dry_run="true"; shift ;;
            -y|--yes)        shift ;;
            -h|--help|help)  print_reset_help; return 0 ;;
            *)               log_fatal "Unknown option: $1 (see --help)" ;;
        esac
    done

    if [[ "$dry_run" != "true" ]]; then
        local script_self="${BASH_SOURCE[0]:-}"
        if [[ -z "$script_self" && -n "${ZSH_VERSION:-}" && -f "${0:-}" ]]; then
            script_self="$0"
        fi
        rvdk_require_root "$script_self" ${orig_args[@]+"${orig_args[@]}"}
    fi

    rvdk_sanitize_locale

    local os_type="${RVDK_RESET_OS:-$(uname -s)}"
    local root_prefix="${RVDK_RESET_ROOT:-}"
    if [[ -n "$root_prefix" ]]; then
        rvdk_assert_safe_managed_dir "$root_prefix" "RVDK_RESET_ROOT"
        root_prefix="$(_rvdk_reset_normalize_path "$root_prefix")"
        if _rvdk_reset_has_symlink_component "$root_prefix"; then
            log_fatal "Unsafe RVDK_RESET_ROOT: '${root_prefix}' contains a symbolic link component."
        fi
    fi

    local state_root="${RVDK_STATE_DIR:-${root_prefix}/var/lib/rvdk}"
    local etc_root="${RVDK_ETC_DIR:-${root_prefix}/etc/rvdk}"
    local systemd_unit_dir="${RVDK_SYSTEMD_UNIT_DIR:-${root_prefix}/etc/systemd/system}"
    local apt_sources_dir="${RVDK_APT_SOURCES_DIR:-${root_prefix}/etc/apt/sources.list.d}"
    local apt_lists_dir="${RVDK_APT_LISTS_DIR:-${root_prefix}/var/lib/apt/lists}"
    local sysctl_dir="${RVDK_SYSCTL_DIR:-${root_prefix}/etc/sysctl.d}"
    local udev_rules_dir="${RVDK_UDEV_RULES_DIR:-${root_prefix}/etc/udev/rules.d}"

    rvdk_assert_safe_managed_dir "$state_root" "RVDK_STATE_DIR"
    rvdk_assert_safe_managed_dir "$etc_root" "RVDK_ETC_DIR"
    state_root="$(_rvdk_reset_normalize_path "$state_root")"
    etc_root="$(_rvdk_reset_normalize_path "$etc_root")"

    local _ovr_name _ovr_val
    for _ovr_name in RVDK_STATE_DIR RVDK_ETC_DIR RVDK_SYSTEMD_UNIT_DIR RVDK_APT_SOURCES_DIR RVDK_APT_LISTS_DIR RVDK_SYSCTL_DIR RVDK_UDEV_RULES_DIR; do
        _ovr_val="${!_ovr_name:-}"
        if [[ -n "$_ovr_val" ]]; then
            rvdk_assert_safe_managed_dir "$_ovr_val" "$_ovr_name"
            if _rvdk_reset_has_symlink_component "$(_rvdk_reset_normalize_path "$_ovr_val")"; then
                log_fatal "Unsafe ${_ovr_name}: '${_ovr_val}' contains a symbolic link component."
            fi
        fi
    done
    systemd_unit_dir="$(_rvdk_reset_normalize_path "$systemd_unit_dir")"
    apt_sources_dir="$(_rvdk_reset_normalize_path "$apt_sources_dir")"
    apt_lists_dir="$(_rvdk_reset_normalize_path "$apt_lists_dir")"
    sysctl_dir="$(_rvdk_reset_normalize_path "$sysctl_dir")"
    udev_rules_dir="$(_rvdk_reset_normalize_path "$udev_rules_dir")"

    if [[ "$os_type" != "Linux" ]]; then
        log_skip "Non-Linux host (${os_type}); nothing to reset."
        return 0
    fi

    local changed_count=0
    local systemd_dirty="false"
    local sysctl_dirty="false"
    local hugepages_dirty="false"
    local udev_dirty="false"
    local exports_dirty="false"

    remove_path() {
        local p="$1"
        [[ -n "$p" ]] || return 0
        if [[ -L "$p" || -e "$p" ]]; then
            if [[ "$dry_run" == "true" ]]; then
                log_info "[DRY-RUN] Would remove: ${p}"
            else
                rm -rf -- "$p"
                log_ok "Removed ${p}"
            fi
            changed_count=$(( changed_count + 1 ))
            return 0
        fi
        return 1
    }

    stop_disable_workload_service() {
        local unit_name="$1"
        command -v systemctl >/dev/null 2>&1 || return 0
        local active="false" enabled="false"
        if systemctl is-active --quiet "$unit_name" 2>/dev/null; then
            active="true"
        fi
        if systemctl is-enabled --quiet "$unit_name" 2>/dev/null; then
            enabled="true"
        fi
        [[ "$active" == "true" || "$enabled" == "true" ]] || return 0
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would stop & disable workload service: ${unit_name}"
        else
            systemctl stop "$unit_name" >/dev/null 2>&1 || true
            systemctl disable "$unit_name" >/dev/null 2>&1 || true
            log_ok "Stopped & disabled workload service: ${unit_name}"
        fi
        changed_count=$(( changed_count + 1 ))
    }

    stop_disable_and_remove_unit() {
        local unit_name="$1"
        local unit_file="${systemd_unit_dir}/${unit_name}"
        [[ -L "$unit_file" || -f "$unit_file" ]] || return 0
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would disable & remove systemd unit: ${unit_file}"
        else
            if command -v systemctl >/dev/null 2>&1; then
                systemctl disable --now "$unit_name" >/dev/null 2>&1 || true
            fi
            rm -f -- "$unit_file"
            log_ok "Disabled & removed systemd unit: ${unit_file}"
        fi
        changed_count=$(( changed_count + 1 ))
        systemd_dirty="true"
    }

    stop_disable_openwrt_init() {
        local init_path="$1"
        [[ -f "$init_path" && ! -L "$init_path" ]] || return 0
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would disable & remove procd init script: ${init_path}"
        else
            "$init_path" disable >/dev/null 2>&1 || true
            "$init_path" stop >/dev/null 2>&1 || true
            rm -f -- "$init_path"
            log_ok "Disabled & removed procd init script: ${init_path}"
        fi
        changed_count=$(( changed_count + 1 ))
    }

    # ==========================================================================
    # 1. Stop & Disable RVDK-Managed Workload & DeepTune Services
    #    (Tailscale, SSH, networking, and BSP units are strictly preserved)
    # ==========================================================================
    if command -v systemctl >/dev/null 2>&1; then
        local _svc
        for _svc in \
            postgresql.service \
            mosquitto.service \
            ntfy.service \
            nfs-kernel-server.service \
            nfs-server.service \
            nfs-ganesha.service; do
            stop_disable_workload_service "$_svc"
        done

        # Stop any template PostgreSQL cluster instances (`postgresql@18-main`, etc.)
        local _pg_inst
        while IFS= read -r _pg_inst; do
            [[ -n "$_pg_inst" ]] || continue
            if [[ "$dry_run" == "true" ]]; then
                log_info "[DRY-RUN] Would stop PostgreSQL instance unit: ${_pg_inst}"
            else
                systemctl stop "$_pg_inst" >/dev/null 2>&1 || true
                log_ok "Stopped PostgreSQL instance unit: ${_pg_inst}"
            fi
            changed_count=$(( changed_count + 1 ))
        done < <(systemctl list-units --type=service --state=running,activating,failed --no-legend --no-pager 'postgresql@*.service' 2>/dev/null | awk '{print $1}' || true)

        if [[ "$dry_run" != "true" ]]; then
            systemctl reset-failed \
                proc-fs-nfsd.mount \
                nfs-server.service \
                nfs-ganesha.service \
                nfs-ganesha-lock.service \
                mosquitto.service \
                ntfy.service 2>/dev/null || true
        fi
    fi

    if [[ "$dry_run" != "true" && -z "$root_prefix" ]] && id -u postgres >/dev/null 2>&1 && command -v pkill >/dev/null 2>&1; then
        pkill -9 -u postgres 2>/dev/null || true
    fi

    local _dt_unit
    for _dt_unit in \
        rvdk-thp-tune.service \
        eic7700x-thp-tune.service \
        rvdk-titan-net-tune.service; do
        stop_disable_and_remove_unit "$_dt_unit"
    done
    stop_disable_openwrt_init "${root_prefix}/etc/init.d/rvdk-thp-tune"

    # ==========================================================================
    # 2. Purge PostgreSQL Packages, Directories & Local PGDG Cache
    # ==========================================================================
    if command -v apt-get >/dev/null 2>&1; then
        local -a _pg_pkgs=()
        local _pkg=""
        while IFS= read -r _pkg; do
            [[ -n "$_pkg" ]] && _pg_pkgs+=("$_pkg")
        done < <(_rvdk_reset_collect_pg_packages)

        if (( ${#_pg_pkgs[@]} > 0 )); then
            if [[ "$dry_run" == "true" ]]; then
                log_info "[DRY-RUN] Would purge PostgreSQL packages: ${_pg_pkgs[*]}"
            else
                DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 purge -y "${_pg_pkgs[@]}" 2>/dev/null || true
                DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 autoremove -y --purge >/dev/null 2>&1 || true
                log_ok "Purged PostgreSQL packages: ${_pg_pkgs[*]}"
            fi
            changed_count=$(( changed_count + 1 ))
        fi
    fi

    local _pg_dir
    for _pg_dir in \
        "${root_prefix}/etc/postgresql" \
        "${root_prefix}/etc/postgresql-common" \
        "${root_prefix}/var/lib/postgresql" \
        "${root_prefix}/var/log/postgresql"; do
        remove_path "$_pg_dir" || true
    done

    if [[ "$keep_pg_cache" == "true" ]]; then
        if [[ -e "${state_root}/pgdg-riscv64" || -L "${state_root}/pgdg-riscv64" ]]; then
            log_skip "Preserved local PostgreSQL cache ${state_root}/pgdg-riscv64 (--keep-pg-cache)"
        fi
    else
        remove_path "${state_root}/pgdg-riscv64" || true
    fi

    # ==========================================================================
    # 3. Purge RVDK-Managed PGDG APT Sources, GPG Key & Stale APT List Caches
    # ==========================================================================
    if [[ -d "$apt_sources_dir" && ! -L "$apt_sources_dir" ]]; then
        remove_path "${apt_sources_dir}/pgdg.list" || true
        remove_path "${apt_sources_dir}/rvdk-local-pgdg.list" || true

        local _pgdg_list
        while IFS= read -r _pgdg_list; do
            [[ -n "$_pgdg_list" ]] || continue
            remove_path "$_pgdg_list" || true
        done < <(find "$apt_sources_dir" -maxdepth 1 \( -type f -o -type l \) -name 'rvdk-local-pgdg-*.list' 2>/dev/null | LC_ALL=C sort)
    fi

    remove_path "${root_prefix}/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc" || true

    if [[ -d "$apt_lists_dir" && ! -L "$apt_lists_dir" ]]; then
        local _apt_cache
        while IFS= read -r _apt_cache; do
            [[ -n "$_apt_cache" ]] || continue
            remove_path "$_apt_cache" || true
        done < <(find "$apt_lists_dir" -maxdepth 1 \( -type f -o -type l \) -name '_var_lib_rvdk_pgdg-riscv64*' 2>/dev/null | LC_ALL=C sort)
    fi

    # ==========================================================================
    # 4. Purge RVDK-Managed Workload Configs & Systemd Drop-Ins
    # ==========================================================================
    remove_path "${root_prefix}/etc/needrestart/conf.d/90-rvdk-stateful.conf" || true
    remove_path "${root_prefix}/etc/mosquitto/conf.d/99-rvdk-broker.conf" || true
    if remove_path "${root_prefix}/etc/exports.d/rvdk-vaults.exports"; then
        exports_dirty="true"
    fi

    local _w_dropin _w_dropin_dir
    for _w_dropin in \
        "${systemd_unit_dir}/mosquitto.service.d/90-rvdk-runtime.conf" \
        "${systemd_unit_dir}/postgresql@.service.d/90-rvdk-qos.conf" \
        "${systemd_unit_dir}/nfs-ganesha.service.d/90-rvdk-qos.conf" \
        "${systemd_unit_dir}/nfs-server.service.d/90-rvdk-qos.conf" \
        "${systemd_unit_dir}/ntfy.service.d/90-rvdk-runtime.conf"; do
        if remove_path "$_w_dropin"; then
            systemd_dirty="true"
            _w_dropin_dir="$(dirname "$_w_dropin")"
            if [[ -d "$_w_dropin_dir" && ! -L "$_w_dropin_dir" ]]; then
                if [[ "$dry_run" == "true" ]]; then
                    log_info "[DRY-RUN] Would remove directory if empty: ${_w_dropin_dir}"
                else
                    rmdir "$_w_dropin_dir" 2>/dev/null || true
                fi
            fi
        fi
    done

    local ganesha_conf="${root_prefix}/etc/ganesha/ganesha.conf"
    if [[ -f "$ganesha_conf" && ! -L "$ganesha_conf" ]] && grep -q "DREW-V Labs // RVDK" "$ganesha_conf" 2>/dev/null; then
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would reset RVDK-managed Ganesha config: ${ganesha_conf}"
        else
            printf '# Reset by rvdk reset\n' | rvdk_atomic_write "$ganesha_conf" 0644
            log_ok "Reset RVDK-managed Ganesha config: ${ganesha_conf}"
        fi
        changed_count=$(( changed_count + 1 ))
    fi

    # ==========================================================================
    # 5. Purge Workload & DeepTune Sysctls, Udev Rules & DeepTune State
    #    (Preserves /etc/rvdk/kit.env, /etc/rvdk/config.env & BSP protections)
    # ==========================================================================
    local _sc_file
    for _sc_file in \
        "${sysctl_dir}/89-rvdk-io-uring.conf" \
        "${sysctl_dir}/90-rvdk-pg18-hugepages.conf" \
        "${sysctl_dir}/95-rvdk-deeptune.conf"; do
        if remove_path "$_sc_file"; then
            sysctl_dirty="true"
            if [[ "$(basename "$_sc_file")" == "90-rvdk-pg18-hugepages.conf" ]]; then
                hugepages_dirty="true"
            fi
        fi
    done

    local _udev_file
    for _udev_file in \
        "${udev_rules_dir}/95-rvdk-deeptune-io.rules" \
        "${udev_rules_dir}/60-rvdk-titan-nvme.rules"; do
        if remove_path "$_udev_file"; then
            udev_dirty="true"
        fi
    done

    remove_path "${etc_root}/deeptune.env" || true
    remove_path "${state_root}/deeptune.conf" || true

    # Reclaim active static HugePages if still allocated on live kernel
    if [[ -z "$root_prefix" && -r /proc/meminfo ]]; then
        local _cur_hp
        _cur_hp="$(awk '/HugePages_Total:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
        if [[ "$_cur_hp" =~ ^[0-9]+$ ]] && (( _cur_hp > 0 )); then
            hugepages_dirty="true"
        fi
    fi

    if [[ "$hugepages_dirty" == "true" ]]; then
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would reclaim static HugePages (vm.nr_hugepages=0)"
            changed_count=$(( changed_count + 1 ))
        elif command -v sysctl >/dev/null 2>&1; then
            sysctl -w vm.nr_hugepages=0 >/dev/null 2>&1 || true
            log_ok "Reclaimed static HugePages (vm.nr_hugepages=0)"
            changed_count=$(( changed_count + 1 ))
        fi
    fi

    # ==========================================================================
    # 6. Apply Live Reloads (Only When State Changed)
    # ==========================================================================
    if [[ "$dry_run" != "true" ]]; then
        if [[ "$exports_dirty" == "true" ]] && command -v exportfs >/dev/null 2>&1; then
            exportfs -ra 2>/dev/null || true
        fi
        if [[ "$systemd_dirty" == "true" ]] && command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload 2>/dev/null || true
        fi
        if [[ "$sysctl_dirty" == "true" ]] && command -v sysctl >/dev/null 2>&1; then
            sysctl --system >/dev/null 2>&1 || true
            if [[ "$hugepages_dirty" == "true" ]]; then
                sysctl -w vm.nr_hugepages=0 >/dev/null 2>&1 || true
            fi
        fi
        if [[ "$udev_dirty" == "true" ]] && command -v udevadm >/dev/null 2>&1; then
            udevadm control --reload-rules 2>/dev/null && udevadm trigger 2>/dev/null || true
        fi
    fi

    if [[ "$dry_run" == "true" ]]; then
        log_ok "Dry-run complete (${changed_count} item(s) matched)."
    elif (( changed_count == 0 )); then
        log_skip "RVDK workload & DeepTune artifacts already clean; nothing to reset."
    else
        log_ok "RVDK workload & DeepTune reset complete (${changed_count} item(s) cleaned)."
    fi
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" || -z "${BASH_SOURCE[0]:-}" ]]; then
    main "$@"
    exit 0
fi
