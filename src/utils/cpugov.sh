#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Utility: CPU Frequency Governor Toggle (`eco` | `perf`)
# Path: riscv-data-kit/src/utils/cpugov.sh
#
# Description:
#   Runtime and persistent CPU frequency governor switcher across Linux RISC-V
#   (and generic Linux) systems:
#     • eco    (dynamic eco) : Select dynamic scaling (`schedutil` -> `ondemand`
#                              -> `conservative`, or `powersave` on active P-state
#                              drivers such as `intel_pstate`/`amd-pstate-epp`)
#     • perf   (performance) : Pin all cpufreq policies to `performance`
#     • status               : Inspect live governor(s), clock rates, available
#                              governors, and boot persistence state (unprivileged)
#
# Usage:
#   rvdk cpugov [status] [--json]
#   sudo rvdk cpugov eco  [--persist|--ephemeral]
#   sudo rvdk cpugov perf [--persist|--ephemeral]
# ==============================================================================

# Re-exec under bash when invoked via zsh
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
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/.." && pwd)"

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:CPUGOV]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1" >&2; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_require_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || log_fatal "Root privileges required."; }
        rvdk_sanitize_locale() { export LANG=C LC_ALL=C; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
    fi
fi

print_cpugov_help() {
    cat <<'EOF'
Usage:
  rvdk cpugov [status] [--json]
  sudo rvdk cpugov eco  [--persist|--ephemeral]
  sudo rvdk cpugov perf [--persist|--ephemeral]

Modes:
  eco   (aliases: powersave, powersaver)  Switch to dynamic eco governor (`schedutil`->`ondemand`->`conservative`, or `powersave` on active P-state)
  perf  (aliases: performance, lfg)       Switch CPU frequency governor to `performance`
  status (default, unprivileged)          Inspect live governor(s), clock MHz, and persistence

Options:
  --persist       Apply live and persist across reboots via systemd/procd + cpufrequtils (default)
  --ephemeral     Apply live to sysfs / powerprofilesctl only without modifying boot persistence
  --force-unsafe  Override silicon safety guards (dev/serial-console testing only)
  --json          (status) Emit schema_version=1 JSON telemetry
  -h, --help      Show this help message and exit
EOF
}

_cpugov_json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

_cpugov_discover_cpus() {
    local sysfs_root="$1"
    local cpu_root="${sysfs_root}/devices/system/cpu"
    [[ -d "$cpu_root" ]] || return 0

    local -a idx_list=()
    local d base idx
    for d in "${cpu_root}"/cpu[0-9]*/cpufreq; do
        [[ -d "$d" && -f "${d}/scaling_governor" ]] || continue
        base="$(basename "$(dirname "$d")")"
        idx="${base#cpu}"
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        idx_list+=("$idx")
    done

    [[ ${#idx_list[@]} -gt 0 ]] || return 0

    local sorted_idx
    while IFS= read -r sorted_idx; do
        [[ -n "$sorted_idx" ]] && printf '%s/cpu%s/cpufreq\n' "$cpu_root" "$sorted_idx"
    done < <(printf '%s\n' "${idx_list[@]}" | sort -n)
}

_cpugov_khz_to_mhz() {
    local khz="${1:-}"
    if [[ "$khz" =~ ^[0-9]+$ ]]; then
        printf '%d' $(( khz / 1000 ))
    else
        printf 'unknown'
    fi
}

_cpugov_mode_label_for_gov() {
    case "${1:-}" in
        schedutil|ondemand|conservative|powersave) printf 'eco' ;;
        performance) printf 'perf' ;;
        mixed)       printf 'mixed' ;;
        "")          printf 'unavailable' ;;
        *)           printf 'custom' ;;
    esac
}

_cpugov_is_active_pstate_driver() {
    case "${1:-}" in
        intel_pstate|amd-pstate-epp) return 0 ;;
        *) return 1 ;;
    esac
}

