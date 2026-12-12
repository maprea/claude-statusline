#!/usr/bin/env bash
#
# Claude Code Status Line Display
# ================================
# Reads Claude Code stdin JSON to render status bar.
#
# Features:
# - Current model
# - Project folder + git branch
# - Last message tokens (input/output)
# - 5hr window progress bar + percentage + time to reset
# - Weekly quota percentage + time to reset
# - Context: progress toward auto-compaction + usage of the full window
# - Effort level (L/M/H/⚡)
# - Session cost (cost.total_cost_usd)
# - Responsive: when the line is wider than $COLUMNS, segments stack onto multiple
#   lines (greedy packing). Disable with CLAUDE_STATUSLINE_STACK=0.
# - Model name color configurable via CLAUDE_STATUSLINE_MODEL_COLOR (256-color index).
#
# Colors: Designed for dark terminals, sober palette
#
# Usage: Configure in ~/.claude/settings.json:
# {
#   "statusLine": {
#     "type": "command",
#     "command": "~/.claude/statusline_display.sh"
#   }
# }

set -euo pipefail

# extglob enables the *([0-9;]) pattern used by visible_width() to strip ANSI
# escape sequences without spawning sed.
shopt -s extglob

# ============================================================================
# Configuration & Colors (ANSI escape codes for dark terminal)
# ============================================================================

# Reset
RST='\033[0m'

# Sober dark terminal palette
DIM='\033[2m'
BOLD='\033[1m'

# Foreground colors
FG_GRAY='\033[38;5;245m'
FG_WHITE='\033[38;5;255m'
FG_CYAN='\033[38;5;80m'
FG_BLUE='\033[38;5;75m'
FG_GREEN='\033[38;5;114m'
FG_YELLOW='\033[38;5;222m'
FG_ORANGE='\033[38;5;216m'
FG_RED='\033[38;5;174m'
FG_PURPLE='\033[38;5;183m'
FG_MAGENTA='\033[38;5;176m'

# Background for progress bar
BG_GRAY='\033[48;5;238m'
BG_GREEN='\033[48;5;22m'
BG_YELLOW='\033[48;5;58m'
BG_RED='\033[48;5;52m'

# Separators
SEP="${FG_GRAY}│${RST}"
SEP_LIGHT="${DIM}·${RST}"

# ============================================================================
# Helper Functions
# ============================================================================

# Read JSON from stdin (Claude Code's input)
read_stdin_json() {
    cat
}

# Format number with K/M suffix (pure bash integer math, one decimal place —
# no external `bc`/`awk` dependency). Truncates like the previous bc version.
format_tokens() {
    local n="$1"
    if (( n >= 1000000 )); then
        printf "%d.%dM" $(( n / 1000000 )) $(( (n % 1000000) / 100000 ))
    elif (( n >= 1000 )); then
        printf "%d.%dK" $(( n / 1000 )) $(( (n % 1000) / 100 ))
    else
        echo "$n"
    fi
}

# Compact window size: 400000 -> 400k, 1000000 -> 1M, 1500000 -> 1.5M.
format_window_size() {
    local n="$1"
    if (( n >= 1000000 )); then
        if (( n % 1000000 == 0 )); then
            printf "%dM" $(( n / 1000000 ))
        else
            printf "%d.%dM" $(( n / 1000000 )) $(( (n % 1000000) / 100000 ))
        fi
    elif (( n >= 1000 )); then
        printf "%dk" $(( n / 1000 ))
    else
        printf "%d" "$n"
    fi
}

# The auto-compact window is not in the status line JSON; recover it from
# tokens / used_percentage. The percentage is an integer, so the true window lies
# within tokens*100/(pct±1); pick the full window if it fits there, else the
# roundest number that does (users and defaults pick round sizes like 400k).
derive_compact_window() {
    local tokens="$1" pct="$2" size="$3"
    local est=$(( tokens * 100 / pct ))
    local lo=$(( tokens * 100 / (pct + 1) ))
    local hi=$size
    (( pct > 1 )) && hi=$(( tokens * 100 / (pct - 1) ))
    if (( size >= lo && size <= hi )); then
        echo "$size"; return
    fi
    local step m
    for step in 100000 50000 10000 1000; do
        m=$(( (est + step / 2) / step * step ))
        if (( m >= lo && m <= hi && m > 0 )); then
            (( m > size )) && m=$size
            echo "$m"; return
        fi
    done
    (( est > size )) && est=$size
    echo "$est"
}

