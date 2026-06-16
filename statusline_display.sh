#!/usr/bin/env bash
#
# Claude Code Status Line Display
# ================================
# Reads Claude Code stdin JSON to render status bar.
#
# Features:
# - Current model
# - Project folder + git branch
# - Session tokens (input/output/total)
# - 5hr window progress bar + percentage + time to reset
# - Weekly quota percentage + time to reset
# - Context window usage percentage
# - Effort level (L/M/H/⚡)
# - Responsive: adapts to $COLUMNS — truncates the branch (max->min), then hides
#   the 5h bar, then stacks segments onto multiple lines as the window narrows.
#   Tunable via CLAUDE_STATUSLINE_BRANCH_MAX_LEN / _MIN_LEN / _HIDE_BAR / _STACK.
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
    if [[ -z "$n" || "$n" == "null" ]]; then
        echo "0"
        return
    fi

    if (( n >= 1000000 )); then
        printf "%d.%dM" $(( n / 1000000 )) $(( (n % 1000000) / 100000 ))
    elif (( n >= 1000 )); then
        printf "%d.%dK" $(( n / 1000 )) $(( (n % 1000) / 100 ))
    else
        echo "$n"
    fi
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

# Truncate a branch name to `len` display chars, appending "…" (which replaces the
# last kept char, matching the original behavior). len<=0 or a short-enough name
# returns the name unchanged.
truncate_branch() {
    local name="$1" len="$2"
    if (( len > 0 && ${#name} > len )); then
        printf '%s…' "${name:0:len-1}"
    else
        printf '%s' "$name"
    fi
}

# The three helpers below read the current render's state (model_display, cwd_name,
# git_branch_full, window_*, the seg_* segments, sep_w) from the calling scope via
# bash dynamic scoping — they're only ever called from within main()'s fit cascade.
# Keeping them as functions lets the cascade rebuild the two width-sensitive
# segments and re-measure cheaply as it shrinks the branch / hides the bar.

# Segment 0: model + project folder + git branch, with the branch truncated to len.
build_seg0() {
    local len="$1" out
    out="${FG_CYAN}${BOLD}[${model_display}]${RST}"
    out+=" ${FG_GRAY}📁 ${cwd_name}${RST}"
    if [[ -n "$git_branch_full" ]]; then
        out+=" ${FG_MAGENTA}⎇ $(truncate_branch "$git_branch_full" "$len")${RST}"
    fi
    printf '%s' "$out"
}

# Segment 2: the 5h window. With show_bar=1 it includes the ▓░ progress bar; with
# show_bar=0 only the colored "NN%" text remains (matching the wk: segment's style).
# Either way the time-to-reset suffix is appended.
build_seg2() {
    local show_bar="$1" out
    out="${FG_GRAY}5h:${RST}"
    if (( show_bar )); then
        out+=$(render_progress_bar "$window_pct" 8)
    else
        local pc
        pc=$(get_pct_color "$window_pct")
        out+=$(printf "${pc}%d%%${RST}" "$window_pct")
    fi
    if [[ "$window_active" == "true" ]]; then
        out+=" ${FG_GRAY}(${window_time_str}→${window_abs_str})${RST}"
    else
        out+=" ${DIM}(inactive)${RST}"
    fi
    printf '%s' "$out"
}

# Total visible width of the six segments joined by " │ " separators.
measure_total() {
    local sum=0 s
    for s in "$seg0" "$seg_tokens" "$seg2" "$seg_wk" "$seg_ctx" "$seg_effort"; do
        sum=$(( sum + $(visible_width "$s") ))
    done
    echo $(( sum + sep_w * 5 ))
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
    local model_id model_name session_input session_output context_pct
    local window_pct window_reset_ts weekly_pct weekly_reset_ts effort_level cwd_name
    IFS=$'\x1f' read -r model_id model_name session_input session_output context_pct \
        window_pct window_reset_ts weekly_pct weekly_reset_ts effort_level cwd_name _ < <(
        echo "$stdin_json" | jq -r '
            [
                (.model.id // "unknown"),
                (.model.display_name // ""),
                (.context_window.total_input_tokens // 0),
                (.context_window.total_output_tokens // 0),
                (.context_window.used_percentage // 0),
                (.rate_limits.five_hour.used_percentage // ""),
                (.rate_limits.five_hour.resets_at // ""),
                (.rate_limits.seven_day.used_percentage // ""),
                (.rate_limits.seven_day.resets_at // ""),
                (.effort_level // ""),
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

    # Session tokens — normalize empties to 0
    local session_total
    [[ -z "$session_input" || "$session_input" == "null" ]] && session_input=0
    [[ -z "$session_output" || "$session_output" == "null" ]] && session_output=0
    session_total=$(( session_input + session_output ))

    # Context window usage
    [[ -z "$context_pct" || "$context_pct" == "null" ]] && context_pct=0

    # ========================================================================
    # Rate limits from Claude Code's stdin (authoritative server-side data)
    # ========================================================================

    local window_active

    # Get current time once for all calculations
    local now_ts
    now_ts=$(date +%s)

    # Calculate window time remaining
    local window_remaining=0
    if [[ -n "$window_reset_ts" && "$window_reset_ts" != "null" ]]; then
        window_remaining=$(( window_reset_ts - now_ts ))
        (( window_remaining < 0 )) && window_remaining=0
        window_active="true"
    else
        window_active="false"
    fi

    # Calculate weekly time remaining
    local weekly_remaining=0
    local weekly_active="false"
    if [[ -n "$weekly_reset_ts" && "$weekly_reset_ts" != "null" ]]; then
        weekly_remaining=$(( weekly_reset_ts - now_ts ))
        (( weekly_remaining < 0 )) && weekly_remaining=0
        weekly_active="true"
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
    # Each segment below maps to one "│"-delimited group in the rendered line.
    # seg0 (branch) and seg2 (5h) are width-sensitive and rebuilt by the fit
    # cascade further down; the rest are static.

    # Project folder + git branch (cwd extracted above).
    # Keep the full cwd path to detect the git branch, then reduce to the folder name.
    local cwd_path="$cwd_name"
    if [[ -z "$cwd_path" || "$cwd_path" == "null" ]]; then
        cwd_path="$PWD"
    fi
    cwd_name="${cwd_path##*/}"

    # Detect the git branch for the working directory. A single git call handles
    # subdirs, worktrees, and detached HEAD (returns "HEAD" -> fall back to short
    # SHA). Outside a repo / git missing -> empty -> the branch is omitted.
    local git_branch_full=""
    git_branch_full=$(git -C "$cwd_path" rev-parse --abbrev-ref HEAD 2>/dev/null) || true
    if [[ "$git_branch_full" == "HEAD" ]]; then
        git_branch_full=$(git -C "$cwd_path" rev-parse --short HEAD 2>/dev/null) || true
    fi

    # 2. Session tokens (input/output/total)
    local session_in_fmt session_out_fmt session_tot_fmt seg_tokens
    session_in_fmt=$(format_tokens "$session_input")
    session_out_fmt=$(format_tokens "$session_output")
    session_tot_fmt=$(format_tokens "$session_total")
    seg_tokens="${FG_BLUE}↓${session_in_fmt}${RST}${SEP_LIGHT}${FG_PURPLE}↑${session_out_fmt}${RST}${SEP_LIGHT}${FG_WHITE}Σ${session_tot_fmt}${RST}"

    # 3. Window (5h) — time strings precomputed here; the bar/no-bar variants are
    # assembled by build_seg2() during the cascade.
    local window_time_str window_abs_str
    window_time_str=$(format_time_remaining "$window_remaining")
    window_abs_str=$(format_absolute_time "$window_reset_ts")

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

    # ========================================================================
    # Responsive fit cascade
    # ========================================================================
    # COLUMNS is exported by Claude Code (v2.1.153+). When absent/zero we treat the
    # width as unbounded so the line renders as before (full branch, bar, one line).
    local term_width="${COLUMNS:-0}"
    [[ "$term_width" =~ ^[0-9]+$ ]] || term_width=0
    (( term_width <= 0 )) && term_width=9999
    # Small safety margin: visible_width is exact only in a UTF-8 locale, so wrap a
    # touch early rather than overflow.
    local MARGIN=2
    local budget=$(( term_width - MARGIN ))

    # Branch bounds. MAX is the cap at wide terminals (0 = unbounded, show full);
    # MIN is the floor the cascade shrinks toward. Configurable via env (see setup.sh).
    local branch_max_len="${CLAUDE_STATUSLINE_BRANCH_MAX_LEN:-0}"
    [[ "$branch_max_len" =~ ^[0-9]+$ ]] || branch_max_len=0
    local branch_min_len="${CLAUDE_STATUSLINE_BRANCH_MIN_LEN:-5}"
    [[ "$branch_min_len" =~ ^[0-9]+$ ]] || branch_min_len=5
    (( branch_max_len > 0 && branch_min_len > branch_max_len )) && branch_min_len=$branch_max_len

    # Degradation toggles (default on; set the env var to 0 to disable that step).
    local allow_hide_bar=1 allow_stack=1
    [[ "${CLAUDE_STATUSLINE_HIDE_BAR:-1}" == "0" ]] && allow_hide_bar=0
    [[ "${CLAUDE_STATUSLINE_STACK:-1}" == "0" ]] && allow_stack=0

    # Branch cap: the longest the branch may render — full name when unbounded,
    # else the configured max. The cascade starts here and shrinks toward min.
    local branch_cap
    if (( branch_max_len == 0 )); then
        branch_cap=${#git_branch_full}
    else
        branch_cap=$branch_max_len
    fi
    local branch_len=$branch_cap
    local show_bar=1

    # Width of the " │ " separator placed between adjacent segments.
    local sep_w
    sep_w=$(visible_width " ${SEP} ")

    local seg0 seg2 total
    seg0=$(build_seg0 "$branch_len")
    seg2=$(build_seg2 "$show_bar")
    total=$(measure_total)

    # Step 1: shrink the branch toward its minimum.
    while (( total > budget && branch_len > branch_min_len )); do
        branch_len=$(( branch_len - 1 ))
        seg0=$(build_seg0 "$branch_len")
        total=$(measure_total)
    done

    # Step 2: hide the 5h progress bar (keep the "5h:NN%" text).
    if (( total > budget && show_bar && allow_hide_bar )); then
        show_bar=0
        seg2=$(build_seg2 "$show_bar")
        total=$(measure_total)
    fi

    # Step 3: still too wide -> stack segments onto multiple lines (greedy pack),
    # otherwise emit the single joined line.
    if (( total > budget && allow_stack )); then
        # Step 1 shrank the branch to fit a single line; that no longer applies once
        # we stack. The branch sits on the first line, so re-expand it from the cap
        # down to the longest that still fits the line budget on its own (floored at
        # min) — otherwise it would stay needlessly truncated to min.
        branch_len=$branch_cap
        seg0=$(build_seg0 "$branch_len")
        while (( branch_len > branch_min_len && $(visible_width "$seg0") > budget )); do
            branch_len=$(( branch_len - 1 ))
            seg0=$(build_seg0 "$branch_len")
        done

        # Same story for the 5h bar: step 2 may have hidden it to fit one line, but
        # with stacking it can return whenever the 5h segment fits a line on its own.
        # The bar is fixed-width, so it's all-or-nothing. Skip when hiding is disabled
        # (allow_hide_bar==0) — there the bar was never hidden in the first place.
        if (( allow_hide_bar )); then
            seg2=$(build_seg2 1)
            (( $(visible_width "$seg2") > budget )) && seg2=$(build_seg2 0)
        fi

        local segs=("$seg0" "$seg_tokens" "$seg2" "$seg_wk" "$seg_ctx" "$seg_effort")
        local line="" line_w=0 s sw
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
        printf '%b\n' "${seg0} ${SEP} ${seg_tokens} ${SEP} ${seg2} ${SEP} ${seg_wk} ${SEP} ${seg_ctx} ${SEP} ${seg_effort}"
    fi
}

# Run main
main