_cpugov_detect_soc() {
    local sysfs_root="$1"
    local etc_root="$2"

    if [[ -n "${RVDK_CPUGOV_SOC_OVERRIDE:-}" ]]; then
        printf '%s' "$RVDK_CPUGOV_SOC_OVERRIDE"
        return 0
    fi
    if [[ -n "${RVDK_SOC:-}" ]]; then
        printf '%s' "$RVDK_SOC"
        return 0
    fi

    local kit_env="${etc_root}/rvdk/kit.env"
    if [[ -r "$kit_env" ]]; then
        local kit_soc
        kit_soc="$(awk -F= '/^RVDK_SOC=/ {gsub(/["'\''[:space:]]/, "", $2); print $2; exit}' "$kit_env" 2>/dev/null || true)"
        if [[ -n "$kit_soc" ]]; then
            printf '%s' "$kit_soc"
            return 0
        fi
    fi

    # Only probe host /proc/device-tree when operating on real /sys (keeps fake-sysfs tests hermetic)
    if [[ "$sysfs_root" == "/sys" ]]; then
        local dt_compat="" dt_model=""
        if [[ -r /proc/device-tree/compatible ]]; then
            dt_compat="$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)"
        fi
        if [[ -r /proc/device-tree/model ]]; then
            dt_model="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)"
        fi
        case "${dt_compat} ${dt_model}" in
            *eswin,eic7700*|*"EIC7700"*|*"Premier P550"*|*"Megrez"*|*"StarPro64"*)
                printf 'eswin/eic7700x'
                return 0
                ;;
        esac
    fi

    printf ''
}

_cpugov_unit_target_label() {
    local file="$1"
    local g
    for g in schedutil ondemand conservative powersave; do
        if grep -Fq "\"${g}\"" "$file" 2>/dev/null; then
            printf 'eco (%s)' "$g"
            return 0
        fi
    done
    if grep -Fq '"performance"' "$file" 2>/dev/null; then
        printf 'perf (performance)'
        return 0
    fi
    printf 'configured'
}

_cpugov_detect_persistence() {
    local etc_root="$1"
    local unit_file="${etc_root}/systemd/system/rvdk-cpugov.service"
    local procd_file="${etc_root}/init.d/rvdk-cpugov"
    local cpufrequtils_file="${etc_root}/default/cpufrequtils"

    if [[ -f "$unit_file" ]]; then
        local target state_suffix=""
        target="$(_cpugov_unit_target_label "$unit_file")"
        if [[ "$etc_root" == "/etc" ]] && command -v systemctl >/dev/null 2>&1; then
            if ! systemctl is-enabled --quiet rvdk-cpugov.service 2>/dev/null; then
                state_suffix=" [disabled]"
            fi
        fi
        printf 'systemd:%s (%s)%s' "$target" "$unit_file" "$state_suffix"
        return 0
    fi
    if [[ -f "$procd_file" ]]; then
        local target
        target="$(_cpugov_unit_target_label "$procd_file")"
        printf 'procd:%s (%s)' "$target" "$procd_file"
        return 0
    fi
    if [[ -f "$cpufrequtils_file" ]]; then
        local gov_line
        gov_line="$(awk -F= '/^GOVERNOR=/ {gsub(/"/, "", $2); print $2; exit}' "$cpufrequtils_file" 2>/dev/null || true)"
        if [[ -n "$gov_line" ]]; then
            printf 'cpufrequtils:%s (%s)' "$gov_line" "$cpufrequtils_file"
            return 0
        fi
    fi
    printf 'none'
}

