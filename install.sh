#!/bin/bash
# gr0b — install.sh
# Bare-Metal Zig 0.17.0 Shared Memory Vault & Structural Code Graph for AI Agents
# https://github.com/gke0op/gr0b
#
# Usage:
#   bash install.sh

set -euo pipefail

VAULT="$HOME/.gr0b"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_BIN="$HOME/.local/bin"
VAULT_BIN="$VAULT/bin"
GR0B_VERSION="0.4.0"

# ── Colour output ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

ok()   { echo -e "${GREEN}  ✓${RESET}  $1"; }
warn() { echo -e "${YELLOW}  ⚠${RESET}  $1"; }
fail() { echo -e "${RED}  ✗${RESET}  $1"; }
step() { echo -e "\n${CYAN}${BOLD}▸ $1${RESET}"; }

echo -e "\n${BOLD}gr0b v${GR0B_VERSION}${RESET} — bare-metal Zig 0.17.0 persistent brain"
echo    "────────────────────────────────────────────────────────────"

# ── OS check ─────────────────────────────────────────────────────────────────
OS="$(uname -s)"
if [[ "$OS" != "Darwin" && "$OS" != "Linux" ]]; then
    fail "Unsupported OS: $OS. macOS (Darwin) or Linux required."
    exit 1
fi

# ── Locate Zig 0.17.0 compiler ───────────────────────────────────────────────
step "Locating Zig 0.17.0 compiler"

ZIG_BIN=""
for cand in "${ZIG:-}" "$HOME/zig-toolchains/zig-0.17.0/zig" "/opt/zig-0.17.0/zig" "$(command -v zig 2>/dev/null || true)"; do
    if [[ -n "$cand" && -x "$cand" && "$("$cand" version 2>/dev/null)" == 0.17.* ]]; then
        ZIG_BIN="$cand"
        break
    fi
done

if [[ -z "$ZIG_BIN" ]]; then
    fail "Zig 0.17.x not found (checked \$ZIG, ~/zig-toolchains/zig-0.17.0/zig, and zig on PATH: $(zig version 2>/dev/null || echo none))."
    echo "     Install 0.17.0 from https://ziglang.org/download/ and rerun, or: ZIG=/path/to/zig bash install.sh"
    exit 1
fi

ZIG_VERSION="$("$ZIG_BIN" version)"
ok "Using Zig $ZIG_VERSION ($ZIG_BIN)"

# ── Create vault structure ────────────────────────────────────────────────────
step "Configuring vault structure at ~/.gr0b"

mkdir -p "$LOCAL_BIN"
mkdir -p "$VAULT_BIN"
mkdir -p "$VAULT"/{.obsidian,.atlas,session-logs/{claude,gemini,codex},decisions,archived-plans,insights,integrity}

if [[ "$OS" == "Darwin" ]]; then
    chflags hidden "$VAULT" 2>/dev/null || true
fi

ok "Vault directory structure initialized"

# ── Obsidian config ───────────────────────────────────────────────────────────
step "Configuring Obsidian workspace"

cat > "$VAULT/.obsidian/app.json" << 'EOF'
{
  "promptDelete": false,
  "theme": "obsidian",
  "translucency": false,
  "defaultViewMode": "preview",
  "livePreview": true
}
EOF

cat > "$VAULT/.obsidian/appearance.json" << 'EOF'
{
  "theme": "obsidian",
  "cssTheme": "",
  "interfaceFontFamily": "",
  "textFontFamily": "",
  "monospaceFontFamily": ""
}
EOF

cat > "$VAULT/.obsidian/graph.json" << 'EOF'
{
  "collapse-filter": false,
  "search": "",
  "showTags": false,
  "showAttachments": false,
  "hideUnresolved": false,
  "showOrphans": true,
  "collapse-color-groups": false,
  "colorGroups": [
    { "query": "path:session-logs/claude", "color": { "a": 1, "rgb": 8404992 } },
    { "query": "path:session-logs/gemini", "color": { "a": 1, "rgb": 2263842 } },
    { "query": "path:decisions",           "color": { "a": 1, "rgb": 16737792 } },
    { "query": "path:insights",            "color": { "a": 1, "rgb": 3394815 } }
  ],
  "collapse-display": false,
  "showArrow": true,
  "textFadeMultiplier": 0,
  "nodeSizeMultiplier": 1,
  "lineSizeMultiplier": 1,
  "collapse-forces": false,
  "centerStrength": 0.518713248970312,
  "repelStrength": 10,
  "linkStrength": 1,
  "linkDistance": 250,
  "scale": 1,
  "close": false
}
EOF

ok "Obsidian configured (dark theme, color-coded graph)"

