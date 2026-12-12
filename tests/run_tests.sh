#!/usr/bin/env bash
#
# Status line regression tests
# ============================
# Runs statusline.sh in a throwaway directory (so the real ~/.claude cache is
# never touched) against hand-built stdin payloads, and asserts on the rendered
# line with ANSI codes stripped.
#
# Usage: tests/run_tests.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

cp "${REPO_DIR}/statusline.sh" "${REPO_DIR}/statusline_display.sh" "$WORK_DIR/"

NOW=$(date +%s)
PASS=0
FAIL=0

# Render a payload and strip color codes so assertions read cleanly.
render() {
    COLUMNS=200 bash "${WORK_DIR}/statusline.sh" <<<"$1" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'
}

set_cache() {
    if [[ -z "$1" ]]; then
        rm -f "${WORK_DIR}/.last_metrics.json"
    else
        echo "$1" > "${WORK_DIR}/.last_metrics.json"
    fi
}

check() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  ok   — ${name}"
        PASS=$(( PASS + 1 ))
    else
        echo "  FAIL — ${name}"
        echo "         expected to contain: ${needle}"
        echo "         got: ${haystack}"
        FAIL=$(( FAIL + 1 ))
    fi
}

# Build a stdin payload with the given 5h/weekly percentages and reset offsets
# (seconds relative to now; negative = already reset).
payload() {
    jq -n -c --argjson now "$NOW" \
        --argjson wpct "$1" --argjson woff "$2" \
        --argjson kpct "$3" --argjson koff "$4" '
        {
            model: { id: "claude-opus-5", display_name: "Opus" },
            cwd: "/tmp",
            context_window: { total_input_tokens: 0, total_output_tokens: 0, used_percentage: 10 },
            rate_limits: {
                five_hour:  { used_percentage: $wpct, resets_at: ($now + $woff) },
                seven_day:  { used_percentage: $kpct, resets_at: ($now + $koff) }
            }
        }'
}

cache_doc() {
    jq -n -c --argjson now "$NOW" \
        --argjson wpct "$1" --argjson woff "$2" \
        --argjson kpct "$3" --argjson koff "$4" '
        {
            rate_limits: {
                five_hour: { used_percentage: $wpct, resets_at: ($now + $woff) },
                seven_day: { used_percentage: $kpct, resets_at: ($now + $koff) }
            },
            effort_level: "high"
        }'
}

echo "Expired rate limits are dropped, not rendered (no cache to fall back on):"
set_cache ""
out=$(render "$(payload 65 -7200 54 -7800)")
check "5h window reads 0% and inactive" "$out" "5h:░░░░░░░░   0% (inactive)"
check "weekly reads 0% with no reset time" "$out" "wk:0%"
check "expired blocks are not written to the cache" "$(cat "${WORK_DIR}/.last_metrics.json")" '"rate_limits":{}'

echo "A session idle past its reset falls back to another session's fresh cache:"
set_cache "$(cache_doc 2 9000 24 300000)"
out=$(render "$(payload 65 -7200 54 -7800)")
check "5h window shows the cached current usage" "$out" "5h:░░░░░░░░   2%"
check "weekly shows the cached current usage" "$out" "wk:24%"
check "stale stdin does not clobber the fresh cache" "$(cat "${WORK_DIR}/.last_metrics.json")" '"used_percentage":2'

echo "Live data in stdin still wins over an older cache:"
set_cache "$(cache_doc 2 9000 24 300000)"
out=$(render "$(payload 40 18000 30 400000)")
check "5h window shows the stdin usage" "$out" "5h:▓▓▓░░░░░  40%"
check "weekly shows the stdin usage" "$out" "wk:30%"
check "cache is refreshed with the newer window" "$(cat "${WORK_DIR}/.last_metrics.json")" '"used_percentage":40'

echo "Before the first API response, cached metrics fill in:"
set_cache "$(cache_doc 2 9000 24 300000)"
out=$(render '{"model":{"display_name":"Opus"},"cwd":"/tmp"}')
check "5h window comes from the cache" "$out" "5h:░░░░░░░░   2%"
check "weekly comes from the cache" "$out" "wk:24%"
check "effort level comes from the cache" "$out" "H"