_cpugov_status() {
    local sysfs_root="$1"
    local etc_root="$2"
    local json_mode="$3"

    local -a cpu_dirs=()
    local d
    while IFS= read -r d; do
        [[ -n "$d" ]] && cpu_dirs+=("$d")
    done < <(_cpugov_discover_cpus "$sysfs_root")

    local persist_info
    persist_info="$(_cpugov_detect_persistence "$etc_root")"

    if [[ ${#cpu_dirs[@]} -eq 0 ]]; then
        if [[ "$json_mode" == "true" ]]; then
            printf '{"schema_version":1,"available":false,"mode":"unavailable","governor":"","cpu_count":0,"available_governors":[],"persistence":"%s","cpus":[]}\n' \
                "$(_cpugov_json_escape "$persist_info")"
        else
            log_info "CPUFreq status: unavailable (no scaling_governor under ${sysfs_root}/devices/system/cpu; firmware-fixed clock or driver unloaded)"
            printf '  Persistence : %s\n' "$persist_info"
        fi
        return 0
    fi

    local first_gov="" uniform_gov="" avail_raw=""
    local -a cpu_json_items=()
    local -a cpu_lines=()
    local cpu_name gov cur_khz min_khz max_khz cur_mhz min_mhz max_mhz

    for d in "${cpu_dirs[@]}"; do
        cpu_name="$(basename "$(dirname "$d")")"
        gov="$(tr -d '[:space:]' < "${d}/scaling_governor" 2>/dev/null || true)"
        if [[ -z "$first_gov" ]]; then
            first_gov="$gov"
            uniform_gov="$gov"
        elif [[ "$gov" != "$first_gov" ]]; then
            uniform_gov="mixed"
        fi
        if [[ -z "$avail_raw" && -r "${d}/scaling_available_governors" ]]; then
            avail_raw="$(tr -s '[:space:]' ' ' < "${d}/scaling_available_governors" 2>/dev/null | sed 's/^ //; s/ $//' || true)"
        fi
        cur_khz=""
        if [[ -r "${d}/scaling_cur_freq" ]]; then
            cur_khz="$(tr -d '[:space:]' < "${d}/scaling_cur_freq" 2>/dev/null || true)"
        elif [[ -r "${d}/cpuinfo_cur_freq" ]]; then
            cur_khz="$(tr -d '[:space:]' < "${d}/cpuinfo_cur_freq" 2>/dev/null || true)"
        fi
        min_khz="$(tr -d '[:space:]' < "${d}/scaling_min_freq" 2>/dev/null || true)"
        max_khz="$(tr -d '[:space:]' < "${d}/scaling_max_freq" 2>/dev/null || true)"
        cur_mhz="$(_cpugov_khz_to_mhz "$cur_khz")"
        min_mhz="$(_cpugov_khz_to_mhz "$min_khz")"
        max_mhz="$(_cpugov_khz_to_mhz "$max_khz")"

        cpu_lines+=("  ${cpu_name}: governor=${gov:-unknown} cur=${cur_mhz}MHz (range ${min_mhz}..${max_mhz}MHz)")
        cpu_json_items+=("{\"cpu\":\"$(_cpugov_json_escape "$cpu_name")\",\"governor\":\"$(_cpugov_json_escape "$gov")\",\"cur_khz\":\"$(_cpugov_json_escape "$cur_khz")\",\"min_khz\":\"$(_cpugov_json_escape "$min_khz")\",\"max_khz\":\"$(_cpugov_json_escape "$max_khz")\"}")
    done

    local mode_label
    mode_label="$(_cpugov_mode_label_for_gov "$uniform_gov")"

    if [[ "$json_mode" == "true" ]]; then
        local avail_json="" tok
        for tok in $avail_raw; do
            avail_json+="${avail_json:+,}\"$(_cpugov_json_escape "$tok")\""
        done
        local cpus_json="" item
        for item in "${cpu_json_items[@]}"; do
            cpus_json+="${cpus_json:+,}${item}"
        done
        printf '{"schema_version":1,"available":true,"mode":"%s","governor":"%s","cpu_count":%d,"available_governors":[%s],"persistence":"%s","cpus":[%s]}\n' \
            "$(_cpugov_json_escape "$mode_label")" \
            "$(_cpugov_json_escape "$uniform_gov")" \
            "${#cpu_dirs[@]}" \
            "$avail_json" \
            "$(_cpugov_json_escape "$persist_info")" \
            "$cpus_json"
        return 0
    fi

    log_info "CPUFreq governor: ${mode_label} (${uniform_gov}) across ${#cpu_dirs[@]} CPU(s)"
    [[ -n "$avail_raw" ]] && printf '  Available   : %s\n' "$avail_raw"
    printf '  Persistence : %s\n' "$persist_info"
    local line
    for line in "${cpu_lines[@]}"; do
        printf '%s\n' "$line"
    done
}

_cpugov_write_cpufrequtils() {
    local etc_root="$1"
    local target_gov="$2"
    local cfg_file="${etc_root}/default/cpufrequtils"
    [[ -f "$cfg_file" ]] || return 1

    if grep -Eq "^GOVERNOR=\"?${target_gov}\"?$" "$cfg_file" 2>/dev/null; then
        return 1
    fi

    if grep -Eq '^GOVERNOR=' "$cfg_file" 2>/dev/null; then
        local updated
        updated="$(sed "s/^GOVERNOR=.*/GOVERNOR=\"${target_gov}\"/" "$cfg_file")"
        printf '%s\n' "$updated" | rvdk_atomic_write "$cfg_file" 0644
    else
        {
            cat "$cfg_file"
            printf '\nGOVERNOR="%s"\n' "$target_gov"
        } | rvdk_atomic_write "$cfg_file" 0644
    fi
    return 0
}

_cpugov_persist_boot() {
    local etc_root="$1"
    local target_gov="$2"
    local ppd_profile="$3"
    local changed="false"

    if _cpugov_write_cpufrequtils "$etc_root" "$target_gov"; then
        changed="true"
    fi

    local use_systemd="false"
    if [[ "$etc_root" == "/etc" ]]; then
        command -v systemctl >/dev/null 2>&1 && use_systemd="true"
    elif [[ -d "${etc_root}/systemd/system" ]]; then
        use_systemd="true"
    fi

    if [[ "$use_systemd" == "true" ]]; then
        local unit_dir="${etc_root}/systemd/system"
        local unit_file="${unit_dir}/rvdk-cpugov.service"
        local want_unit
        want_unit="[Unit]
Description=RVDK CPU Frequency Governor Override (${target_gov})
After=multi-user.target power-profiles-daemon.service ondemand.service cpufrequtils.service orangepi-hardware-optimize.service armbian-hardware-optimize.service eic7700x-cpufreq-performance.service eic7700x-cpufreq-iot.service jh7110-cpufreq-performance.service fu740-cpufreq-performance.service spacemit-k1-cpufreq-performance.service spacemit-k1-cpufreq-iot.service spacemit-k3-cpufreq-performance.service spacemit-k3-cpufreq-iot.service dp1000-cpufreq-performance.service atlantis-cpufreq-performance.service ultrarisc-dp1000-cpufreq-performance.service tenstorrent-atlantis-cpufreq-performance.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ -x /usr/bin/powerprofilesctl ] && /usr/bin/powerprofilesctl set ${ppd_profile} >/dev/null 2>&1 || true; for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do [ -f \"\$g\" ] && printf \"%s\\n\" \"${target_gov}\" > \"\$g\" || true; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"

        if ! printf '%s\n' "$want_unit" | cmp -s - "$unit_file" 2>/dev/null; then
            printf '%s\n' "$want_unit" | rvdk_atomic_write "$unit_file" 0644
            changed="true"
            if [[ "$etc_root" == "/etc" ]] && command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload >/dev/null 2>&1 || true
                systemctl enable rvdk-cpugov.service >/dev/null 2>&1 || true
            fi
        elif [[ "$etc_root" == "/etc" ]] && command -v systemctl >/dev/null 2>&1; then
            if ! systemctl is-enabled --quiet rvdk-cpugov.service 2>/dev/null; then
                systemctl enable rvdk-cpugov.service >/dev/null 2>&1 || true
                changed="true"
            fi
        fi
    elif [[ -f "${etc_root}/rc.common" ]]; then
        local procd_file="${etc_root}/init.d/rvdk-cpugov"
        local want_procd
        want_procd="#!/bin/sh /etc/rc.common
START=96
start() {
    for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
        [ -f \"\$g\" ] && printf \"%s\\n\" \"${target_gov}\" > \"\$g\" 2>/dev/null || true
    done
}"
        if ! printf '%s\n' "$want_procd" | cmp -s - "$procd_file" 2>/dev/null; then
            printf '%s\n' "$want_procd" | rvdk_atomic_write "$procd_file" 0755
            changed="true"
            if [[ "$etc_root" == "/etc" ]]; then
                "$procd_file" enable >/dev/null 2>&1 || true
            fi
        fi
    fi

    [[ "$changed" == "true" ]]
}

# Minimum safe floor (kHz) for static `powersave` fallback on non-P-state drivers
# (e.g. cpufreq-dt). Some SoC device trees expose a 24 MHz crystal-bypass OPP
# (`24000 kHz`); statically pinning all cores to < 100 MHz via `powersave`
# starves systemd, network, and telemetry daemons into an effective hang.
_CPUGOV_STATIC_POWERSAVE_MIN_SAFE_KHZ=100000

_cpugov_resolve_eco_governor() {
    local -a cpu_dirs=("$@")
    local cand d avail_file avail_raw all_have_avail="false" ok driver=""
    for d in "${cpu_dirs[@]}"; do
        if [[ -r "${d}/scaling_available_governors" ]]; then
            all_have_avail="true"
            break
        fi
    done

    if [[ "$all_have_avail" != "true" ]]; then
        if [[ -r "${cpu_dirs[0]}/scaling_driver" ]]; then
            driver="$(tr -d '[:space:]' < "${cpu_dirs[0]}/scaling_driver" 2>/dev/null || true)"
        fi
        if _cpugov_is_active_pstate_driver "$driver"; then
            printf 'powersave'
        else
            printf 'schedutil'
        fi
        return 0
    fi

    for cand in schedutil ondemand conservative powersave; do
        ok="true"
        for d in "${cpu_dirs[@]}"; do
            avail_file="${d}/scaling_available_governors"
            [[ -r "$avail_file" ]] || continue
            avail_raw="$(tr -s '[:space:]' ' ' < "$avail_file" 2>/dev/null | sed 's/^ //; s/ $//' || true)"
            [[ -n "$avail_raw" ]] || continue
            case " ${avail_raw} " in
                *" ${cand} "*) ;;
                *)
                    ok="false"
                    break
                    ;;
            esac
        done
        if [[ "$ok" == "true" ]]; then
            printf '%s' "$cand"
            return 0
        fi
    done

    return 1
}

_cpugov_guard_static_powersave() {
    local -a cpu_dirs=("$@")
    local d driver min_khz min_mhz cpu_name
    for d in "${cpu_dirs[@]}"; do
        driver=""
        [[ -r "${d}/scaling_driver" ]] && driver="$(tr -d '[:space:]' < "${d}/scaling_driver" 2>/dev/null || true)"
        if _cpugov_is_active_pstate_driver "$driver"; then
            continue
        fi
        min_khz=""
        if [[ -r "${d}/scaling_min_freq" ]]; then
            min_khz="$(tr -d '[:space:]' < "${d}/scaling_min_freq" 2>/dev/null || true)"
        elif [[ -r "${d}/cpuinfo_min_freq" ]]; then
            min_khz="$(tr -d '[:space:]' < "${d}/cpuinfo_min_freq" 2>/dev/null || true)"
        fi
        if [[ "$min_khz" =~ ^[0-9]+$ ]] && (( min_khz > 0 && min_khz < _CPUGOV_STATIC_POWERSAVE_MIN_SAFE_KHZ )); then
            cpu_name="$(basename "$(dirname "$d")")"
            min_mhz="$(_cpugov_khz_to_mhz "$min_khz")"
            log_fatal "Refusing static 'powersave' fallback on ${cpu_name} (driver=${driver:-unknown}): scaling_min_freq=${min_mhz}MHz (${min_khz}kHz) is below ${_CPUGOV_STATIC_POWERSAVE_MIN_SAFE_KHZ}kHz and no dynamic eco governor (schedutil/ondemand/conservative) is exposed."
        fi
    done
}

_cpugov_write_live_governor() {
    local sysfs_root="$1"
    local target_gov="$2"
    local ppd_profile="$3"
    shift 3
    local -a cpu_dirs=("$@")
    local live_changed="false"

    # Align power-profiles-daemon first so it does not immediately overwrite sysfs writes
    if [[ "$sysfs_root" == "/sys" ]] && command -v powerprofilesctl >/dev/null 2>&1; then
        local cur_ppd
        cur_ppd="$(powerprofilesctl get 2>/dev/null || true)"
        if [[ -n "$cur_ppd" && "$cur_ppd" != "$ppd_profile" ]]; then
            if powerprofilesctl set "$ppd_profile" >/dev/null 2>&1; then
                live_changed="true"
            fi
        fi
    fi

    local d cpu_name gov_file cur_gov after_gov
    for d in "${cpu_dirs[@]}"; do
        cpu_name="$(basename "$(dirname "$d")")"
        gov_file="${d}/scaling_governor"
        cur_gov="$(tr -d '[:space:]' < "$gov_file" 2>/dev/null || true)"
        if [[ "$cur_gov" != "$target_gov" ]]; then
            if ! printf '%s\n' "$target_gov" > "$gov_file" 2>/dev/null; then
                log_fatal "Failed to write '${target_gov}' to ${gov_file} (check root permissions and kernel cpufreq driver)."
            fi
            after_gov="$(tr -d '[:space:]' < "$gov_file" 2>/dev/null || true)"
            if [[ "$after_gov" != "$target_gov" ]]; then
                log_fatal "Governor write verification failed on ${cpu_name}: expected '${target_gov}', read back '${after_gov:-empty}'."
            fi
            live_changed="true"
        fi
    done

    [[ "$live_changed" == "true" ]]
}

_cpugov_apply() {
    local sysfs_root="$1"
    local etc_root="$2"
    local mode="$3"
    local persist="$4"
    local force_unsafe="${5:-false}"

    local -a cpu_dirs=()
    local d
    while IFS= read -r d; do
        [[ -n "$d" ]] && cpu_dirs+=("$d")
    done < <(_cpugov_discover_cpus "$sysfs_root")

    if [[ ${#cpu_dirs[@]} -eq 0 ]]; then
        log_fatal "No Linux cpufreq scaling_governor interface found under ${sysfs_root}/devices/system/cpu (kernel uses firmware-fixed clock or cpufreq driver is unloaded)."
    fi

    local detected_soc
    detected_soc="$(_cpugov_detect_soc "$sysfs_root" "$etc_root")"

    local target_gov ppd_profile avail_file avail_raw cpu_name
    case "$mode" in
        eco)
            if [[ "$detected_soc" == "eswin/eic7700x" && "$force_unsafe" != "true" ]]; then
                log_fatal "Refusing 'eco' governor on ESWIN EIC7700X (${detected_soc}): cpufreq-dt exposes a 24MHz crystal-bypass OPP ('powersave' causes 58x slowdown/starvation) and dynamic 'schedutil' hard-locks clk_pll_cpu on 6.12 vendor kernels. Keeping 'performance' (pass --force-unsafe on a non-production dev node with serial console to override)."
            fi
            ppd_profile="power-saver"
            if ! target_gov="$(_cpugov_resolve_eco_governor "${cpu_dirs[@]}")"; then
                avail_raw=""
                if [[ -r "${cpu_dirs[0]}/scaling_available_governors" ]]; then
                    avail_raw="$(tr -s '[:space:]' ' ' < "${cpu_dirs[0]}/scaling_available_governors" 2>/dev/null | sed 's/^ //; s/ $//' || true)"
                fi
                log_fatal "Kernel cpufreq driver does not expose an eco governor (expected one of: schedutil, ondemand, conservative, powersave; available: ${avail_raw:-none})."
            fi
            if [[ "$target_gov" == "powersave" && "$force_unsafe" != "true" ]]; then
                _cpugov_guard_static_powersave "${cpu_dirs[@]}"
            fi
            ;;
        perf)
            target_gov="performance"
            ppd_profile="performance"
            # Fail fast before mutating any CPU if the kernel driver does not expose target_gov
            for d in "${cpu_dirs[@]}"; do
                avail_file="${d}/scaling_available_governors"
                if [[ -r "$avail_file" ]]; then
                    avail_raw="$(tr -s '[:space:]' ' ' < "$avail_file" 2>/dev/null | sed 's/^ //; s/ $//' || true)"
                    if [[ -n "$avail_raw" ]]; then
                        case " ${avail_raw} " in
                            *" ${target_gov} "*) ;;
                            *)
                                cpu_name="$(basename "$(dirname "$d")")"
                                log_fatal "Kernel cpufreq driver on ${cpu_name} does not expose '${target_gov}' governor (available: ${avail_raw})."
                                ;;
                        esac
                    fi
                fi
            done
            ;;
        *)
            log_fatal "Internal error: invalid cpugov mode '${mode}'."
            ;;
    esac

    local changed="false"
    local scope_label="ephemeral"
    [[ "$persist" == "true" ]] && scope_label="persistent"

    # Safety invariant: ALWAYS apply and verify the live sysfs governor transition
    # BEFORE writing or enabling boot persistence (`rvdk-cpugov.service` / procd).
    # A faulty kernel DVFS transition must never leave an enabled unit on disk that
    # could boot-loop the node after a hard reset.
    if _cpugov_write_live_governor "$sysfs_root" "$target_gov" "$ppd_profile" "${cpu_dirs[@]}"; then
        changed="true"
    fi
    if [[ "$persist" == "true" ]]; then
        if _cpugov_persist_boot "$etc_root" "$target_gov" "$ppd_profile"; then
            changed="true"
        fi
    fi

    if [[ "$changed" == "true" ]]; then
        log_ok "Set CPU governor -> '${mode}' (${target_gov}) across ${#cpu_dirs[@]} CPU(s) [${scope_label}]"
    else
        log_skip "CPU governor already converged to '${mode}' (${target_gov}) across ${#cpu_dirs[@]} CPU(s) [${scope_label}]"
    fi
}

