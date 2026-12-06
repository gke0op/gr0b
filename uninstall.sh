#!/bin/bash
# gr0b — uninstall.sh
# Removes all gr0b services, binaries, and agent wiring.
# Preserves ~/.gr0b/ data by default; use --purge to delete it.
#
# Usage:
#   bash uninstall.sh           # remove services, binaries, strip agent wiring, keep data
#   bash uninstall.sh --purge   # also delete ~/.gr0b/ vault

set -euo pipefail

VAULT="$HOME/.gr0b"
LOCAL_BIN="$HOME/.local/bin"
VAULT_BIN="$VAULT/bin"
PURGE=0
OS="$(uname -s)"

# ── Colour output ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

ok()   { echo -e "${GREEN}  ✓${RESET}  $1"; }
warn() { echo -e "${YELLOW}  ⚠${RESET}  $1"; }
skip() { echo -e "  –  $1"; }
step() { echo -e "\n${CYAN}${BOLD}▸ $1${RESET}"; }

# ── Parse flags ───────────────────────────────────────────────────────────────
for arg in "$@"; do
    case "$arg" in
        --purge) PURGE=1 ;;
        --help|-h)
            echo "Usage: bash uninstall.sh [--purge]"
            echo "  --purge   also delete ~/.gr0b/ vault data"
            exit 0 ;;
        *)
            echo "Unknown flag: $arg  (use --help)"
            exit 1 ;;
    esac
done

echo -e "\n${BOLD}gr0b uninstall (Zig 0.17.0)${RESET}"
echo "────────────────────────────────────────────"
if [[ $PURGE -eq 1 ]]; then
    echo -e "${RED}  --purge: vault data will be deleted${RESET}"
fi

# ── Stop & remove daily brief scheduler ───────────────────────────────────────
step "Removing daily brief scheduler"

if [[ "$OS" == "Darwin" ]]; then
    for plist_name in gr0b.brief.plist gr0b.reflect.plist; do
        PLIST="$HOME/Library/LaunchAgents/$plist_name"
        if [[ -f "$PLIST" ]]; then
            if [[ "${GR0B_SKIP_LAUNCHCTL:-0}" != "1" ]]; then
                launchctl unload "$PLIST" 2>/dev/null || true
            fi
            rm -f "$PLIST"
            ok "Removed $plist_name (launchd)"
        else
            skip "$plist_name not found"
        fi
    done
elif [[ "$OS" == "Linux" ]]; then
    if command -v systemctl &>/dev/null; then
        for unit in gr0b-brief.service gr0b-brief.timer gr0b-reflect.service gr0b-reflect.timer; do
            if systemctl --user is-enabled "$unit" &>/dev/null 2>&1 || [[ -f "$HOME/.config/systemd/user/$unit" ]]; then
                systemctl --user stop    "$unit" 2>/dev/null || true
                systemctl --user disable "$unit" 2>/dev/null || true
                rm -f "$HOME/.config/systemd/user/$unit"
                ok "Removed $unit (systemd --user)"
            fi
        done
        systemctl --user daemon-reload 2>/dev/null || true
    fi
fi

# ── Remove installed binaries and symlinks ────────────────────────────────────
step "Removing binaries and symlinks"

BINARIES=(gr0b gr0b-mcp gr0b-decisions gr0b-brief gr0b-reflect gr0b-doctor gr0b-code)

for bin in "${BINARIES[@]}"; do
    rm -f "$LOCAL_BIN/$bin"
    rm -f "$VAULT_BIN/$bin"
    ok "Removed $bin"
done

# ── Strip gr0b blocks and skills from agent configs ───────────────────────────
step "Stripping agent wiring"

strip_gr0b() {
    local file="$1"
    local label="$2"
    if [[ ! -f "$file" ]]; then
        skip "$label not found — skipping"
        return
    fi
    if ! grep -q "gr0b:start" "$file" 2>/dev/null; then
        skip "$label has no .gr0b block — skipping"
        return
    fi
    local tmp_file="${file}.gr0b-strip-$$"
    awk '
        /<!-- gr0b:start -->/ { skip = 1; next }
        /<!-- gr0b:end -->/   { skip = 0; next }
        !skip { lines[++n] = $0 }
        END {
            while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--
            for (i = 1; i <= n; i++) print lines[i]
        }
    ' "$file" > "$tmp_file"
    mv -f "$tmp_file" "$file"
    ok "Stripped .gr0b block from $label"
}

strip_gr0b "$HOME/.claude/CLAUDE.md" "CLAUDE.md"
strip_gr0b "$HOME/.gemini/GEMINI.md" "GEMINI.md"
strip_gr0b "$HOME/.codex/AGENTS.md"  "Codex AGENTS.md"

for skills in "$HOME/.claude/skills" "$HOME/.gemini/config/skills" "$HOME/.codex/skills"; do
    if [[ -d "$skills/gr0b" ]]; then
        rm -rf "$skills/gr0b"
        ok "Removed gr0b skill from $skills"
    fi
done

# ── Check for leftover retired MCP server entries ─────────────────────────────
step "Checking retired MCP server entries"

DESKTOP_CFG="$HOME/Library/Application Support/Claude/claude_desktop_config.json"
if [[ -f "$DESKTOP_CFG" ]]; then
    if grep -q '"gr0b"' "$DESKTOP_CFG" 2>/dev/null; then
        warn "Claude Desktop ($DESKTOP_CFG) still mentions \"gr0b\" under mcpServers; remove that entry manually."
    else
        ok "Claude Desktop MCP config clean"
    fi
else
    skip "Claude Desktop config not found — skipping"
fi

# ── Vault ─────────────────────────────────────────────────────────────────────
step "Vault data"

if [[ $PURGE -eq 1 ]]; then
    if [[ -d "$VAULT" ]]; then
        rm -rf "$VAULT"
        ok "Vault deleted ($VAULT)"
    else
        skip "Vault not found — skipping"
    fi
else
    if [[ -d "$VAULT" ]]; then
        ok "Vault preserved at $VAULT"
        echo "     Your session logs, decisions, and knowledge database are untouched."
        echo "     Run with --purge to remove ~/.gr0b/ completely."
    else
        skip "Vault not found"
    fi
fi

echo ""
echo "────────────────────────────────────────────"
echo -e "${GREEN}${BOLD}  gr0b uninstalled successfully.${RESET}"
echo "────────────────────────────────────────────"
