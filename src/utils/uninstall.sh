#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Uninstaller (`remove` vs `--purge`)
# Path: riscv-data-kit/src/utils/uninstall.sh
#
# Follows Debian/FHS package lifecycle semantics (`apt remove` vs `apt purge`):
#
#   • Default (`sudo rvdk uninstall` / `remove`):
#       Removes CLI symlinks (`/usr/bin/rvdk`, `/usr/local/bin/rvdk`), the
#       system engine (`/usr/local/share/rvdk`), regenerable download/media
#       caches (`/var/cache/rvdk`), and runtime stamps (`/run/rvdk-*`), and
#       restores the default OS login MOTD/banner header.
#       PRESERVES `/etc/rvdk/` (`kit.env`, `deeptune.env`, `config.env`),
#       `/var/lib/rvdk/`, and active OS/BSP/DeepTune kernel drop-ins.
#
#   • Full Purge (`sudo rvdk uninstall --purge` / `sudo rvdk purge`):
#       Removes everything above PLUS restores preserved vendor configuration
#       backups under `/var/lib/rvdk/backups/{apt,boot,deeptune,dns,ntp,openwrt,registries}`
#       and unmasks RVDK-created `/etc/systemd/user/*` -> `/dev/null` masks
#       tracked in `/var/lib/rvdk/backups/systemd-user/masked.list`
#       (unless `--no-restore-backups` is passed), removes `/etc/rvdk/`,
#       OS/BSP state under `/var/lib/rvdk/`, and all OS/BSP RVDK-authored
#       systemd/procd tuning units, sysctl/modprobe/journald/APT drop-ins, and
#       `rvdk-net-guard` nftables rules, then reloads `systemd`, `fw4` (OpenWrt),
#       and `sysctl`. Preserves live workload service drop-ins and caches
#       (`89-rvdk-io-uring.conf`, `90-rvdk-pg18-hugepages.conf`,
#       `90-rvdk-tailscale-forwarding.conf`, `90-rvdk-stateful.conf`,
#       `90-rvdk-qos.conf`, `90-rvdk-runtime.conf`, `rvdk-tailscale-gro.service`,
#       `rvdk-local-pgdg.list`, `rvdk-local-pgdg-19.list`, `pgdg.list`, `/var/lib/rvdk/pgdg-riscv64`,
#       `/var/lib/rvdk/ntfy-riscv64`) unless `--include-workloads` is passed.
#
#   • Hard Safety Boundary (NEVER touched even with `--purge`):
#       Provisioned POSIX users, SSH keys, `/etc/hostname`, primary NIC configs
#       (`/etc/netplan`, `/etc/network`, `/etc/config/network`), formatted
#       LVM/NVMe/Btrfs mounts (`/etc/fstab`, `/mnt/*`), and workload services
#       (`postgresql`, `mosquitto`, `ntfy`, `nfs-server`/`nfs-ganesha`,
#       `tailscaled`).
#
# Usage:
#   sudo rvdk uninstall [--purge] [--include-workloads] [--no-restore-backups] [--dry-run] [-y|--yes]
#   curl -fsSL https://rvdk.drewv-labs.dev/utils/uninstall.sh | sudo bash -s -- [--purge] [-y]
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

# @RVDK_INLINE_LIBS: common motd
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:UNINSTALL]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG=C LC_ALL=C; }
        rvdk_resolve_caller() { REAL_HOME="${HOME:-}"; }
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
if [[ -z "${_RVDK_MOTD_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/motd.sh" ]]; then
        # shellcheck source=src/lib/motd.sh
        source "${_REPO_ROOT}/lib/motd.sh"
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

        if [[ -n "${REAL_HOME:-}" ]]; then
            local norm_home="$REAL_HOME"
            while [[ "$norm_home" == *//* ]]; do
                norm_home="${norm_home//\/\///}"
            done
            while [[ "$norm_home" != "/" && "$norm_home" == */ ]]; do
                norm_home="${norm_home%/}"
            done
            if [[ "$norm" == "$norm_home" ]]; then
                log_fatal "Unsafe ${var_name}: '${raw_path}' resolves to user home '${norm_home}'."
            fi
        fi

        case "$norm" in
            /usr|/usr/local|/usr/local/share|/var|/var/cache|/var/lib|/etc|/home|/root|/opt|/tmp)
                log_fatal "Unsafe ${var_name}: '${raw_path}' is a protected system directory."
                ;;
        esac

        return 0
    }
fi

_rvdk_uninstall_normalize_path() {
    local p="${1:-}"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\///}"
    done
    while [[ "$p" != "/" && "$p" == */ ]]; do
        p="${p%/}"
    done
    printf '%s\n' "$p"
}