main() {
    rvdk_log_init "RVDK:CPUGOV"
    rvdk_sanitize_locale

    local mode=""
    local persist="true"
    local json_mode="false"
    local force_unsafe="false"
    local orig_args=("$@")

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help|help)
                print_cpugov_help
                exit 0
                ;;
            eco|powersave|powersaver)
                [[ -n "$mode" && "$mode" != "eco" ]] && log_fatal "Conflicting cpugov modes specified ('${mode}' and '$1')."
                mode="eco"
                shift
                ;;
            perf|performance|lfg)
                [[ -n "$mode" && "$mode" != "perf" ]] && log_fatal "Conflicting cpugov modes specified ('${mode}' and '$1')."
                mode="perf"
                shift
                ;;
            status|--status)
                [[ -n "$mode" && "$mode" != "status" ]] && log_fatal "Conflicting cpugov modes specified ('${mode}' and '$1')."
                mode="status"
                shift
                ;;
            --persist|--persistent)
                persist="true"
                shift
                ;;
            --ephemeral|--live-only)
                persist="false"
                shift
                ;;
            --force-unsafe)
                force_unsafe="true"
                shift
                ;;
            --json)
                json_mode="true"
                shift
                ;;
            *)
                log_fatal "Unknown argument for 'rvdk cpugov': $1 (expected: eco | perf | status; try --help)"
                ;;
        esac
    done

    [[ -z "$mode" ]] && mode="status"

    local target_os="${RVDK_CPUGOV_OS_OVERRIDE:-$(uname -s)}"
    if [[ "$target_os" != "Linux" ]]; then
        log_fatal "'rvdk cpugov' requires a Linux target node (detected ${target_os})."
    fi

    local sysfs_root="${RVDK_CPUGOV_SYSFS_ROOT:-/sys}"
    local etc_root="${RVDK_CPUGOV_ETC_ROOT:-/etc}"

    if [[ "$mode" == "status" ]]; then
        _cpugov_status "$sysfs_root" "$etc_root" "$json_mode"
        return 0
    fi

    if [[ "$json_mode" == "true" ]]; then
        log_fatal "Option '--json' is only supported with 'rvdk cpugov status'."
    fi

    local script_self="${BASH_SOURCE[0]:-}"
    rvdk_require_root "$script_self" ${orig_args[@]+"${orig_args[@]}"}

    _cpugov_apply "$sysfs_root" "$etc_root" "$mode" "$persist" "$force_unsafe"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
