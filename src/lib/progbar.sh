#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Persistent VT100 Bottom Progress Bar (APT-Fancy Style)
# Path: riscv-data-kit/src/lib/progbar.sh
#
# Modes:
#   1. Standalone Mode (default):
#      Reserves 1 row at the bottom of the terminal (row = ROWS), confines
#      scrolling logs to [1 .. ROWS-1] via DECSTBM (\033[1;<end>r), and restores
#      the full terminal scroll region on EXIT/INT/TERM.
#   2. Stacked Sub-Process Mode (RVDK_PARENT_PROGBAR=1):
#      Draws RVDK sub-module progress on row (ROWS - 1) directly above a parent
#      orchestrator's master progress bar on row (ROWS), keeping scroll margins
#      at [1 .. ROWS-2] without tearing down the parent dock on sub-process exit.
#      Optional parent env hooks:
#        RVDK_PARENT_LABEL       Badge label on row ROWS (default: "Pipeline")
#        RVDK_PARENT_BADGE_SGR   ANSI SGR sequence for parent badge
#        RVDK_PARENT_BAR_SGR     ANSI SGR sequence for parent gauge fill
#        RVDK_PARENT_STATE       Path to parent `<pct>|<msg>` state file
#        RVDK_SUB_STATE          Root-owned path where RVDK writes `<pct>|<msg>`
#   3. Suppressed Mode (--noprogbar | RVDK_NO_PROGBAR=1 | non-TTY | dumb term):
#      All functions become zero-overhead no-ops.
# ==============================================================================

[[ -n "${_RVDK_PROGBAR_SH_LOADED:-}" ]] && return 0
_RVDK_PROGBAR_SH_LOADED=1

# Literal ESC byte (0x1B). Never pass `\0337` through `printf "%b"`, because
# bash parses `\0` + 3 octal digits (`\0337` -> 0xDF) instead of ESC + '7'!
_RVDK_ESC=$'\033'

# Palette:
#   RVDK Blue: #1c49f2 -> RGB(28, 73, 242)
if [[ "${TERM:-}" == "linux" ]]; then
    _RVDK_BADGE_SGR="${_RVDK_ESC}[44;97;1m"
    _RVDK_BAR_SGR="${_RVDK_ESC}[1;34m"
    _RVDK_DEFAULT_PARENT_BADGE_SGR="${_RVDK_ESC}[46;97;1m"
    _RVDK_DEFAULT_PARENT_BAR_SGR="${_RVDK_ESC}[1;36m"
else
    _RVDK_BADGE_SGR="${_RVDK_ESC}[48;2;28;73;242;38;2;255;255;255;1m"
    _RVDK_BAR_SGR="${_RVDK_ESC}[38;2;28;73;242;1m"
    _RVDK_DEFAULT_PARENT_BADGE_SGR="${_RVDK_ESC}[48;2;51;65;85;38;2;255;255;255;1m"
    _RVDK_DEFAULT_PARENT_BAR_SGR="${_RVDK_ESC}[38;2;100;116;139;1m"
fi

_RVDK_PROG_ACTIVE="0"
_RVDK_PROG_MODE="off"       # off | standalone | stacked
_RVDK_PROG_OWNER="0"        # 1 if this shell owns DECSTBM teardown on EXIT
_RVDK_PROG_ROWS=24
_RVDK_PROG_COLS=80
_RVDK_PREV_ROWS=0
_RVDK_PROG_PCT=0
_RVDK_PROG_MSG=""
_RVDK_LINE_OUT=""
_RVDK_SUB_STATE_VALID="0"

_RVDK_FILL_BUF="################################################################"
_RVDK_FILL_BUF="${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}"
_RVDK_PAD_BUF="................................................................"
_RVDK_PAD_BUF="${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}"

_rvdk_prog_out() {
    if [[ -t 1 ]]; then
        printf '%s' "$1" 2>/dev/null || true
    fi
    return 0
}

