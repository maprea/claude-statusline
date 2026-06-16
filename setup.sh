#!/usr/bin/env bash
#
# Claude Code Status Line - Installation Script
# ==============================================
# Installs the status line scripts and configures Claude Code.
#
# Usage:
#   ./setup.sh                              # Full install into ~/.claude
#   ./setup.sh --config-dir <path>          # Install into a custom config dir
#   ./setup.sh --refresh-interval <seconds> # Set native refresh interval
#   ./setup.sh --no-stack                   # Don't wrap segments onto multiple lines
#   ./setup.sh --model-color <0-255>        # 256-color index for the model name
#   ./setup.sh --uninstall                  # Remove everything

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults — overridable via flags. Derived paths are (re)computed in resolve_paths()
# after argument parsing, since --config-dir changes them.
CONFIG_DIR="${HOME}/.claude"
REFRESH_INTERVAL=5
# When the status line is wider than the terminal, segments stack onto multiple
# lines. Set STACK=off to force a single line instead. MODEL_COLOR is the 256-color
# index used for the model name (default 80 = cyan). See statusline_display.sh.
STACK="on"
MODEL_COLOR=80
INSTALL_DIR=""
CLAUDE_DIR=""
SETTINGS_FILE=""

# Compute install paths from CONFIG_DIR. Called after arg parsing.
resolve_paths() {
    # Expand a leading ~ if the path was passed literally (e.g. quoted).
    case "$CONFIG_DIR" in
        "~") CONFIG_DIR="${HOME}" ;;
        "~/"*) CONFIG_DIR="${HOME}/${CONFIG_DIR#\~/}" ;;
    esac

    INSTALL_DIR="${CONFIG_DIR}/statusline"
    CLAUDE_DIR="${CONFIG_DIR}"
    SETTINGS_FILE="${CLAUDE_DIR}/settings.json"
}

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ============================================================================
# Helper Functions
# ============================================================================

info() {
    echo -e "${BLUE}[INFO]${NC} $*"
}

success() {
    echo -e "${GREEN}[OK]${NC} $*"
}

warn() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