# Get color based on percentage (for thresholds)
get_pct_color() {
    local pct="$1"
    if (( pct < 50 )); then
        echo "$FG_GREEN"
    elif (( pct < 75 )); then
        echo "$FG_YELLOW"
    elif (( pct < 90 )); then
        echo "$FG_ORANGE"
    else
        echo "$FG_RED"
    fi
}

# Get background color for progress bar
get_bar_bg() {
    local pct="$1"
    if (( pct < 50 )); then
        echo "$BG_GREEN"
    elif (( pct < 75 )); then
        echo "$BG_YELLOW"
    else
        echo "$BG_RED"
    fi
}

# Render progress bar
render_progress_bar() {
    local pct="$1"
    local width="${2:-10}"
    local label="${3:-}"
    
    # Clamp percentage
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    
    local filled=$(( pct * width / 100 ))
    local empty=$(( width - filled ))
    
    local bar_bg
    bar_bg=$(get_bar_bg "$pct")
    local pct_color
    pct_color=$(get_pct_color "$pct")
    
    # Build bar
    local bar=""
    if (( filled > 0 )); then
        bar+="${bar_bg}"
        for ((i=0; i<filled; i++)); do
            bar+="▓"
        done
        bar+="${RST}"
    fi
    if (( empty > 0 )); then
        bar+="${BG_GRAY}${FG_GRAY}"
        for ((i=0; i<empty; i++)); do
            bar+="░"
        done
        bar+="${RST}"
    fi
    
    # Add percentage
    printf "%s ${pct_color}%3d%%${RST}" "$bar" "$pct"
    
    if [[ -n "$label" ]]; then
        printf " ${FG_GRAY}%s${RST}" "$label"
    fi
}

# Format time remaining
format_time_remaining() {
    local seconds="$1"
    
    if [[ -z "$seconds" || "$seconds" == "null" || "$seconds" -le 0 ]]; then
        echo "--"
        return
    fi
    
    local hours=$(( seconds / 3600 ))
    local mins=$(( (seconds % 3600) / 60 ))
    
    if (( hours >= 24 )); then
        local days=$(( hours / 24 ))
        hours=$(( hours % 24 ))
        echo "${days}d${hours}h"
    elif (( hours > 0 )); then
        printf "%dh%02dm" "$hours" "$mins"
    else
        printf "%dm" "$mins"
    fi
}

# Format absolute time
format_absolute_time() {
    local timestamp="$1"
    
    if [[ -z "$timestamp" || "$timestamp" == "null" ]]; then
        echo "--:--"
        return
    fi
    
    # Use date to format (works on both macOS and Linux)
    if [[ "$OSTYPE" == "darwin"* ]]; then
        date -r "$timestamp" "+%H:%M" 2>/dev/null || echo "--:--"
    else
        date -d "@$timestamp" "+%H:%M" 2>/dev/null || echo "--:--"
    fi
}