_rvdk_uninstall_has_symlink_component() {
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

_rvdk_uninstall_canonical_path() {
    local raw_p="${1:-}"
    [[ -n "$raw_p" && "$raw_p" == /* ]] || return 1
    local norm_p
    norm_p="$(_rvdk_uninstall_normalize_path "$raw_p")"

    local probe="$norm_p" suffix="" base=""
    while [[ "$probe" != "/" && ! -e "$probe" && ! -L "$probe" ]]; do
        base="${probe##*/}"
        if [[ -n "$suffix" ]]; then
            suffix="${base}/${suffix}"
        else
            suffix="$base"
        fi
        probe="${probe%/*}"
        [[ -z "$probe" ]] && probe="/"
    done

    local canon_probe=""
    if [[ -L "$probe" ]]; then
        if command -v realpath >/dev/null 2>&1; then
            canon_probe="$(realpath "$probe" 2>/dev/null || true)"
        fi
        if [[ -z "$canon_probe" ]] && command -v readlink >/dev/null 2>&1; then
            canon_probe="$(readlink -f "$probe" 2>/dev/null || true)"
        fi
        [[ -n "$canon_probe" ]] || return 1
    elif [[ -d "$probe" ]]; then
        canon_probe="$(cd -P -- "$probe" 2>/dev/null && pwd -P)" || return 1
    elif [[ -e "$probe" ]]; then
        local pdir pbase
        pdir="$(dirname "$probe")"
        pbase="$(basename "$probe")"
        canon_probe="$(cd -P -- "$pdir" 2>/dev/null && pwd -P)" || return 1
        if [[ "$canon_probe" == "/" ]]; then
            canon_probe="/${pbase}"
        else
            canon_probe="${canon_probe}/${pbase}"
        fi
    else
        return 1
    fi

    if [[ -z "$suffix" ]]; then
        printf '%s\n' "$canon_probe"
    elif [[ "$canon_probe" == "/" ]]; then
        printf '/%s\n' "$suffix"
    else
        printf '%s/%s\n' "$canon_probe" "$suffix"
    fi
}

_rvdk_uninstall_resolve_safe_home_subpath() {
    local cand_raw="${1:-}"
    local home_raw="${2:-}"
    local var_name="${3:-XDG_CACHE_HOME}"

    [[ -n "$cand_raw" && -n "$home_raw" && "$home_raw" == /* ]] || return 1
    if [[ "$cand_raw" =~ [[:cntrl:]] || "$cand_raw" == *$'\n'* || "$cand_raw" == *$'\r'* ]]; then
        return 1
    fi
    if [[ "$home_raw" =~ [[:cntrl:]] || "$home_raw" == *$'\n'* || "$home_raw" == *$'\r'* ]]; then
        return 1
    fi

    local norm_home norm_cand
    norm_home="$(_rvdk_uninstall_normalize_path "$home_raw")"
    [[ -n "$norm_home" && "$norm_home" != "/" ]] || return 1

    if ! ( rvdk_assert_safe_managed_dir "$cand_raw" "$var_name" >/dev/null 2>&1 ); then
        return 1
    fi

    norm_cand="$(_rvdk_uninstall_normalize_path "$cand_raw")"
    if _rvdk_uninstall_has_symlink_component "$norm_cand"; then
        return 1
    fi

    local canon_home canon_cand
    canon_home="$(_rvdk_uninstall_canonical_path "$norm_home")" || return 1
    canon_cand="$(_rvdk_uninstall_canonical_path "$norm_cand")" || return 1
    [[ -n "$canon_home" && "$canon_home" != "/" && -n "$canon_cand" ]] || return 1

    # Strictly inside "${REAL_HOME}/" (prevents /var/lib, /etc, /home/other, and ${REAL_HOME}2)
    [[ "$norm_cand" == "${norm_home}/"* ]] || return 1
    [[ "$canon_cand" == "${canon_home}/"* ]] || return 1
    [[ "$canon_cand" == "$norm_cand" ]] || return 1

    printf '%s\n' "$canon_cand"
}

print_uninstall_help() {
    cat <<'EOF'
Usage:
  sudo rvdk uninstall [options]
  sudo rvdk uninstall --purge [options]

Options:
  --purge                Also restore preserved vendor config backups under
                         /var/lib/rvdk/backups/, remove /etc/rvdk (kit.env,
                         deeptune.env, config.env), OS/BSP state in
                         /var/lib/rvdk, and OS/BSP sysctl/modprobe/systemd/fw4/APT
                         drop-ins (`apt purge` semantics). Preserves workload
                         tuning drop-ins and caches by default unless
                         --include-workloads is passed. Note: default OS login
                         MOTD/banner headers are restored in both modes.
  --include-workloads    During --purge, also remove workload tuning drop-ins
                         and caches (89-rvdk-io-uring.conf,
                         90-rvdk-pg18-hugepages.conf,
                         90-rvdk-tailscale-forwarding.conf,
                         90-rvdk-stateful.conf, 90-rvdk-qos.conf,
                         90-rvdk-runtime.conf, rvdk-tailscale-gro.service,
                         rvdk-local-pgdg.list, rvdk-local-pgdg-19.list, pgdg.list,
                         /var/lib/rvdk/pgdg-riscv64, /var/lib/rvdk/ntfy-riscv64)
  --no-restore-backups   During --purge, skip restoring /var/lib/rvdk/backups/*
                         and leave current APT/DNS/NTP/UCI configs in place
  -n, --dry-run          Preview every path, backup, and unit that would be
                         restored or removed (no root needed)
  -y, --yes              Skip interactive confirmation prompt
  -h, --help             Show this help message

Safety Boundary:
  User accounts, SSH keys, network interface configs (/etc/netplan,
  /etc/config/network), formatted storage volumes (/mnt/*, vg_rvdk, /etc/fstab),
  and workload services/databases (PostgreSQL, Mosquitto, ntfy, NFS, Tailscale)
  are NEVER modified or removed.
EOF
}

main() {
    rvdk_log_init "RVDK:UNINSTALL"

    local purge="false"
    local include_workloads="false"
    local restore_backups="true"
    local dry_run="false"
    local skip_confirm="false"
    local orig_args=("$@")

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --purge|purge)         purge="true"; shift ;;
            --include-workloads)   include_workloads="true"; shift ;;
            --no-restore-backups)  restore_backups="false"; shift ;;
            --restore-backups)     restore_backups="true"; shift ;;
            -n|--dry-run)          dry_run="true"; shift ;;
            -y|--yes|--force)      skip_confirm="true"; shift ;;
            -h|--help|help)        print_uninstall_help; return 0 ;;
            *)                     log_fatal "Unknown option: $1 (see --help)" ;;
        esac
    done

    if [[ "$include_workloads" == "true" && "$purge" != "true" ]]; then
        log_warn "--include-workloads only applies when combined with --purge."
    fi

    if [[ "$dry_run" != "true" ]]; then
        local script_self="${BASH_SOURCE[0]:-}"
        if [[ -z "$script_self" && -n "${ZSH_VERSION:-}" && -f "${0:-}" ]]; then
            script_self="$0"
        fi
        rvdk_require_root "$script_self" ${orig_args[@]+"${orig_args[@]}"}
    fi

    rvdk_sanitize_locale
    rvdk_resolve_caller

    # Move CWD out of /usr/local/share/rvdk/engine prior to unlinking engine directory
    cd /

    local sys_engine="${RVDK_ENGINE_DIR:-/usr/local/share/rvdk/engine}"
    local sys_cache="${RVDK_CACHE_DIR:-/var/cache/rvdk}"
    local state_root="${RVDK_STATE_DIR:-/var/lib/rvdk}"
    local systemd_unit_dir="${RVDK_SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
    local systemd_user_unit_dir="${RVDK_SYSTEMD_USER_UNIT_DIR:-/etc/systemd/user}"
    local os_type
    os_type="$(uname -s)"

    # Safety guard against dangerous RVDK_ENGINE_DIR / RVDK_CACHE_DIR / RVDK_STATE_DIR / RVDK_BACKUP_ROOT overrides
    rvdk_assert_safe_managed_dir "$sys_engine" "RVDK_ENGINE_DIR"
    rvdk_assert_safe_managed_dir "$sys_cache" "RVDK_CACHE_DIR"
    rvdk_assert_safe_managed_dir "$state_root" "RVDK_STATE_DIR"
    if [[ -n "${RVDK_SYSTEMD_UNIT_DIR:-}" ]]; then
        rvdk_assert_safe_managed_dir "$systemd_unit_dir" "RVDK_SYSTEMD_UNIT_DIR"
        if _rvdk_uninstall_has_symlink_component "$(_rvdk_uninstall_normalize_path "$systemd_unit_dir")"; then
            log_fatal "Unsafe RVDK_SYSTEMD_UNIT_DIR: '${systemd_unit_dir}' contains a symbolic link component."
        fi
    fi
    if [[ -n "${RVDK_SYSTEMD_USER_UNIT_DIR:-}" ]]; then
        rvdk_assert_safe_managed_dir "$systemd_user_unit_dir" "RVDK_SYSTEMD_USER_UNIT_DIR"
        if _rvdk_uninstall_has_symlink_component "$(_rvdk_uninstall_normalize_path "$systemd_user_unit_dir")"; then
            log_fatal "Unsafe RVDK_SYSTEMD_USER_UNIT_DIR: '${systemd_user_unit_dir}' contains a symbolic link component."
        fi
    fi
    while [[ "$sys_engine" == *//* ]]; do sys_engine="${sys_engine//\/\///}"; done
    while [[ "$sys_engine" != "/" && "$sys_engine" == */ ]]; do sys_engine="${sys_engine%/}"; done
    while [[ "$sys_cache" == *//* ]]; do sys_cache="${sys_cache//\/\///}"; done
    while [[ "$sys_cache" != "/" && "$sys_cache" == */ ]]; do sys_cache="${sys_cache%/}"; done
    while [[ "$state_root" == *//* ]]; do state_root="${state_root//\/\///}"; done
    while [[ "$state_root" != "/" && "$state_root" == */ ]]; do state_root="${state_root%/}"; done
    while [[ "$systemd_unit_dir" == *//* ]]; do systemd_unit_dir="${systemd_unit_dir//\/\///}"; done
    while [[ "$systemd_unit_dir" != "/" && "$systemd_unit_dir" == */ ]]; do systemd_unit_dir="${systemd_unit_dir%/}"; done
    while [[ "$systemd_user_unit_dir" == *//* ]]; do systemd_user_unit_dir="${systemd_user_unit_dir//\/\///}"; done
    while [[ "$systemd_user_unit_dir" != "/" && "$systemd_user_unit_dir" == */ ]]; do systemd_user_unit_dir="${systemd_user_unit_dir%/}"; done

    local backup_root="${RVDK_BACKUP_ROOT:-${state_root}/backups}"
    if [[ -n "${RVDK_BACKUP_ROOT:-}" ]]; then
        rvdk_assert_safe_managed_dir "$backup_root" "RVDK_BACKUP_ROOT"
    fi
    while [[ "$backup_root" == *//* ]]; do backup_root="${backup_root//\/\///}"; done
    while [[ "$backup_root" != "/" && "$backup_root" == */ ]]; do backup_root="${backup_root%/}"; done

    local sys_share_parent
    sys_share_parent="$(dirname "$sys_engine")"

    local mode_desc="Standard Uninstall (restoring default login header; preserving /etc/rvdk, ${state_root} & active tuning)"
    if [[ "$purge" == "true" ]]; then
        if [[ "$include_workloads" == "true" ]]; then
            if [[ "$restore_backups" == "true" ]]; then
                mode_desc="Full Purge + Workloads (restoring login header & ${backup_root}, removing engine, caches, /etc/rvdk, ${state_root}, OS/BSP & workload drop-ins)"
            else
                mode_desc="Full Purge + Workloads (restoring login header without config backup restore; removing engine, caches, /etc/rvdk, ${state_root}, OS/BSP & workload drop-ins)"
            fi
        elif [[ "$restore_backups" == "true" ]]; then
            mode_desc="Full Purge (restoring login header & ${backup_root}, removing engine, caches, /etc/rvdk & OS/BSP drop-ins; preserving workload tuning/caches)"
        else
            mode_desc="Full Purge (restoring login header without config backup restore; removing engine, caches, /etc/rvdk & OS/BSP drop-ins; preserving workload tuning/caches)"
        fi
    fi

    if [[ "$dry_run" == "true" ]]; then
        log_info "[DRY-RUN] Mode: ${mode_desc}"
    else
        log_info "Mode: ${mode_desc}"
        if [[ "$skip_confirm" != "true" ]]; then
            if [[ -t 1 && -r /dev/tty ]]; then
                local prompt_msg="Remove RVDK CLI, engine, and caches, and restore default login header (keeping /etc/rvdk & tuning)?"
                if [[ "$purge" == "true" && "$include_workloads" == "true" ]]; then
                    prompt_msg="PURGE RVDK CLI, engine, /etc/rvdk, ${state_root}, and ALL OS/BSP & workload tuning drop-ins?"
                elif [[ "$purge" == "true" ]]; then
                    prompt_msg="PURGE RVDK CLI, engine, /etc/rvdk, OS/BSP state in ${state_root}, and OS/BSP tuning drop-ins (preserving workload tuning/caches)?"
                fi
                printf "\033[1;33m[CONFIRM]\033[0m %s [y/N]: " "$prompt_msg"
                local reply=""
                read -r reply < /dev/tty || true
                case "$reply" in
                    [Yy]|[Yy][Ee][Ss]) ;;
                    *) log_fatal "Aborted by user." ;;
                esac
            elif [[ "$purge" == "true" ]]; then
                log_fatal "Non-interactive '--purge' requires '-y' / '--yes'."
            fi
        fi
    fi

    local removed_count=0

    remove_path() {
        local p="$1"
        [[ -n "$p" ]] || return 0
        if [[ -L "$p" || -e "$p" ]]; then
            if [[ "$dry_run" == "true" ]]; then
                log_info "[DRY-RUN] Would remove: ${p}"
            else
                rm -rf "$p"
                log_ok "Removed ${p}"
            fi
            removed_count=$(( removed_count + 1 ))
        fi
    }

    stop_disable_systemd_unit() {
        local unit_name="$1"
        local unit_file="${systemd_unit_dir}/${unit_name}"
        [[ -L "$unit_file" || -f "$unit_file" ]] || return 0
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would disable & remove systemd unit: ${unit_file}"
        else
            if command -v systemctl >/dev/null 2>&1; then
                systemctl disable --now "$unit_name" >/dev/null 2>&1 || true
            fi
            rm -f "$unit_file"
            log_ok "Disabled & removed systemd unit: ${unit_file}"
        fi
        removed_count=$(( removed_count + 1 ))
    }

    stop_disable_openwrt_init() {
        local init_path="$1"
        [[ -f "$init_path" ]] || return 0
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would disable & remove procd init script: ${init_path}"
        else
            "$init_path" disable >/dev/null 2>&1 || true
            "$init_path" stop >/dev/null 2>&1 || true
            rm -f "$init_path"
            log_ok "Disabled & removed procd init script: ${init_path}"
        fi
        removed_count=$(( removed_count + 1 ))
    }

    restore_preserved_backups() {
        [[ -d "$backup_root" && ! -L "$backup_root" ]] || return 0
        local cat_name cat_dir bfile bbase stem dest bmode bowner
        local path_sidecar sidecar_line sidecar_extra _seg _rest _has_dot_seg _seg_cnt
        local openwrt_uci_restored="false"
        local journald_restored="false"

        for cat_name in apt boot deeptune dns ntp openwrt registries; do
            cat_dir="${backup_root}/${cat_name}"
            [[ -d "$cat_dir" && ! -L "$cat_dir" ]] || continue

            for bfile in "${cat_dir}"/*.orig; do
                [[ -f "$bfile" && ! -L "$bfile" ]] || continue
                bbase="$(basename "$bfile")"
                stem="${bbase%.orig}"
                dest=""
                path_sidecar=""

                if [[ -e "${cat_dir}/${stem}.path" || -L "${cat_dir}/${stem}.path" ]]; then
                    path_sidecar="${cat_dir}/${stem}.path"
                elif [[ -e "${bfile}.path" || -L "${bfile}.path" ]]; then
                    path_sidecar="${bfile}.path"
                fi

                if [[ -n "$path_sidecar" ]]; then
                    if [[ ! -f "$path_sidecar" || -L "$path_sidecar" ]]; then
                        log_warn "Skipped backup ${bfile}: unsafe sidecar ${path_sidecar}"
                        continue
                    fi
                    sidecar_line=""
                    sidecar_extra=""
                    _has_dot_seg="false"
                    {
                        IFS= read -r sidecar_line || true
                        while IFS= read -r sidecar_extra || [[ -n "$sidecar_extra" ]]; do
                            if [[ -n "${sidecar_extra%$'\r'}" ]]; then
                                _has_dot_seg="true"
                                break
                            fi
                        done
                    } < "$path_sidecar"
                    sidecar_line="${sidecar_line%$'\r'}"
                    if [[ "$_has_dot_seg" == "true" ]]; then
                        log_warn "Skipped backup ${bfile}: multiline sidecar ${path_sidecar}"
                        continue
                    fi
                    dest="$sidecar_line"
                elif [[ "$stem" == *__* ]]; then
                    dest="/${stem//__//}"
                else
                    case "$cat_name" in
                        apt)
                            dest="/etc/apt/${stem}"
                            ;;
                        dns)
                            if [[ "$stem" == "resolv.conf" ]]; then
                                dest="/etc/resolv.conf"
                            elif [[ "$stem" == "resolved.conf" ]]; then
                                dest="/etc/systemd/resolved.conf"
                            else
                                dest="/etc/systemd/resolved.conf.d/${stem}"
                            fi
                            ;;
                        ntp)
                            if [[ "$stem" == "chrony.conf" ]]; then
                                if [[ -d /etc/chrony || -f /etc/chrony/chrony.conf ]]; then
                                    dest="/etc/chrony/chrony.conf"
                                else
                                    dest="/etc/chrony.conf"
                                fi
                            else
                                dest="/etc/${stem}"
                            fi
                            ;;
                        openwrt)
                            case "$stem" in
                                distfeeds.conf|customfeeds.conf) dest="/etc/opkg/${stem}" ;;
                                repositories)                    dest="/etc/apk/repositories" ;;
                                system|dhcp)                     dest="/etc/config/${stem}" ;;
                            esac
                            ;;
                    esac
                fi

                if [[ -z "$dest" || "$dest" != /* || "$dest" == */ || "$dest" == *"//"* || "$dest" =~ [[:cntrl:]] || "$dest" == *$'\n'* || "$dest" == *$'\r'* ]]; then
                    continue
                fi
                _rest="${dest#/}"
                _has_dot_seg="false"
                _seg_cnt=0
                while [[ -n "$_rest" ]]; do
                    if [[ "$_rest" == */* ]]; then
                        _seg="${_rest%%/*}"
                        _rest="${_rest#*/}"
                    else
                        _seg="$_rest"
                        _rest=""
                    fi
                    if [[ "$_seg" == "." || "$_seg" == ".." ]]; then
                        _has_dot_seg="true"
                        break
                    fi
                    _seg_cnt=$(( _seg_cnt + 1 ))
                done
                [[ "$_has_dot_seg" == "true" ]] && continue
                (( _seg_cnt >= 2 )) || continue

                # Hard safety invariant: NEVER touch `/etc/config/network` on OpenWrt or kernel/virtual trees
                case "$dest" in
                    /etc/config/network|/dev/*|/proc/*|/sys/*|/run/*)
                        continue
                        ;;
                esac
                # Do not clobber symlinks (e.g. systemd-resolved stub /etc/resolv.conf) or existing directories
                [[ -L "$dest" || -d "$dest" ]] && continue

                if [[ "$dry_run" == "true" ]]; then
                    log_info "[DRY-RUN] Would restore backup: ${bfile} -> ${dest}"
                    removed_count=$(( removed_count + 1 ))
                else
                    bmode="$(stat -c '0%a' "$bfile" 2>/dev/null || echo 0644)"
                    bowner="$(stat -c '%u:%g' "$bfile" 2>/dev/null || echo "")"
                    rvdk_atomic_write "$dest" "$bmode" "$bowner" < "$bfile"
                    log_ok "Restored ${dest} from ${bfile}"
                    removed_count=$(( removed_count + 1 ))
                    if [[ "$dest" == "/etc/config/system" || "$dest" == "/etc/config/dhcp" ]]; then
                        openwrt_uci_restored="true"
                    fi
                    if [[ "$dest" == "/etc/systemd/journald.conf" ]]; then
                        journald_restored="true"
                        systemd_dirty="true"
                    fi
                fi
            done
        done

        if [[ "$dry_run" != "true" && "$openwrt_uci_restored" == "true" ]]; then
            [[ -x /etc/init.d/sysntpd ]] && /etc/init.d/sysntpd reload >/dev/null 2>&1 || true
            [[ -x /etc/init.d/dnsmasq ]] && /etc/init.d/dnsmasq reload >/dev/null 2>&1 || true
        fi
        if [[ "$dry_run" != "true" && "$journald_restored" == "true" ]] && command -v systemctl >/dev/null 2>&1; then
            systemctl restart systemd-journald.service >/dev/null 2>&1 || true
        fi
    }

    unmask_systemd_user_units() {
        [[ -d "$backup_root" && ! -L "$backup_root" ]] || return 0
        local mask_dir="${backup_root}/systemd-user"
        local mask_list="${mask_dir}/masked.list"
        [[ -d "$mask_dir" && ! -L "$mask_dir" ]] || return 0
        [[ -f "$mask_list" && ! -L "$mask_list" ]] || return 0
        [[ -d "$systemd_user_unit_dir" && ! -L "$systemd_user_unit_dir" ]] || return 0

        local raw_unit unit_name unit_path link_target
        local safe_unit_re='^[A-Za-z0-9_.@-]+\.(service|socket|timer|target|path)$'
        while IFS= read -r raw_unit || [[ -n "$raw_unit" ]]; do
            unit_name="${raw_unit%$'\r'}"
            [[ -z "$unit_name" || "$unit_name" == \#* ]] && continue
            if [[ "$unit_name" == */* || "$unit_name" == *".."* || "$unit_name" == .* || "$unit_name" == -* || ! "$unit_name" =~ $safe_unit_re ]]; then
                log_warn "Skipped unsafe unit entry in ${mask_list}: '${unit_name}'"
                continue
            fi
            unit_path="${systemd_user_unit_dir}/${unit_name}"
            [[ -L "$unit_path" ]] || continue
            link_target="$(readlink "$unit_path" 2>/dev/null || true)"
            if [[ "$link_target" != "/dev/null" ]]; then
                log_warn "Skipped ${unit_path}: symlink target is '${link_target}' (expected /dev/null)"
                continue
            fi
            if [[ "$dry_run" == "true" ]]; then
                log_info "[DRY-RUN] Would unmask systemd user unit: ${unit_path}"
            else
                rm -f "$unit_path"
                log_ok "Unmasked systemd user unit: ${unit_path}"
            fi
            removed_count=$(( removed_count + 1 ))
            systemd_dirty="true"
        done < "$mask_list"
    }

    # ==========================================================================
    # TIER 1: CLI Symlinks, Engine Tree, Regenerable Caches, Stamps & Login MOTD
    # ==========================================================================
    remove_path "/usr/bin/rvdk"
    remove_path "/usr/local/bin/rvdk"
    remove_path "$sys_engine"

    if [[ "$sys_share_parent" == "/usr/local/share/rvdk" && -d "$sys_share_parent" ]]; then
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY-RUN] Would remove directory if empty: ${sys_share_parent}"
        else
            rmdir "$sys_share_parent" 2>/dev/null && log_ok "Removed ${sys_share_parent}" || true
        fi
    fi

    remove_path "$sys_cache"
    if [[ "$os_type" == "Darwin" && -n "$REAL_HOME" ]]; then
        remove_path "${REAL_HOME}/Library/Caches/rvdk"
    elif [[ -n "$REAL_HOME" ]]; then
        local norm_real_home user_cache_dir fallback_cache_dir
        norm_real_home="$(_rvdk_uninstall_normalize_path "$REAL_HOME")"
        fallback_cache_dir="${norm_real_home}/.cache/rvdk"
        user_cache_dir=""
        if [[ -n "${XDG_CACHE_HOME:-}" ]]; then
            if user_cache_dir="$(_rvdk_uninstall_resolve_safe_home_subpath "${XDG_CACHE_HOME}/rvdk" "$norm_real_home" "XDG_CACHE_HOME")"; then
                remove_path "$user_cache_dir"
            else
                log_warn "Ignoring unsafe XDG_CACHE_HOME='${XDG_CACHE_HOME}'; falling back to ${fallback_cache_dir}."
                if user_cache_dir="$(_rvdk_uninstall_resolve_safe_home_subpath "$fallback_cache_dir" "$norm_real_home" "USER_CACHE_DIR")"; then
                    remove_path "$user_cache_dir"
                else
                    log_warn "Skipped unsafe fallback user cache directory '${fallback_cache_dir}'."
                fi
            fi
        else
            if user_cache_dir="$(_rvdk_uninstall_resolve_safe_home_subpath "$fallback_cache_dir" "$norm_real_home" "USER_CACHE_DIR")"; then
                remove_path "$user_cache_dir"
            else
                log_warn "Skipped unsafe user cache directory '${fallback_cache_dir}'."
            fi
        fi
    fi
    if [[ -n "$REAL_HOME" && ! -L "$REAL_HOME" && -d "${REAL_HOME}/.rvdk" && ! -L "${REAL_HOME}/.rvdk" ]]; then
        remove_path "${REAL_HOME}/.rvdk"
    fi

    local stamp
    for stamp in /run/rvdk-*; do
        [[ -e "$stamp" || -L "$stamp" ]] || continue
        remove_path "$stamp"
    done
    if [[ -d /run/rvdk ]]; then
        remove_path "/run/rvdk"
    fi

    if [[ "$os_type" == "Linux" ]] && typeset -f rvdk_restore_login_motd >/dev/null 2>&1; then
        if rvdk_restore_login_motd "$dry_run"; then
            removed_count=$(( removed_count + 1 ))
        fi
    fi

    # ==========================================================================
    # TIER 2: Full Purge (`--purge` only)
    # ==========================================================================
    if [[ "$purge" == "true" ]]; then
        local systemd_dirty="false"
        local sysctl_dirty="false"
        local fw4_dirty="false"

        if [[ "$os_type" == "Linux" ]]; then
            local unit_base
            for unit_base in \
                rvdk-thp-tune.service \
                rvdk-net-guard.service \
                cve-2026-98432-guard.service \
                eic7700x-thp-tune.service \
                eic7700x-irq-affinity.service \
                spacemit-k1-irq-affinity.service \
                spacemit-k3-irq-affinity.service \
                rvdk-jupiter2-net-tune.service \
                rvdk-p550-hdmi-off.service \
                rvdk-cpugov.service \
                eic7700x-cpufreq-performance.service \
                eic7700x-cpufreq-iot.service \
                jh7110-cpufreq-performance.service \
                fu740-cpufreq-performance.service \
                spacemit-k1-cpufreq-performance.service \
                spacemit-k1-cpufreq-iot.service \
                spacemit-k3-cpufreq-performance.service \
                spacemit-k3-cpufreq-iot.service \
                dp1000-cpufreq-performance.service \
                atlantis-cpufreq-performance.service \
                ultrarisc-dp1000-cpufreq-performance.service \
                tenstorrent-atlantis-cpufreq-performance.service; do
                if [[ -L "${systemd_unit_dir}/${unit_base}" || -f "${systemd_unit_dir}/${unit_base}" ]]; then
                    stop_disable_systemd_unit "$unit_base"
                    systemd_dirty="true"
                fi
            done

            local helper_sbin
            for helper_sbin in \
                /usr/local/sbin/rvdk-eic7700x-irq-tune \
                /usr/local/sbin/rvdk-spacemit-k1-irq-tune \
                /usr/local/sbin/rvdk-spacemit-k3-irq-tune \
                /usr/local/sbin/rvdk-jupiter2-net-tune.sh \
                /usr/local/sbin/rvdk-p550-hdmi-off; do
                [[ -e "$helper_sbin" || -L "$helper_sbin" ]] && remove_path "$helper_sbin"
            done

            local init_script
            for init_script in \
                /etc/init.d/rvdk-thp-tune \
                /etc/init.d/rvdk-net-guard \
                /etc/init.d/rvdk-cpugov \
                /etc/init.d/cve-2026-98432-guard \
                /etc/init.d/eic7700x-cpufreq \
                /etc/init.d/jh7110-cpufreq \
                /etc/init.d/fu740-cpufreq \
                /etc/init.d/spacemit-k1-cpufreq \
                /etc/init.d/spacemit-k3-cpufreq \
                /etc/init.d/dp1000-cpufreq \
                /etc/init.d/atlantis-cpufreq \
                /etc/init.d/ultrarisc-dp1000-cpufreq \
                /etc/init.d/tenstorrent-atlantis-cpufreq; do
                stop_disable_openwrt_init "$init_script"
            done

            local nft_dropin
            for nft_dropin in \
                /etc/systemd/system/nftables.service.d/90-rvdk-net-guard.conf \
                /etc/systemd/system/nftables.service.d/90-rvdk-cve-2026-98432.conf; do
                if [[ -f "$nft_dropin" || -L "$nft_dropin" ]]; then
                    remove_path "$nft_dropin"
                    systemd_dirty="true"
                fi
            done
            [[ "$dry_run" != "true" ]] && rmdir /etc/systemd/system/nftables.service.d 2>/dev/null || true

            local bsp_systemd_dropin bsp_dropin_dir
            for bsp_systemd_dropin in \
                "${systemd_unit_dir}/spacemit-k1-irq-affinity.service.d/90-rvdk-orangepi-rv2.conf" \
                "${systemd_unit_dir}/spacemit-k1-cpufreq-iot.service.d/90-rvdk-orangepi-rv2.conf"; do
                bsp_dropin_dir="$(dirname "$bsp_systemd_dropin")"
                if [[ -f "$bsp_systemd_dropin" || -L "$bsp_systemd_dropin" ]]; then
                    remove_path "$bsp_systemd_dropin"
                    systemd_dirty="true"
                    if [[ "$dry_run" == "true" && -d "$bsp_dropin_dir" && ! -L "$bsp_dropin_dir" ]]; then
                        log_info "[DRY-RUN] Would remove directory if empty: ${bsp_dropin_dir}"
                    fi
                fi
                if [[ "$dry_run" != "true" && -d "$bsp_dropin_dir" && ! -L "$bsp_dropin_dir" ]]; then
                    rmdir "$bsp_dropin_dir" 2>/dev/null || true
                fi
            done

            if [[ -f /etc/systemd/journald.conf.d/90-rvdk-deeptune.conf ]]; then
                remove_path "/etc/systemd/journald.conf.d/90-rvdk-deeptune.conf"
                [[ "$dry_run" != "true" ]] && rmdir /etc/systemd/journald.conf.d 2>/dev/null || true
                systemd_dirty="true"
            fi

            if [[ -f /etc/systemd/timesyncd.conf.d/10-rvdk-ntp.conf ]]; then
                remove_path "/etc/systemd/timesyncd.conf.d/10-rvdk-ntp.conf"
                [[ "$dry_run" != "true" ]] && rmdir /etc/systemd/timesyncd.conf.d 2>/dev/null || true
                systemd_dirty="true"
            fi

            if [[ -f /etc/systemd/resolved.conf.d/10-rvdk-dns.conf ]]; then
                remove_path "/etc/systemd/resolved.conf.d/10-rvdk-dns.conf"
                [[ "$dry_run" != "true" ]] && rmdir /etc/systemd/resolved.conf.d 2>/dev/null || true
                systemd_dirty="true"
            fi

            remove_path "/etc/nftables.d/10-rvdk-ip-options.nft"
            remove_path "/etc/rvdk-net-guard.nft"
            remove_path "/etc/nftables.d/10-cve-2026-98432.nft"
            remove_path "/etc/nftables.d/cve-2026-98432.nft"
            remove_path "/etc/cve-2026-98432.nft"

            local fw4_snippet
            for fw4_snippet in \
                /usr/share/nftables.d/ruleset-post/10-rvdk-net-guard.nft \
                /usr/share/nftables.d/ruleset-post/10-cve-2026-98432.nft; do
                if [[ -e "$fw4_snippet" || -L "$fw4_snippet" ]]; then
                    remove_path "$fw4_snippet"
                    fw4_dirty="true"
                fi
            done

            if command -v nft >/dev/null 2>&1; then
                local nft_tbl
                for nft_tbl in rvdk_net_guard cve_2026_98432; do
                    if nft list table ip "$nft_tbl" >/dev/null 2>&1; then
                        if [[ "$dry_run" == "true" ]]; then
                            log_info "[DRY-RUN] Would flush & delete nftables table: ip ${nft_tbl}"
                            removed_count=$(( removed_count + 1 ))
                        else
                            nft delete table ip "$nft_tbl" 2>/dev/null || true
                            log_ok "Deleted live nftables table: ip ${nft_tbl}"
                            removed_count=$(( removed_count + 1 ))
                        fi
                    fi
                done
            fi

            if [[ "$fw4_dirty" == "true" ]]; then
                if [[ "$dry_run" == "true" ]]; then
                    log_info "[DRY-RUN] Would reload OpenWrt fw4 firewall ruleset"
                else
                    fw4 reload >/dev/null 2>&1 || true
                fi
            fi

            local sc_file
            for sc_file in \
                /etc/sysctl.d/95-rvdk-deeptune.conf \
                /etc/sysctl.d/99-rvdk-net-guard.conf \
                /etc/sysctl.d/99-cve-2026-98432-tcp.conf \
                /etc/sysctl.d/90-sifive-p550-pmu.conf \
                /etc/sysctl.d/90-sifive-u74-pmu.conf \
                /etc/sysctl.d/90-starfive-u74-pmu.conf \
                /etc/sysctl.d/90-spacemit-x60-pmu.conf \
                /etc/sysctl.d/90-spacemit-x100-pmu.conf \
                /etc/sysctl.d/90-ultrarisc-cp100-pmu.conf \
                /etc/sysctl.d/90-tenstorrent-ascalon-pmu.conf; do
                if [[ -e "$sc_file" || -L "$sc_file" ]]; then
                    remove_path "$sc_file"
                    sysctl_dirty="true"
                fi
            done

            local w_sc_file
            for w_sc_file in \
                /etc/sysctl.d/89-rvdk-io-uring.conf \
                /etc/sysctl.d/90-rvdk-pg18-hugepages.conf \
                /etc/sysctl.d/90-rvdk-tailscale-forwarding.conf; do
                if [[ -e "$w_sc_file" || -L "$w_sc_file" ]]; then
                    if [[ "$include_workloads" == "true" ]]; then
                        remove_path "$w_sc_file"
                        sysctl_dirty="true"
                    else
                        log_skip "Preserved workload sysctl ${w_sc_file} (pass '--include-workloads' to purge)"
                    fi
                fi
            done

            local mp_file
            for mp_file in \
                /etc/modprobe.d/85-rvdk-os-deeptune.conf \
                /etc/modprobe.d/90-rvdk-*.conf \
                /etc/udev/rules.d/60-rvdk-jupiter2-storage.rules \
                /etc/apt/preferences.d/nosnap.pref \
                /etc/apt/apt.conf.d/90-p550-bsp-protect \
                /etc/apt/apt.conf.d/90-starfive-bsp-protect \
                /etc/apt/apt.conf.d/90-spacemit-bsp-protect \
                /etc/apt/apt.conf.d/90-sifive-fu740-bsp-protect \
                /etc/apt/apt.conf.d/90-ultrarisc-bsp-protect \
                /etc/apt/apt.conf.d/90-tenstorrent-bsp-protect; do
                [[ -e "$mp_file" || -L "$mp_file" ]] && remove_path "$mp_file"
            done

            local -a w_dropins=(
                /etc/needrestart/conf.d/90-rvdk-stateful.conf
                /etc/apt/sources.list.d/rvdk-local-pgdg.list
                /etc/apt/sources.list.d/rvdk-local-pgdg-19.list
                /etc/apt/sources.list.d/pgdg.list
            )
            local _pgdg_extra
            while IFS= read -r _pgdg_extra; do
                [[ -n "$_pgdg_extra" && "$_pgdg_extra" != "/etc/apt/sources.list.d/rvdk-local-pgdg-19.list" ]] && w_dropins+=("$_pgdg_extra")
            done < <(find /etc/apt/sources.list.d -maxdepth 1 \( -type f -o -type l \) -name 'rvdk-local-pgdg-*.list' 2>/dev/null | LC_ALL=C sort)

            local w_dropin
            for w_dropin in "${w_dropins[@]}"; do
                if [[ -e "$w_dropin" || -L "$w_dropin" ]]; then
                    if [[ "$include_workloads" == "true" ]]; then
                        remove_path "$w_dropin"
                    else
                        log_skip "Preserved workload drop-in ${w_dropin} (pass '--include-workloads' to purge)"
                    fi
                fi
            done

            local w_systemd_dropin w_dropin_dir
            for w_systemd_dropin in \
                /etc/systemd/system/postgresql@.service.d/90-rvdk-qos.conf \
                /etc/systemd/system/mosquitto.service.d/90-rvdk-runtime.conf \
                /etc/systemd/system/ntfy.service.d/90-rvdk-runtime.conf \
                /etc/systemd/system/nfs-server.service.d/90-rvdk-qos.conf \
                /etc/systemd/system/nfs-ganesha.service.d/90-rvdk-qos.conf; do
                if [[ -e "$w_systemd_dropin" || -L "$w_systemd_dropin" ]]; then
                    if [[ "$include_workloads" == "true" ]]; then
                        remove_path "$w_systemd_dropin"
                        systemd_dirty="true"
                        w_dropin_dir="$(dirname "$w_systemd_dropin")"
                        if [[ -d "$w_dropin_dir" && ! -L "$w_dropin_dir" ]]; then
                            if [[ "$dry_run" == "true" ]]; then
                                log_info "[DRY-RUN] Would remove directory if empty: ${w_dropin_dir}"
                            else
                                rmdir "$w_dropin_dir" 2>/dev/null || true
                            fi
                        fi
                    else
                        log_skip "Preserved workload systemd drop-in ${w_systemd_dropin} (pass '--include-workloads' to purge)"
                    fi
                fi
            done

            if [[ -L "${systemd_unit_dir}/rvdk-tailscale-gro.service" || -f "${systemd_unit_dir}/rvdk-tailscale-gro.service" ]]; then
                if [[ "$include_workloads" == "true" ]]; then
                    stop_disable_systemd_unit "rvdk-tailscale-gro.service"
                    systemd_dirty="true"
                else
                    log_skip "Preserved workload systemd unit ${systemd_unit_dir}/rvdk-tailscale-gro.service (pass '--include-workloads' to purge)"
                fi
            fi

            if [[ "$restore_backups" == "true" ]]; then
                restore_preserved_backups
                unmask_systemd_user_units
            elif [[ -d "$backup_root" ]]; then
                log_skip "Skipped restoring config backups from ${backup_root} (--no-restore-backups)"
            fi
        fi

        remove_path "/etc/rvdk"
        if [[ "$include_workloads" == "true" || -L "$state_root" ]]; then
            remove_path "$state_root"
        elif [[ -d "$state_root" ]]; then
            local st_entry st_base preserved_workloads="false"
            for st_entry in "${state_root}/"*; do
                [[ -e "$st_entry" || -L "$st_entry" ]] || continue
                st_base="$(basename "$st_entry")"
                case "$st_base" in
                    pgdg-riscv64|ntfy-riscv64)
                        log_skip "Preserved workload cache ${st_entry} (pass '--include-workloads' to purge)"
                        preserved_workloads="true"
                        ;;
                    *)
                        remove_path "$st_entry"
                        ;;
                esac
            done
            if [[ "$preserved_workloads" == "false" ]]; then
                if [[ "$dry_run" == "true" ]]; then
                    log_info "[DRY-RUN] Would remove directory if empty: ${state_root}"
                else
                    rmdir "$state_root" 2>/dev/null && log_ok "Removed ${state_root}" || true
                fi
            fi
        fi

        if [[ "$dry_run" != "true" && "$os_type" == "Linux" ]]; then
            if [[ "$systemd_dirty" == "true" ]] && command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            if [[ "$sysctl_dirty" == "true" ]] && command -v sysctl >/dev/null 2>&1; then
                sysctl --system >/dev/null 2>&1 || true
            fi
        fi
    else
        if [[ -d /etc/rvdk || -d "$state_root" ]]; then
            log_skip "Preserved /etc/rvdk & ${state_root} (pass '--purge' to remove state & tuning drop-ins)"
        fi
    fi

    if [[ "$dry_run" == "true" ]]; then
        log_ok "Dry-run complete (${removed_count} item(s) matched)."
    elif (( removed_count == 0 )); then
        log_skip "RVDK artifacts already absent; nothing to remove."
    else
        log_ok "RVDK uninstall complete (${removed_count} item(s) removed/restored)."
    fi
}

main "$@"; exit 0
