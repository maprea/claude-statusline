#!/usr/bin/env bash
#
# Claude Code Status Line (Main Entry Point)
# ==========================================
# Reads stdin JSON from Claude Code and pipes it to the display script.
#
# Configuration in ~/.claude/settings.json:
# {
#   "statusLine": {
#     "type": "command",
#     "command": "~/.claude/statusline/statusline.sh"
#   }
# }

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DISPLAY_SCRIPT="${SCRIPT_DIR}/statusline_display.sh"
# Cache lives alongside the installed scripts, so it follows whatever config
# directory the status line was installed into (see setup.sh --config-dir).
CACHE_FILE="${SCRIPT_DIR}/.last_metrics.json"

main() {
    local stdin_json
    stdin_json=$(cat)

    # Rate-limit blocks are only meaningful until their `resets_at`. Claude Code
    # keeps handing an idle session the snapshot from its last API response, so a
    # session that sat unused past a reset would otherwise keep rendering the
    # percentages of a window that no longer exists (and overwrite the shared
    # cache with them). Everything below therefore merges stdin with the cache
    # per block, keeping only blocks that have not reset yet and preferring the
    # one with the later `resets_at`.
    local now_ts cached
    now_ts=$(date +%s)
    cached='{}'
    # An unparseable cache (e.g. torn by an older non-atomic write) is treated as
    # empty; otherwise the merge below would fail on every render and the cache
    # would never be rewritten.
    if [[ -f "$CACHE_FILE" ]]; then
        cached=$(jq -c . "$CACHE_FILE" 2>/dev/null) || cached='{}'
    fi

    # One jq pass emits two compact lines: the merged stdin JSON for the display,
    # then the trimmed cache document to persist.
    local merged
    merged=$(jq -s -c --argjson now "$now_ts" '
        def fresh: if (type == "object") and ((.resets_at // 0) > $now) then . else null end;
        def newest(a; b):
            (a | fresh) as $x | (b | fresh) as $y |
            if $x == null then $y
            elif $y == null then $x
            elif $x.resets_at >= $y.resets_at then $x
            else $y end;
        .[0] as $in | .[1] as $cache |
        ($in.rate_limits // {}) as $ir | ($cache.rate_limits // {}) as $cr |
        ({ five_hour: newest($ir.five_hour; $cr.five_hour),
           seven_day: newest($ir.seven_day; $cr.seven_day) }
         | with_entries(select(.value != null))) as $rl |
        # Current Claude Code sends `effort.level`; older versions sent `effort_level`.
        ((if ($in.effort | type) == "object" then $in.effort.level else null end)
            // $in.effort_level // $cache.effort_level // null) as $effort |
        ($in | .rate_limits = $rl | .effort_level = $effort),
        { rate_limits: $rl, effort_level: $effort }
    ' <(echo "$stdin_json") <(echo "$cached") 2>/dev/null) || merged=""

    if [[ -n "$merged" ]]; then
        stdin_json=$(head -n 1 <<<"$merged")
        # Several sessions render concurrently; write-then-rename so a reader or a
        # racing writer never sees a half-overwritten file.
        local tmp="${CACHE_FILE}.$$"
        if tail -n 1 <<<"$merged" > "$tmp" 2>/dev/null; then
            mv -f "$tmp" "$CACHE_FILE" 2>/dev/null || rm -f "$tmp"
        else
            rm -f "$tmp"
        fi
    fi

    if [[ -f "$DISPLAY_SCRIPT" ]]; then
        echo "$stdin_json" | bash "$DISPLAY_SCRIPT"
    else
        local model
        model=$(echo "$stdin_json" | jq -r '.model.display_name // .model.id // "?"' 2>/dev/null || echo "?")
        echo "$model"
    fi
}

main