# Validate RVDK_SUB_STATE confinement (`^/run/rvdk/[A-Za-z0-9._-]+$`,
# root-owned 0700/0755 parent directory, non-symlink target).
_rvdk_prog_validate_sub_state() {
    local path="${1:-}"
    [[ -n "$path" ]] || return 1
    [[ "$path" =~ ^/run/rvdk/[A-Za-z0-9._-]+$ ]] || return 1
    [[ "$path" != "/run/rvdk/." && "$path" != "/run/rvdk/.." ]] || return 1
    [[ ! -L "$path" ]] || return 1

    local pdir powner pmode
    pdir="$(dirname "$path")"
    [[ -d "$pdir" && ! -L "$pdir" ]] || return 1
    powner="$(stat -c '%u' "$pdir" 2>/dev/null || stat -f '%u' "$pdir" 2>/dev/null || echo "")"
    pmode="$(stat -c '%a' "$pdir" 2>/dev/null || stat -f '%Lp' "$pdir" 2>/dev/null || echo "")"
    [[ "$powner" == "0" ]] || return 1
    case "$pmode" in
        700|0700|755|0755) ;;
        *) return 1 ;;
    esac
    return 0
}

# Atomically update validated RVDK_SUB_STATE via same-directory temp file + mv -f
_rvdk_prog_write_sub_state() {
    [[ "$_RVDK_SUB_STATE_VALID" == "1" && -n "${RVDK_SUB_STATE:-}" ]] || return 0
    [[ ! -L "$RVDK_SUB_STATE" ]] || return 0
    local sub_dir sub_base tmp_sub
    sub_dir="$(dirname "$RVDK_SUB_STATE")"
    sub_base="$(basename "$RVDK_SUB_STATE")"
    [[ -d "$sub_dir" && ! -L "$sub_dir" ]] || return 0
    tmp_sub="$(mktemp "${sub_dir}/.${sub_base}.rvdk.XXXXXX" 2>/dev/null || true)"
    [[ -n "$tmp_sub" && ! -L "$tmp_sub" ]] || return 0
    if printf '%s|%s\n' "$_RVDK_PROG_PCT" "$_RVDK_PROG_MSG" > "$tmp_sub" 2>/dev/null; then
        chmod 0644 "$tmp_sub" 2>/dev/null || true
        mv -f "$tmp_sub" "$RVDK_SUB_STATE" 2>/dev/null || rm -f "$tmp_sub" 2>/dev/null || true
    else
        rm -f "$tmp_sub" 2>/dev/null || true
    fi
}

_rvdk_prog_query_geom() {
    local sz="" r="" c=""
    sz="$(stty size <&1 2>/dev/null || stty size < /dev/tty 2>/dev/null || stty size <&2 2>/dev/null || true)"
    if [[ -n "$sz" ]]; then
        r="${sz%% *}"
        c="${sz##* }"
    fi
    if [[ ! "$r" =~ ^[0-9]+$ ]] || (( r <= 0 )); then
        r="$(tput lines 2>/dev/null || echo "${LINES:-24}")"
    fi
    if [[ ! "$c" =~ ^[0-9]+$ ]] || (( c <= 0 )); then
        c="$(tput cols 2>/dev/null || echo "${COLUMNS:-80}")"
    fi
    [[ "$r" =~ ^[0-9]+$ ]] || r=24
    [[ "$c" =~ ^[0-9]+$ ]] || c=80
    _RVDK_PROG_ROWS="$r"
    _RVDK_PROG_COLS="$c"
    return 0
}