check_dependencies() {
    local missing=()

    if ! command -v jq &>/dev/null; then
        missing+=("jq")
    fi

    if (( ${#missing[@]} > 0 )); then
        error "Missing dependencies: ${missing[*]}"
        echo ""
        echo "Please install them:"
        if [[ "$OSTYPE" == "darwin"* ]]; then
            echo "  brew install ${missing[*]}"
        else
            echo "  sudo apt-get install ${missing[*]}"
            echo "  # or"
            echo "  sudo yum install ${missing[*]}"
        fi
        return 1
    fi

    success "All dependencies found"
    return 0
}

# ============================================================================
# Installation
# ============================================================================

install_files() {
    info "Creating installation directory: $INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"

    info "Copying scripts..."

    cp "${SCRIPT_DIR}/statusline_display.sh" "$INSTALL_DIR/"
    cp "${SCRIPT_DIR}/statusline.sh" "$INSTALL_DIR/"

    chmod +x "${INSTALL_DIR}"/*.sh

    # Clean up legacy files from previous versions
    rm -f "${INSTALL_DIR}/calc_daemon.sh"
    rm -f "${INSTALL_DIR}/claude_usage_calc.py"
    rm -f "${CLAUDE_DIR}/usage_cache.json"
    rm -f "${CLAUDE_DIR}/.usage_calc.lock"
    rm -f "${CLAUDE_DIR}/.calc_daemon.pid"
    rm -f "${CLAUDE_DIR}/calc_daemon.log"

    success "Scripts installed to $INSTALL_DIR"
}

configure_claude() {
    info "Configuring Claude Code settings..."

    # Create settings directory if it doesn't exist
    mkdir -p "$CLAUDE_DIR"

    # Build the statusLine command. Responsive-layout settings are passed to the
    # display script via an env var prefix, each added only when it differs from the
    # default so default installs stay clean. The vars propagate through
    # statusline.sh to the display script (child processes inherit the environment).
    local cmd="${INSTALL_DIR}/statusline.sh"
    local env_prefix=()
    [[ "$STACK" == "off" ]] && env_prefix+=("CLAUDE_STATUSLINE_STACK=0")
    [[ "$MODEL_COLOR" != "80" ]] && env_prefix+=("CLAUDE_STATUSLINE_MODEL_COLOR=${MODEL_COLOR}")
    if (( ${#env_prefix[@]} > 0 )); then
        cmd="${env_prefix[*]} ${cmd}"
    fi

    # Create or update settings.json
    if [[ -f "$SETTINGS_FILE" ]]; then
        # Backup existing settings
        cp "$SETTINGS_FILE" "${SETTINGS_FILE}.backup"
        info "Backed up existing settings to ${SETTINGS_FILE}.backup"

        # Check if statusLine is already configured
        if jq -e '.statusLine' "$SETTINGS_FILE" &>/dev/null; then
            warn "statusLine is already configured in settings.json"
            echo ""
            echo "Current configuration:"
            jq '.statusLine' "$SETTINGS_FILE"
            echo ""
            read -p "Do you want to replace it? [y/N] " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                info "Keeping existing statusLine configuration"
                return 0
            fi
        fi

        # Update settings with statusLine
        local temp_file
        temp_file=$(mktemp)
        if [[ "$REFRESH_INTERVAL" -gt 0 ]]; then
            jq --arg cmd "${cmd}" \
               --argjson ri "$REFRESH_INTERVAL" \
               '.statusLine = {"type": "command", "command": $cmd, "refreshInterval": $ri}' \
               "$SETTINGS_FILE" > "$temp_file"
        else
            jq --arg cmd "${cmd}" \
               '.statusLine = {"type": "command", "command": $cmd}' \
               "$SETTINGS_FILE" > "$temp_file"
        fi
        mv "$temp_file" "$SETTINGS_FILE"
    else
        # Create new settings file
        if [[ "$REFRESH_INTERVAL" -gt 0 ]]; then
            cat > "$SETTINGS_FILE" << EOF
{
  "statusLine": {
    "type": "command",
    "command": "${cmd}",
    "refreshInterval": ${REFRESH_INTERVAL}
  }
}
EOF
        else
            cat > "$SETTINGS_FILE" << EOF
{
  "statusLine": {
    "type": "command",
    "command": "${cmd}"
  }
}
EOF
        fi
    fi

    success "Claude Code settings updated"
}

# ============================================================================
# Uninstallation
# ============================================================================

uninstall() {
    warn "Uninstalling Claude Code Status Line..."

    # Remove legacy daemon services if they exist
    local plist_file="${HOME}/Library/LaunchAgents/com.claude.usage-calc.plist"
    if [[ -f "$plist_file" ]]; then
        launchctl unload "$plist_file" 2>/dev/null || true
        rm -f "$plist_file"
        info "Removed launchd service"
    fi

    if systemctl --user is-active claude-usage-calc.timer &>/dev/null 2>&1; then
        systemctl --user stop claude-usage-calc.timer
        systemctl --user disable claude-usage-calc.timer
        rm -f "${HOME}/.config/systemd/user/claude-usage-calc.service"
        rm -f "${HOME}/.config/systemd/user/claude-usage-calc.timer"
        systemctl --user daemon-reload
        info "Removed systemd service"
    fi

    # Remove installation directory
    if [[ -d "$INSTALL_DIR" ]]; then
        rm -rf "$INSTALL_DIR"
        info "Removed $INSTALL_DIR"
    fi

    # Remove legacy cache files
    rm -f "${CLAUDE_DIR}/usage_cache.json"
    rm -f "${CLAUDE_DIR}/.usage_calc.lock"
    rm -f "${CLAUDE_DIR}/.calc_daemon.pid"
    rm -f "${CLAUDE_DIR}/calc_daemon.log"

    warn "Note: statusLine configuration in ${SETTINGS_FILE} was not removed"
    warn "Edit the file manually to remove the statusLine section if desired"

    success "Uninstallation complete"
}

# ============================================================================
# Main
# ============================================================================

show_help() {
    cat << EOF
Claude Code Status Line - Setup Script

Usage: $0 [OPTIONS]

Options:
  --help, -h                  Show this help message
  --config-dir <path>         Claude config directory to install into
                              (default: ~/.claude). Honored by --uninstall too.
  --refresh-interval <secs>   Re-run the status line every N seconds for live
                              updates (default: 5). Use 0 or "none" for
                              event-driven updates only.
  --no-stack                  Don't wrap segments onto multiple lines when the
                              window is too narrow (keep a single line; default: stack).
  --model-color <0-255>       256-color index for the model name (default: 80, cyan).
  --uninstall                 Remove all installed files and services

Installation steps:
  1. Check dependencies (jq)
  2. Copy scripts to <config-dir>/statusline/
  3. Configure Claude Code settings.json

After installation:
  - Restart Claude Code to see the status line

EOF
}

main() {
    local do_uninstall="no"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)
                show_help
                exit 0
                ;;
            --uninstall)
                do_uninstall="yes"
                shift
                ;;
            --config-dir)
                CONFIG_DIR="${2:?--config-dir requires a path}"
                shift 2
                ;;
            --config-dir=*)
                CONFIG_DIR="${1#*=}"
                shift
                ;;
            --refresh-interval)
                REFRESH_INTERVAL="${2:?--refresh-interval requires a value}"
                shift 2
                ;;
            --refresh-interval=*)
                REFRESH_INTERVAL="${1#*=}"
                shift
                ;;
            --stack)
                STACK="on"
                shift
                ;;
            --no-stack)
                STACK="off"
                shift
                ;;
            --model-color)
                MODEL_COLOR="${2:?--model-color requires a value}"
                shift 2
                ;;
            --model-color=*)
                MODEL_COLOR="${1#*=}"
                shift
                ;;
            *)
                error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Normalize refresh interval: "none" -> 0, validate it's a non-negative integer.
    [[ "$REFRESH_INTERVAL" == "none" ]] && REFRESH_INTERVAL=0
    if ! [[ "$REFRESH_INTERVAL" =~ ^[0-9]+$ ]]; then
        error "Invalid --refresh-interval: '$REFRESH_INTERVAL' (expected a non-negative integer or 'none')"
        exit 1
    fi

    # Validate model color: a 256-color index (0–255).
    if ! [[ "$MODEL_COLOR" =~ ^[0-9]+$ ]] || (( MODEL_COLOR > 255 )); then
        error "Invalid --model-color: '$MODEL_COLOR' (expected an integer 0–255)"
        exit 1
    fi

    # Resolve install paths from CONFIG_DIR now that flags are parsed.
    resolve_paths

    if [[ "$do_uninstall" == "yes" ]]; then
        uninstall
        exit 0
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════╗"
    echo "║         Claude Code Status Line - Installation                   ║"
    echo "╚══════════════════════════════════════════════════════════════════╝"
    echo ""

    # Check dependencies
    if ! check_dependencies; then
        exit 1
    fi

    # Install files
    install_files

    # Configure Claude Code
    configure_claude

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════╗"
    echo "║                     Installation Complete!                       ║"
    echo "╚══════════════════════════════════════════════════════════════════╝"
    echo ""
    success "Status line installed successfully!"
    echo ""
    info "Installed to: ${INSTALL_DIR}"
    if [[ "$REFRESH_INTERVAL" -gt 0 ]]; then
        info "Live refresh: every ${REFRESH_INTERVAL}s (refreshInterval in settings.json)"
    else
        info "Live refresh: disabled (event-driven updates only)"
    fi
    info "Narrow window: $([[ "$STACK" == "on" ]] && echo "segments stack onto multiple lines" || echo "single line (no stacking)")"
    info "Model name color: 256-color index ${MODEL_COLOR}"
    echo ""
    info "Restart Claude Code to see the status line"
    echo ""
}

main "$@"
