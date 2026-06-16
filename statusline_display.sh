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
    # Build output line
    # ========================================================================
    
    local output=""
    
    # 1. Model + Project + git branch (cwd extracted above)
    # Keep the full cwd path to detect the git branch, then reduce to the folder name.
    local cwd_path="$cwd_name"
    if [[ -z "$cwd_path" || "$cwd_path" == "null" ]]; then
        cwd_path="$PWD"
    fi
    cwd_name="${cwd_path##*/}"

    # Detect the git branch for the working directory. A single git call handles
    # subdirs, worktrees, and detached HEAD (returns "HEAD" -> fall back to short
    # SHA). Outside a repo / git missing -> empty -> the segment is omitted.
    local git_branch=""
    git_branch=$(git -C "$cwd_path" rev-parse --abbrev-ref HEAD 2>/dev/null) || true
    if [[ "$git_branch" == "HEAD" ]]; then
        git_branch=$(git -C "$cwd_path" rev-parse --short HEAD 2>/dev/null) || true
    fi
    # Truncate overly long branch names. The limit is set at install time via the
    # CLAUDE_STATUSLINE_BRANCH_MAX_LEN env var (see setup.sh --branch-max-len);
    # defaults to 8 when unset, 0 disables truncation. Guard against a bad value.
    local branch_max_len="${CLAUDE_STATUSLINE_BRANCH_MAX_LEN:-8}"
    [[ "$branch_max_len" =~ ^[0-9]+$ ]] || branch_max_len=8
    if (( branch_max_len > 0 && ${#git_branch} > branch_max_len )); then
        git_branch="${git_branch:0:branch_max_len-1}…"
    fi

    output+="${FG_CYAN}${BOLD}[${model_display}]${RST}"
    output+=" ${FG_GRAY}📁 ${cwd_name}${RST}"
    if [[ -n "$git_branch" ]]; then
        output+=" ${FG_MAGENTA}⎇ ${git_branch}${RST}"
    fi
    output+=" ${SEP} "

    # 2. Session tokens (input/output/total)
    local session_in_fmt session_out_fmt session_tot_fmt
    session_in_fmt=$(format_tokens "$session_input")
    session_out_fmt=$(format_tokens "$session_output")
    session_tot_fmt=$(format_tokens "$session_total")
    
    output+="${FG_BLUE}↓${session_in_fmt}${RST}"
    output+="${SEP_LIGHT}"
    output+="${FG_PURPLE}↑${session_out_fmt}${RST}"
    output+="${SEP_LIGHT}"
    output+="${FG_WHITE}Σ${session_tot_fmt}${RST}"
    output+=" ${SEP} "
    
    # 3. Window progress bar + time
    output+="${FG_GRAY}5h:${RST}"
    output+=$(render_progress_bar "$window_pct" 8)
    
    # Window time remaining
    local window_time_str
    window_time_str=$(format_time_remaining "$window_remaining")
    local window_abs_str
    window_abs_str=$(format_absolute_time "$window_reset_ts")
    
    if [[ "$window_active" == "true" ]]; then
        output+=" ${FG_GRAY}(${window_time_str}→${window_abs_str})${RST}"
    else
        output+=" ${DIM}(inactive)${RST}"
    fi
    output+=" ${SEP} "
    
    # 4. Weekly percentage + time
    local weekly_pct_color
    weekly_pct_color=$(get_pct_color "$weekly_pct")
    output+="${FG_GRAY}wk:${RST}${weekly_pct_color}${weekly_pct}%${RST}"

    if [[ "$weekly_active" == "true" ]]; then
        local weekly_time_str
        weekly_time_str=$(format_time_remaining "$weekly_remaining")
        local weekly_abs_str
        weekly_abs_str=$(format_absolute_time "$weekly_reset_ts")
        output+=" ${FG_GRAY}(${weekly_time_str}→${weekly_abs_str})${RST}"
    fi
    output+=" ${SEP} "

    # 5. Context window usage
    local ctx_color
    ctx_color=$(get_pct_color "$context_pct_int")
    output+="${FG_GRAY}ctx:${RST}${ctx_color}${context_pct_int}%${RST}"
    output+=" ${SEP} "

    # 6. Effort level
    local effort_short effort_color
    case "$effort_level" in
        "low")    effort_short="L";  effort_color="$FG_GRAY" ;;
        "medium") effort_short="M";  effort_color="$FG_BLUE" ;;
        "high")   effort_short="H";  effort_color="$FG_ORANGE" ;;
        "max")    effort_short="⚡"; effort_color="$FG_RED" ;;
        *)        effort_short="?";  effort_color="$FG_GRAY" ;;
    esac
    output+="${effort_color}${effort_short}${RST}"

    # Print the line
    printf '%b\n' "$output"
}

# Run main
main