# Visible (display) width of a styled string. SGR color codes come in two forms in
# these strings: *literal* "\033[…m" (from string assignment of vars like RST='\033[0m',
# only turned into ESC bytes by printf '%b' at the very end) and *real* ESC bytes (from
# the few segments built with printf, whose format string interprets \033 immediately —
# e.g. render_progress_bar). We strip both with pure-bash extglob substitutions — no
# sed/awk subprocess — then count code points. The few double-width glyphs we emit (📁,
# ⚡) each occupy two terminal cells but count as one code point, so add +1 per
# occurrence. The count is exact only in a UTF-8 locale; the cascade keeps a small
# MARGIN to absorb any miscount rather than overflow the line.
visible_width() {
    local s="$1"
    local stripped="${s//\\033\[*([0-9;])m/}"
    stripped="${stripped//$'\033'\[*([0-9;])m/}"
    local n=${#stripped}
    local t
    t="${stripped//📁/}"; n=$(( n + (${#stripped} - ${#t}) ))
    t="${stripped//⚡/}"; n=$(( n + (${#stripped} - ${#t}) ))
    echo "$n"
}

# ============================================================================
# Main Rendering
# ============================================================================

main() {
    # Read stdin JSON from Claude Code
    local stdin_json
    stdin_json=$(read_stdin_json)
    
    # ========================================================================
    # Extract data from Claude Code's stdin
    # ========================================================================
    #
    # All fields are pulled in a single jq invocation rather than one subprocess
    # per field — this script runs on a timer, so process spawns add up.
    # Fields are joined with a unit separator (0x1f): unlike tab/space, it is not
    # an IFS whitespace char, so `read` preserves empty fields instead of
    # collapsing consecutive delimiters. Empty/missing values come back as empty
    # strings and are normalized below; the trailing "x" sentinel guards against
    # `read` dropping a trailing empty field.
    local model_id model_name ctx_tokens out_tokens cost_cents context_pct context_size
    local window_pct window_reset_ts weekly_pct weekly_reset_ts effort_level cwd_name
    IFS=$'\x1f' read -r model_id model_name ctx_tokens out_tokens cost_cents context_pct context_size \
        window_pct window_reset_ts weekly_pct weekly_reset_ts effort_level cwd_name _ < <(
        echo "$stdin_json" | jq -r '
            [
                (.model.id // "unknown"),
                (.model.display_name // ""),
                (.context_window.total_input_tokens // 0),
                (.context_window.total_output_tokens // 0),
                # Cents as an integer: bash printf %f breaks in comma-decimal locales.
                (.cost.total_cost_usd | if type == "number" then (. * 100 | round) else "" end),
                (.context_window.used_percentage // 0),
                (.context_window.context_window_size // ""),
                (.rate_limits.five_hour.used_percentage // ""),
                (.rate_limits.five_hour.resets_at // ""),
                (.rate_limits.seven_day.used_percentage // ""),
                (.rate_limits.seven_day.resets_at // ""),
                (.effort_level // (if (.effort | type) == "object" then .effort.level else null end) // ""),
                (.cwd // ""),
                "x"
            ] | map(tostring) | join("\u001f")
        ' 2>/dev/null
    ) || true   # read returns non-zero on EOF (empty/malformed input); the
                # field defaults below handle that case, so don't let set -e abort.

    # Use short model name
    if [[ -n "$model_name" && "$model_name" != "null" ]]; then
        model_display="$model_name"
    else
        # Extract short name from model ID (e.g., claude-opus-4-6 -> Opus)
        case "$model_id" in
            *opus*) model_display="Opus" ;;
            *sonnet*) model_display="Sonnet" ;;
            *haiku*) model_display="Haiku" ;;
            *) model_display="${model_id:-?}" ;;
        esac
    fi

    # Last request's tokens: input (= tokens in context) and output — normalize to 0
    [[ "$ctx_tokens" =~ ^[0-9]+$ ]] || ctx_tokens=0
    [[ "$out_tokens" =~ ^[0-9]+$ ]] || out_tokens=0

    # Context window usage
    [[ -z "$context_pct" || "$context_pct" == "null" ]] && context_pct=0

    # ========================================================================
    # Rate limits from Claude Code's stdin (authoritative server-side data)
    # ========================================================================

    local window_active

    # Get current time once for all calculations
    local now_ts
    now_ts=$(date +%s)

    # Calculate window time remaining. A reset timestamp in the past means the
    # window already rolled over, so the percentage that came with it describes a
    # window that no longer exists — Claude Code keeps handing an idle session the
    # snapshot from its last API response. Drop such a block instead of rendering
    # its stale usage; the new window starts empty.
    local window_remaining=0
    if [[ "$window_reset_ts" =~ ^[0-9]+$ ]] && (( window_reset_ts > now_ts )); then
        window_remaining=$(( window_reset_ts - now_ts ))
        window_active="true"
    else
        window_reset_ts=""
        window_pct=""
        window_active="false"
    fi

    # Same for the weekly window.
    local weekly_remaining=0
    local weekly_active="false"
    if [[ "$weekly_reset_ts" =~ ^[0-9]+$ ]] && (( weekly_reset_ts > now_ts )); then
        weekly_remaining=$(( weekly_reset_ts - now_ts ))
        weekly_active="true"
    else
        weekly_reset_ts=""
        weekly_pct=""
    fi

    # Truncate percentages to integer
    [[ -z "$window_pct" || "$window_pct" == "null" ]] && window_pct=0
    window_pct=${window_pct%%.*}
    [[ -z "$weekly_pct" || "$weekly_pct" == "null" ]] && weekly_pct=0
    weekly_pct=${weekly_pct%%.*}

    # Context window percentage (truncate to integer)
    local context_pct_int
    context_pct_int=${context_pct%%.*}

    # Effort level (extracted above; default to medium when absent)
    if [[ -z "$effort_level" || "$effort_level" == "null" ]]; then
        effort_level="medium"
    fi
    
    # ========================================================================
    # Build segments
    # ========================================================================
    # Each segment maps to one "│"-delimited group. They render at full fidelity;
    # the only responsive behavior is stacking them onto multiple lines (below).

    # 1. Model + project folder + git branch (cwd extracted above).
    # Keep the full cwd path to detect the git branch, then reduce to the folder name.
    local cwd_path="$cwd_name"
    if [[ -z "$cwd_path" || "$cwd_path" == "null" ]]; then
        cwd_path="$PWD"
    fi
    cwd_name="${cwd_path##*/}"

    # Detect the git branch for the working directory. A single git call handles
    # subdirs, worktrees, and detached HEAD (returns "HEAD" -> fall back to short
    # SHA). Outside a repo / git missing -> empty -> the branch is omitted.
    local git_branch=""
    git_branch=$(git -C "$cwd_path" rev-parse --abbrev-ref HEAD 2>/dev/null) || true
    if [[ "$git_branch" == "HEAD" ]]; then
        git_branch=$(git -C "$cwd_path" rev-parse --short HEAD 2>/dev/null) || true
    fi

    # Model name color is configurable (256-color index) via CLAUDE_STATUSLINE_MODEL_COLOR;
    # defaults to 80 (cyan). Guard against a bad value.
    local model_color_code="${CLAUDE_STATUSLINE_MODEL_COLOR:-80}"
    [[ "$model_color_code" =~ ^[0-9]+$ ]] && (( model_color_code <= 255 )) || model_color_code=80
    local fg_model="\033[38;5;${model_color_code}m"

    local seg_model="${fg_model}${BOLD}[${model_display}]${RST}"
    seg_model+=" ${FG_GRAY}📁 ${cwd_name}${RST}"
    if [[ -n "$git_branch" ]]; then
        seg_model+=" ${FG_MAGENTA}⎇ ${git_branch}${RST}"
    fi

    # 2. Last message tokens: input (context incl. cache) / output
    local seg_tokens
    seg_tokens="${FG_BLUE}↓$(format_tokens "$ctx_tokens")${RST}${SEP_LIGHT}${FG_PURPLE}↑$(format_tokens "$out_tokens")${RST}"

    # 3. Window (5h) progress bar + time
    local window_time_str window_abs_str seg_window
    window_time_str=$(format_time_remaining "$window_remaining")
    window_abs_str=$(format_absolute_time "$window_reset_ts")
    seg_window="${FG_GRAY}5h:${RST}$(render_progress_bar "$window_pct" 8)"
    if [[ "$window_active" == "true" ]]; then
        seg_window+=" ${FG_GRAY}(${window_time_str}→${window_abs_str})${RST}"
    else
        seg_window+=" ${DIM}(inactive)${RST}"
    fi

    # 4. Weekly percentage + time
    local weekly_pct_color seg_wk
    weekly_pct_color=$(get_pct_color "$weekly_pct")
    seg_wk="${FG_GRAY}wk:${RST}${weekly_pct_color}${weekly_pct}%${RST}"
    if [[ "$weekly_active" == "true" ]]; then
        local weekly_time_str weekly_abs_str
        weekly_time_str=$(format_time_remaining "$weekly_remaining")
        weekly_abs_str=$(format_absolute_time "$weekly_reset_ts")
        seg_wk+=" ${FG_GRAY}(${weekly_time_str}→${weekly_abs_str})${RST}"
    fi

    # 5. Context window usage
    local ctx_color seg_ctx
    ctx_color=$(get_pct_color "$context_pct_int")
    seg_ctx="${FG_GRAY}ctx:${RST}${ctx_color}${context_pct_int}%${RST}"
    # Since Claude Code 2.1.336 used_percentage counts against the auto-compact
    # window (e.g. 400k on 1M models), not context_window_size. Show that window,
    # then usage of the model's full window: ctx:29%/400k · 11%/1M.
    if [[ "$context_size" =~ ^[0-9]+$ ]] && (( context_size > 0 && ctx_tokens > 0 && context_pct_int > 0 )); then
        local compact_window full_pct
        compact_window=$(derive_compact_window "$ctx_tokens" "$context_pct_int" "$context_size")
        seg_ctx+="${ctx_color}/$(format_window_size "$compact_window")${RST}"
        if (( compact_window < context_size )); then
            full_pct=$(( ctx_tokens * 100 / context_size ))
            seg_ctx+=" ${FG_GRAY}· ${full_pct}%/$(format_window_size "$context_size")${RST}"
        fi
    fi

    # 6. Effort level
    local effort_short effort_color seg_effort
    case "$effort_level" in
        "low")    effort_short="L";  effort_color="$FG_GRAY" ;;
        "medium") effort_short="M";  effort_color="$FG_BLUE" ;;
        "high")   effort_short="H";  effort_color="$FG_ORANGE" ;;
        "max")    effort_short="⚡"; effort_color="$FG_RED" ;;
        *)        effort_short="?";  effort_color="$FG_GRAY" ;;
    esac
    seg_effort="${effort_color}${effort_short}${RST}"

    # 7. Session cost (cumulative for the session, from Claude Code)
    local seg_cost=""
    if [[ "$cost_cents" =~ ^[0-9]+$ ]]; then
        seg_cost="${FG_GRAY}\$$(( cost_cents / 100 )).$(printf '%02d' $(( cost_cents % 100 )))${RST}"
    fi

    # ========================================================================
    # Layout: single line, or stacked onto multiple lines when too wide
    # ========================================================================
    # COLUMNS is exported by Claude Code (v2.1.153+). When absent/zero we treat the
    # width as unbounded so everything renders on one line. When the joined line is
    # wider than the window, segments are greedily packed onto multiple lines.
    local segs=("$seg_model" "$seg_tokens" "$seg_window" "$seg_wk" "$seg_ctx" "$seg_effort")
    [[ -n "$seg_cost" ]] && segs+=("$seg_cost")

    local term_width="${COLUMNS:-0}"
    [[ "$term_width" =~ ^[0-9]+$ ]] || term_width=0
    (( term_width <= 0 )) && term_width=9999
    # Small safety margin: visible_width is exact only in a UTF-8 locale, so wrap a
    # touch early rather than overflow.
    local budget=$(( term_width - 2 ))

    # Stacking can be disabled (CLAUDE_STATUSLINE_STACK=0) to force a single line.
    local allow_stack=1
    [[ "${CLAUDE_STATUSLINE_STACK:-1}" == "0" ]] && allow_stack=0

    # Width of the " │ " separator placed between adjacent segments.
    local sep_w
    sep_w=$(visible_width " ${SEP} ")

    # Total width if everything sits on one line.
    local total=0 s
    for s in "${segs[@]}"; do
        total=$(( total + $(visible_width "$s") ))
    done
    total=$(( total + sep_w * (${#segs[@]} - 1) ))

    if (( total > budget && allow_stack )); then
        # Greedy pack: fill each line with as many segments as fit, then wrap.
        local line="" line_w=0 sw
        for s in "${segs[@]}"; do
            sw=$(visible_width "$s")
            if [[ -z "$line" ]]; then
                line="$s"; line_w=$sw
            elif (( line_w + sep_w + sw > budget )); then
                printf '%b\n' "$line"
                line="$s"; line_w=$sw
            else
                line+=" ${SEP} ${s}"; line_w=$(( line_w + sep_w + sw ))
            fi
        done
        [[ -n "$line" ]] && printf '%b\n' "$line"
    else
        local out="${segs[0]}"
        local i
        for ((i=1; i<${#segs[@]}; i++)); do
            out+=" ${SEP} ${segs[i]}"
        done
        printf '%b\n' "$out"
    fi
}

# Run main
main