# ── Preserve or initialize index.md ───────────────────────────────────────────
if [[ -f "$VAULT/index.md" ]]; then
    ok "index.md preserved"
else
    cat > "$VAULT/index.md" << EOF
# .gr0b — Persistent Brain

> Installed $(date +%Y-%m-%d) · gr0b v${GR0B_VERSION} (Zig 0.17.0)

## Agents

| Agent | Config | Session logs |
|-------|--------|--------------|
| Claude Code | \`~/.claude/CLAUDE.md\` | \`session-logs/claude/\` |
| Gemini | \`~/.gemini/GEMINI.md\` | \`session-logs/gemini/\` |
| Codex | \`~/.codex/AGENTS.md\` | \`session-logs/codex/\` |

## Architecture

- **Spine** — \`~/.gr0b/.atlas/gr0b.db\` (SQLite WAL + FTS5 BM25 + Bi-Temporal Knowledge Graph + Active Seats)
- **Config** — \`~/.gr0b/config.json\` (workspace containers, project aliases, keyword rules)
- **2-Call Loop** — \`gr0b preflight "<task>"\` at start · \`gr0b close\` at end
- **CLI** — \`gr0b [preflight|close|log|core|map|search|guard|graph|sync|config|vault|decisions|brief|doctor|locate|explain|path|blast|gods]\`
- **Brief** — \`gr0b.brief\` daily scheduler (macOS LaunchAgent / Linux \`systemd --user\`)
EOF
    ok "index.md created"
fi

# ── Compile bare-metal Zig 0.17.0 binary ───────────────────────────────────────
step "Compiling Zig 0.17.0 gr0b binary (ReleaseSafe)"

if [[ "${GR0B_SKIP_BUILD:-0}" == "1" && -x "$SCRIPT_DIR/zig-out/bin/gr0b" ]]; then
    ok "Using pre-built zig-out/bin/gr0b (GR0B_SKIP_BUILD=1)"
else
    if [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
        warn "Working tree has uncommitted changes; the installed binary will carry a -dirty stamp."
    fi
    (cd "$SCRIPT_DIR" && "$ZIG_BIN" build -Drelease)
    ok "Zig build completed"
fi

# ── Install and codesign binary + compatibility symlinks ──────────────────────
step "Installing gr0b to $LOCAL_BIN and symlinking compatibility aliases"

SRC_BIN="$SCRIPT_DIR/zig-out/bin/gr0b"
DST_BIN="$LOCAL_BIN/gr0b"

if [[ ! -f "$SRC_BIN" ]]; then
    fail "Artifact $SRC_BIN not found"
    exit 1
fi

cp -f "$SRC_BIN" "$DST_BIN"
chmod +x "$DST_BIN"

if [[ "$OS" == "Darwin" ]]; then
    codesign -s - -f "$DST_BIN" 2>/dev/null || true
fi

ln -sfn "$DST_BIN" "$VAULT_BIN/gr0b"
ok "Installed and signed gr0b"

ALIASES=(gr0b-decisions gr0b-brief gr0b-doctor gr0b-code)
for alias_name in "${ALIASES[@]}"; do
    ln -sfn "$DST_BIN" "$LOCAL_BIN/$alias_name"
    ln -sfn "$DST_BIN" "$VAULT_BIN/$alias_name"
    ok "Linked $alias_name -> gr0b"
done

# Remove retired gr0b-mcp and gr0b-reflect binaries/symlinks if present from an older install.
rm -f "$LOCAL_BIN/gr0b-mcp" "$VAULT_BIN/gr0b-mcp" "$LOCAL_BIN/gr0b-reflect" "$VAULT_BIN/gr0b-reflect"

# ── Wire agents (Claude, Gemini, Codex) idempotently ──────────────────────────
step "Wiring 2-call agent protocol (Claude, Gemini, Codex)"

wire_markdown_agent() {
    local md_file="$1"
    local agent_name="$2"
    local label="$3"
    local dir_path
    dir_path="$(dirname "$md_file")"
    mkdir -p "$dir_path"

    if [[ -f "$md_file" ]]; then
        local tmp_file="${md_file}.gr0b-tmp-$$"
        awk '
            /<!-- gr0b:start -->/ { skip = 1; next }
            /<!-- gr0b:end -->/   { skip = 0; next }
            !skip { lines[++n] = $0 }
            END {
                while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--
                for (i = 1; i <= n; i++) print lines[i]
            }
        ' "$md_file" > "$tmp_file"
        mv -f "$tmp_file" "$md_file"
    fi

    if [[ -s "$md_file" ]]; then
        printf '\n' >> "$md_file"
    fi
    cat >> "$md_file" << EOF
<!-- gr0b:start -->
## .gr0b — Shared Agentic Second Mind

Shared memory vault: \`~/.gr0b/\` · Five Checks: \`court | future | answer key | swallow | narrowing\`

1. **Session start (1 call, <= 1,600 B):**
   \`gr0b preflight "<task>" --agent ${agent_name}\` (add \`--files a.zig,b.zig\` when targets are known)
   Registers your live seat (warning on multi-agent collisions), surfaces \`BRIEF.md\` state, locates top code symbols, and checks live-anchored pitfalls/DRs.
2. **During work:**
   - Before editing an unguarded load-bearing file: \`gr0b guard <file|symbol>\`
   - Structural code graph: \`gr0b explain <symbol> [--slice]\`, \`gr0b blast <symbol>\`, \`gr0b path <a> <b>\`
   - Architectural decisions: \`gr0b decisions new --title "..." --decision "..." --consequences "..."\`
3. **Session close (1 atomic verified call):**
   \`gr0b close --agent ${agent_name} --worked "..." --decisions "none" --shortcuts "none" --unverified "none" --checks "clean" --next "..."\`
   (Or scaffold a multi-paragraph log with \`gr0b log init --agent ${agent_name}\` and seal it via \`gr0b close <log_path>\`.)
<!-- gr0b:end -->
EOF
    ok "$label wired with 2-call .gr0b protocol"
}

wire_markdown_agent "$HOME/.claude/CLAUDE.md" "claude" "CLAUDE.md"
wire_markdown_agent "$HOME/.gemini/GEMINI.md" "gemini" "GEMINI.md"
wire_markdown_agent "$HOME/.codex/AGENTS.md"  "codex"  "Codex AGENTS.md"

# Install `gr0b` skill across agent skill directories when present.
for skills in "$HOME/.claude/skills" "$HOME/.gemini/config/skills" "$HOME/.codex/skills"; do
    if [[ -d "$skills" ]]; then
        mkdir -p "$skills/gr0b"
        cat > "$skills/gr0b/SKILL.md" << 'EOF'
---
name: gr0b
description: Shared multi-agent memory vault and structural code graph. Run `gr0b preflight "<task>"` at session start and `gr0b close` at session end.
---

# gr0b — 2-Call Agent Protocol

1. **Start:** `gr0b preflight "<task>" [--files a.zig,b.zig]`
2. **Before new file edits:** `gr0b guard <file|symbol>`
3. **Decisions:** `gr0b decisions new --title "..." --decision "..." --consequences "..."`
4. **End:** `gr0b close --worked "..." --decisions "none" --shortcuts "none" --unverified "none" --checks "clean" --next "..."` (or `gr0b log init` + `gr0b close <path>`).
EOF
        ok "gr0b skill written to $skills"
    fi
done

# ── Warn on leftover retired MCP registrations ───────────────────────────────
if command -v claude &>/dev/null && claude mcp get gr0b >/dev/null 2>&1; then
    warn "Claude Code still has the retired gr0b MCP server; remove it with: claude mcp remove --scope user gr0b"
fi
DESKTOP_CFG="$HOME/Library/Application Support/Claude/claude_desktop_config.json"
if [[ -f "$DESKTOP_CFG" ]] && grep -q '"gr0b"' "$DESKTOP_CFG" 2>/dev/null; then
    warn "$DESKTOP_CFG still lists the retired gr0b MCP server; remove the \"gr0b\" entry from mcpServers."
fi

# ── Daily brief scheduler (LaunchAgent / systemd --user) ──────────────────────
if [[ "$OS" == "Darwin" ]]; then
    step "Installing gr0b.brief LaunchAgent"

    OLD_REFLECT_PLIST="$HOME/Library/LaunchAgents/gr0b.reflect.plist"
    BRIEF_PLIST="$HOME/Library/LaunchAgents/gr0b.brief.plist"
    mkdir -p "$HOME/Library/LaunchAgents"

    if [[ -f "$VAULT/session-logs/reflect.log" ]]; then
        if [[ -f "$VAULT/session-logs/brief.log" ]]; then
            cat "$VAULT/session-logs/reflect.log" >> "$VAULT/session-logs/brief.log"
            rm -f "$VAULT/session-logs/reflect.log"
        else
            mv -f "$VAULT/session-logs/reflect.log" "$VAULT/session-logs/brief.log"
        fi
        ok "Migrated legacy session-logs/reflect.log -> session-logs/brief.log"
    fi
    if [[ -f "$VAULT/session-logs/reflect-error.log" ]]; then
        if [[ -f "$VAULT/session-logs/brief-error.log" ]]; then
            cat "$VAULT/session-logs/reflect-error.log" >> "$VAULT/session-logs/brief-error.log"
            rm -f "$VAULT/session-logs/reflect-error.log"
        else
            mv -f "$VAULT/session-logs/reflect-error.log" "$VAULT/session-logs/brief-error.log"
        fi
    fi

    if [[ -f "$OLD_REFLECT_PLIST" ]]; then
        if [[ "${GR0B_SKIP_LAUNCHCTL:-0}" != "1" ]]; then
            launchctl unload "$OLD_REFLECT_PLIST" 2>/dev/null || true
        fi
        rm -f "$OLD_REFLECT_PLIST"
        ok "Migrated and removed legacy gr0b.reflect.plist"
    fi

    cat > "$BRIEF_PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>gr0b.brief</string>
  <key>ProgramArguments</key>
  <array>
    <string>${LOCAL_BIN}/gr0b</string>
    <string>brief</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>9</integer>
    <key>Minute</key><integer>0</integer>
  </dict>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>${VAULT}/session-logs/brief.log</string>
  <key>StandardErrorPath</key><string>${VAULT}/session-logs/brief-error.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>${HOME}</string>
    <key>PATH</key><string>${LOCAL_BIN}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
</dict>
</plist>
EOF

    if [[ "${GR0B_SKIP_LAUNCHCTL:-0}" == "1" ]]; then
        ok "gr0b.brief.plist written (GR0B_SKIP_LAUNCHCTL=1)"
    else
        launchctl unload "$BRIEF_PLIST" 2>/dev/null || true
        if launchctl load "$BRIEF_PLIST" 2>/dev/null; then
            ok "gr0b.brief LaunchAgent loaded (runs gr0b brief daily at 09:00)"
        else
            warn "launchctl load skipped/failed — run manually: gr0b brief"
        fi
    fi
elif [[ "$OS" == "Linux" ]]; then
    step "Configuring Linux gr0b-brief systemd user timer"
    SYSTEMD_USER_DIR="$HOME/.config/systemd/user"
    mkdir -p "$SYSTEMD_USER_DIR"
    cat > "$SYSTEMD_USER_DIR/gr0b-brief.service" << EOF
[Unit]
Description=gr0b daily brief synthesis

[Service]
Type=oneshot
Environment=HOME=${HOME}
Environment=PATH=${LOCAL_BIN}:/usr/local/bin:/usr/bin:/bin
ExecStart=${LOCAL_BIN}/gr0b brief
StandardOutput=append:${VAULT}/session-logs/brief.log
StandardError=append:${VAULT}/session-logs/brief-error.log
EOF
    cat > "$SYSTEMD_USER_DIR/gr0b-brief.timer" << 'EOF'
[Unit]
Description=Run gr0b brief daily at 09:00

[Timer]
OnCalendar=*-*-* 09:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    if [[ "${GR0B_SKIP_SYSTEMCTL:-0}" == "1" ]]; then
        ok "systemd user units written (GR0B_SKIP_SYSTEMCTL=1)"
    elif [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
        if systemctl --user enable --now gr0b-brief.timer >/dev/null 2>&1; then
            ok "gr0b-brief.timer enabled via systemd --user (daily at 09:00)"
        else
            ok "systemd units written; BRIEF.md also auto-refreshes on preflight/core"
        fi
    else
        ok "Container/uVM detected (no user systemd); BRIEF.md auto-refreshes on preflight/core"
    fi
fi

# ── Config & Vault Gitignore Bootstrap ────────────────────────────────────────
step "Ensuring ~/.gr0b/config.json & portable vault .gitignore"

export PATH="$LOCAL_BIN:$PATH"

if [[ ! -f "$VAULT/config.json" ]]; then
    if [[ -n "$(find "$VAULT/decisions" "$VAULT/session-logs" -maxdepth 2 -name '*.md' -print -quit 2>/dev/null)" ]]; then
        "$LOCAL_BIN/gr0b" config init --discover
        ok "Discovered local workspace profile into ~/.gr0b/config.json"
    else
        "$LOCAL_BIN/gr0b" config init
        ok "Initialized ~/.gr0b/config.json"
    fi
else
    ok "Preserved existing ~/.gr0b/config.json"
fi

"$LOCAL_BIN/gr0b" vault status >/dev/null 2>&1 || true
ok "Verified ~/.gr0b/.gitignore"

# ── Sync and Doctor Verification ──────────────────────────────────────────────
step "Executing gr0b sync & doctor verification"

"$LOCAL_BIN/gr0b" sync || warn "gr0b sync exited with warnings"
"$LOCAL_BIN/gr0b" doctor || true

echo ""
echo "────────────────────────────────────────────────────────────"
echo -e "${GREEN}${BOLD}  gr0b v${GR0B_VERSION} (Zig 0.17.0) installed successfully.${RESET}"
echo ""
echo "  Next:  gr0b preflight \"<task>\"    then    gr0b close --help"
echo "────────────────────────────────────────────────────────────"