# Format a single progress bar row into `_RVDK_LINE_OUT` with ZERO subshell forks (`$(...)`).
# Usage: _rvdk_prog_format_line <badge_label> <badge_ansi> <bar_ansi> <pct> <msg> <cols>
_rvdk_prog_format_line() {
    local label="$1"
    local badge_ansi="$2"
    local bar_ansi="$3"
    local pct="$4"
    local msg="$5"
    local cols="$6"
    local esc="$_RVDK_ESC"

    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100

    local max_vis=$(( cols - 1 ))
    if (( max_vis < 24 )); then
        _RVDK_LINE_OUT=""
        return 0
    fi

    # Fixed 18-char badge (" %-9s [%3d%%] ") so stacked parent & child bars align vertically
    local badge_txt=""
    printf -v badge_txt " %-9s [%3d%%] " "$label" "$pct"

    local bar_w=$(( cols / 4 ))
    (( bar_w < 10 )) && bar_w=10
    (( bar_w > 36 )) && bar_w=36

    # Ensure badge (18) + "[" (1) + bar_w + "]" (1) + 1 = 21 + bar_w fits within max_vis
    if (( 18 + bar_w + 3 > max_vis )); then
        bar_w=$(( max_vis - 21 ))
        (( bar_w < 4 )) && bar_w=4
    fi
    (( bar_w > 256 )) && bar_w=256

    local filled=$(( pct * bar_w / 100 ))
    local empty=$(( bar_w - filled ))
    local hashes="${_RVDK_FILL_BUF:0:$filled}"
    local dots="${_RVDK_PAD_BUF:0:$empty}"

    # Sanitize single-line message and clamp to remaining columns
    msg="${msg//$'\r'/}"
    msg="${msg//$'\n'/ }"
    msg="${msg//"$esc"/}"
    local msg_budget=$(( max_vis - 18 - bar_w - 3 - 1 ))
    local msg_part=""
    if (( msg_budget >= 4 )) && [[ -n "$msg" ]]; then
        if (( ${#msg} > msg_budget )); then
            msg_part=" ${msg:0:$(( msg_budget - 3 ))}..."
        else
            msg_part=" ${msg}"
        fi
    fi

    printf -v _RVDK_LINE_OUT '%s%s%s[0m[%s%s%s[0m%s[2m%s%s[0m]%s' \
        "$badge_ansi" "$badge_txt" "$esc" \
        "$bar_ansi" "$hashes" "$esc" \
        "$esc" "$dots" "$esc" \
        "$msg_part"
    return 0
}

_rvdk_prog_render() {
    [[ "$_RVDK_PROG_ACTIVE" != "1" ]] && return 0

    local esc="$_RVDK_ESC"
    local prev_rows="$_RVDK_PREV_ROWS"
    _RVDK_PREV_ROWS=0
    local rows="$_RVDK_PROG_ROWS"
    local cols="$_RVDK_PROG_COLS"
    (( rows < 10 || cols < 40 )) && return 0

    _rvdk_prog_format_line "RVDK" "$_RVDK_BADGE_SGR" "$_RVDK_BAR_SGR" "$_RVDK_PROG_PCT" "$_RVDK_PROG_MSG" "$cols"
    local rvdk_line="$_RVDK_LINE_OUT"

    if [[ "$_RVDK_PROG_MODE" == "stacked" ]]; then
        local scroll_end=$(( rows - 2 ))
        local sub_row=$(( rows - 1 ))
        local master_row="$rows"
        local seq="${esc}7${esc}[1;${scroll_end}r"

        if (( prev_rows > 0 && prev_rows != rows )); then
            local old_sub=$(( prev_rows - 1 ))
            if (( old_sub >= 1 && old_sub <= rows )); then
                seq+="${esc}[${old_sub};1H${esc}[0K"
            fi
            if (( prev_rows >= 1 && prev_rows <= rows )); then
                seq+="${esc}[${prev_rows};1H${esc}[0K"
            fi
        fi

        seq+="${esc}[${sub_row};1H${rvdk_line}${esc}[0K"

        # Self-heal parent orchestrator bar on row=ROWS if state file is present
        if [[ -n "${RVDK_PARENT_STATE:-}" && -r "${RVDK_PARENT_STATE}" && ! -L "${RVDK_PARENT_STATE}" ]]; then
            local m_raw="" m_pct="0" m_msg="" m_line=""
            local p_label="${RVDK_PARENT_LABEL:-Pipeline}"
            local p_badge="${RVDK_PARENT_BADGE_SGR:-$_RVDK_DEFAULT_PARENT_BADGE_SGR}"
            local p_bar="${RVDK_PARENT_BAR_SGR:-$_RVDK_DEFAULT_PARENT_BAR_SGR}"
            IFS= read -r m_raw < "${RVDK_PARENT_STATE}" 2>/dev/null || true
            if [[ -n "$m_raw" ]]; then
                m_pct="${m_raw%%|*}"
                m_msg="${m_raw#*|}"
                [[ "$m_pct" =~ ^[0-9]+$ ]] || m_pct=0
                _rvdk_prog_format_line "$p_label" "$p_badge" "$p_bar" "$m_pct" "$m_msg" "$cols"
                m_line="$_RVDK_LINE_OUT"
                seq+="${esc}[${master_row};1H${m_line}${esc}[0K"
            fi
        fi

        seq+="${esc}8"
        if (( prev_rows > 0 && prev_rows > rows )); then
            seq+="${esc}[${scroll_end};1H"
        fi
        _rvdk_prog_out "$seq"
    else
        local scroll_end=$(( rows - 1 ))
        local bar_row="$rows"
        local seq="${esc}7${esc}[1;${scroll_end}r"
        if (( prev_rows > 0 && prev_rows != rows && prev_rows <= rows )); then
            seq+="${esc}[${prev_rows};1H${esc}[0K"
        fi
        seq+="${esc}[${bar_row};1H${rvdk_line}${esc}[0K${esc}8"
        if (( prev_rows > 0 && prev_rows > rows )); then
            seq+="${esc}[${scroll_end};1H"
        fi
        _rvdk_prog_out "$seq"
    fi
    return 0
}

_rvdk_prog_on_winch() {
    _RVDK_PREV_ROWS="$_RVDK_PROG_ROWS"
    _rvdk_prog_query_geom
    _rvdk_prog_render
}

_rvdk_prog_register_cleanup() {
    if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
        rvdk_register_cleanup rvdk_prog_cleanup
    elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
        trap 'rvdk_prog_cleanup' EXIT
        trap 'rvdk_prog_cleanup; trap - EXIT INT; kill -INT $$' INT
        trap 'rvdk_prog_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
    fi
}

rvdk_prog_init() {
    local init_label="${1:-Initializing...}"
    local esc="$_RVDK_ESC"

    # Always register cleanup (even on --noprogbar / non-TTY) so _RVDK_OWN_APT_STAMP is reaped
    _rvdk_prog_register_cleanup

    if [[ "${RVDK_NO_PROGBAR:-0}" == "1" || "${NO_PROGBAR:-0}" == "1" ]]; then
        return 0
    fi
    if [[ ! -t 1 || "${TERM:-dumb}" == "dumb" ]]; then
        return 0
    fi

    # Pre-allocate 256-char fill & pad buffers once at init
    _RVDK_FILL_BUF="################################################################"
    _RVDK_FILL_BUF="${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}${_RVDK_FILL_BUF}"
    _RVDK_PAD_BUF="................................................................"
    _RVDK_PAD_BUF="${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}${_RVDK_PAD_BUF}"

    _rvdk_prog_query_geom
    if (( _RVDK_PROG_ROWS < 10 || _RVDK_PROG_COLS < 40 )); then
        return 0
    fi

    _RVDK_PROG_ACTIVE="1"
    _RVDK_PROG_PCT="${RVDK_PROG_BASE:-0}"
    _RVDK_PROG_MSG="$init_label"
    _RVDK_SUB_STATE_VALID="0"

    if [[ "${RVDK_PARENT_PROGBAR:-0}" == "1" ]]; then
        # Stacked above parent orchestrator bar (parent already reserved 2 rows)
        _RVDK_PROG_MODE="stacked"
        _RVDK_PROG_OWNER="0"
        if [[ -n "${RVDK_SUB_STATE:-}" ]] && _rvdk_prog_validate_sub_state "$RVDK_SUB_STATE"; then
            _RVDK_SUB_STATE_VALID="1"
            _rvdk_prog_write_sub_state
        fi
        trap '_rvdk_prog_on_winch' WINCH
        _rvdk_prog_render
    elif [[ "${RVDK_PROGBAR_SESSION:-0}" == "1" ]]; then
        # Child script inside an already-initialized standalone `rvdk` session
        _RVDK_PROG_MODE="standalone"
        _RVDK_PROG_OWNER="0"
        trap '_rvdk_prog_on_winch' WINCH
        _rvdk_prog_render
    else
        # Top-level standalone `rvdk` (or direct module invocation): reserve 1 bottom row.
        # Advance 1 line and step up 1 row BEFORE saving cursor so DECSC is guaranteed
        # to lie within [1 .. scroll_end] prior to activating DECSTBM.
        _RVDK_PROG_MODE="standalone"
        _RVDK_PROG_OWNER="1"
        export RVDK_PROGBAR_SESSION="1"
        local scroll_end=$(( _RVDK_PROG_ROWS - 1 ))
        _rvdk_prog_out $'\n'"${esc}[1A${esc}7${esc}[1;${scroll_end}r${esc}8"
        trap '_rvdk_prog_on_winch' WINCH
        _rvdk_prog_render
    fi
    return 0
}

# Update RVDK progress bar (scales 0..100 into [RVDK_PROG_BASE .. +RVDK_PROG_SPAN])
# Usage: rvdk_prog <pct_0_to_100> <status_message>
rvdk_prog() {
    [[ "$_RVDK_PROG_ACTIVE" != "1" ]] && return 0
    local raw_pct="${1:-0}"
    local msg="${2:-}"
    [[ "$raw_pct" =~ ^[0-9]+$ ]] || raw_pct=0
    (( raw_pct < 0 )) && raw_pct=0
    (( raw_pct > 100 )) && raw_pct=100

    local base="${RVDK_PROG_BASE:-0}"
    local span="${RVDK_PROG_SPAN:-100}"
    [[ "$base" =~ ^[0-9]+$ ]] || base=0
    [[ "$span" =~ ^[0-9]+$ ]] || span=100

    local scaled=$(( base + (raw_pct * span) / 100 ))
    (( scaled < 0 )) && scaled=0
    (( scaled > 100 )) && scaled=100

    _RVDK_PROG_PCT="$scaled"
    [[ -n "$msg" ]] && _RVDK_PROG_MSG="$msg"

    if [[ "$_RVDK_PROG_MODE" == "stacked" && "$_RVDK_SUB_STATE_VALID" == "1" ]]; then
        _rvdk_prog_write_sub_state
    fi

    _rvdk_prog_render
    return 0
}

rvdk_prog_cleanup() {
    local rc=$?
    local esc="$_RVDK_ESC"
    if [[ "$_RVDK_PROG_ACTIVE" == "1" && "$_RVDK_PROG_OWNER" == "1" ]]; then
        _rvdk_prog_query_geom
        local rows="$_RVDK_PROG_ROWS"
        if (( rows >= 2 )); then
            _rvdk_prog_out "${esc}7${esc}[1;${rows}r${esc}[${rows};1H${esc}[0K${esc}8"
        fi
        _RVDK_PROG_ACTIVE="0"
        _RVDK_PROG_OWNER="0"
        unset RVDK_PROGBAR_SESSION 2>/dev/null || true
    fi
    if [[ -n "${_RVDK_OWN_APT_STAMP:-}" ]]; then
        rm -f "${_RVDK_OWN_APT_STAMP}" 2>/dev/null || true
    fi
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        typeset -f _rvdk_cleanup_tmpfiles >/dev/null 2>&1 && _rvdk_cleanup_tmpfiles
    fi
    return "$rc"
}