# ctx payload: tokens in context, used_percentage (vs the auto-compact window)
# and the model's full context_window_size.
ctx_payload() {
    jq -n -c --argjson t "$1" --argjson p "$2" --argjson s "$3" '
        { model: { display_name: "Opus" },
          context_window: { total_input_tokens: $t, used_percentage: $p, context_window_size: $s } }'
}

echo "Context segment shows compaction progress and full-window usage:"
set_cache ""
out=$(render "$(ctx_payload 116795 29 1000000)")
check "auto-compact window is derived and shown with full-window usage" "$out" "ctx:29%/400k · 11%/1M"
out=$(render "$(ctx_payload 366443 92 1000000)")
check "near compaction" "$out" "ctx:92%/400k · 36%/1M"
out=$(render "$(ctx_payload 75275 19 1000000)")
check "low usage still snaps to the right window" "$out" "ctx:19%/400k · 7%/1M"
out=$(render "$(ctx_payload 300000 30 1000000)")
check "auto-compact window equal to the full window shows once" "$out" "ctx:30%/1M "
out=$(render "$(ctx_payload 150000 75 200000)")
check "200k model without a separate compact window" "$out" "ctx:75%/200k "
out=$(render "$(ctx_payload 0 0 1000000)")
check "no usage yet shows the bare percentage" "$out" "ctx:0% "
out=$(render '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":12}}')
check "missing token counts show the bare percentage" "$out" "ctx:12% "

echo "Effort level is read from effort.level:"
set_cache ""
out=$(render '{"model":{"display_name":"Opus"},"effort":{"level":"high"}}')
check "effort.level high renders H" "$out" "│ H"
check "effort.level is cached" "$(cat "${WORK_DIR}/.last_metrics.json")" '"effort_level":"high"'

echo "A corrupted cache (e.g. torn concurrent write) is ignored and repaired:"
printf '%s\n%s\n' '{"rate_limits":{},"effort_level":null}' 'centage":34,"resets_at":1}},"effort_level":null}' \
    > "${WORK_DIR}/.last_metrics.json"
out=$(render "$(payload 40 18000 30 400000)")
check "stdin rate limits still render" "$out" "5h:▓▓▓░░░░░  40%"
check "cache is rewritten as valid JSON" "$(jq -c . "${WORK_DIR}/.last_metrics.json" 2>&1)" '"used_percentage":40'

echo "Last message tokens follow the model; session cost is the last segment:"
set_cache ""
out=$(render '{"model":{"display_name":"Opus"},"effort":{"level":"high"},"cost":{"total_cost_usd":49.0757232},"context_window":{"total_input_tokens":353663,"total_output_tokens":71}}')
check "cost rounds to cents after the effort level" "$out" "│ H │ \$49.08"
check "last message input and output follow the model" "$out" "│ ↓353.6K·↑71 │ 5h:"
check "no total (Σ) is shown" "$( [[ "$out" == *"Σ"* ]] && echo shown || echo absent)" "absent"
out=$(render '{"model":{"display_name":"Opus"},"effort":{"level":"high"},"cost":{"total_cost_usd":0.004}}')
check "sub-cent cost" "$out" "│ H │ \$0.00"
out=$(LC_ALL=en_DK.utf8 render '{"model":{"display_name":"Opus"},"effort":{"level":"high"},"cost":{"total_cost_usd":1.7227458}}')
check "comma-decimal locale still renders" "$out" "│ H │ \$1.72"
out=$(render '{"model":{"display_name":"Opus"},"effort":{"level":"high"}}')
check "no cost data: line ends with the effort level" "$out" "│ H"
check "no cost data: no empty cost segment" "$( [[ "$out" == *'$'* ]] && echo shown || echo absent)" "absent"

echo "Degenerate input does not break the render:"
set_cache ""
out=$(render '{}')
check "empty object still renders a line" "$out" "5h:"
out=$(render 'not json')
check "malformed input still renders a line" "$out" "5h:"

echo
echo "${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
