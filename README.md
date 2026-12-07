# gr0b

[![CI](https://github.com/gke0op/gr0b/actions/workflows/ci.yml/badge.svg)](https://github.com/gke0op/gr0b/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/zig-0.17.0-f7a41d?style=flat-square)
![v0.4.0](https://img.shields.io/badge/version-v0.4.0-blue?style=flat-square)
![License: MIT](https://img.shields.io/badge/license-MIT-green?style=flat-square)

Shared persistent memory (`~/.gr0b`) and structural code graph (`<repo>/.atlas/code.db`) for AI coding agents. Claude Code, Gemini, and Codex share one vault through a single Zig 0.17.0 binary, `gr0b`.

- **Vault (`~/.gr0b`):** SHA-256 verified session logs, decision records (`DR-NNN`), pitfalls, integrity scars, and live multi-agent seats indexed in `~/.gr0b/.atlas/gr0b.db` (SQLite WAL + FTS5 BM25 + bi-temporal knowledge graph).
- **Code graph (`<repo>/.atlas/code.db`):** native Zig 0.17 `std.zig.Ast` extractor plus Python, Rust, TypeScript, Go, and C symbol/call/import indexing, Personalized PageRank issue localization (`locate`), blast radius (`blast`), shortest call paths (`path`), and hub-penalized communities (`gods`). No LLM or embedding model required.

## Measured Retrieval & Indexing

- **Issue localization (`locate`):** On **407 unseen SWE-bench Verified issues**, the target file lands in the top 5 for **82%** of issues and a fixed function lands in the top 10 for **59%**; callee lines raise gold-function coverage anywhere in the output to **64%** (+136 chars).
- **Static call-graph recall (vs. runtime test traces):** Python stdlib (12 suites) **66.1%** recall (**74.1%** excl. implicit dunders; **10.6%** never observed); `sympy` (6 test modules) **39.0%** (**59.3%** excl. implicit dunders).
- **Indexing speed (`ReleaseSafe`):** `sympy`, `pandas`, and `transformers` (1.4k–2.2k files, up to 360k call sites) index in **3–4 s** with **300–560 MB** peak memory. Full methodology and breakdowns live in [`docs/PYTHON_GRAPH.md`](docs/PYTHON_GRAPH.md).

## Requirements

- **OS:** macOS (`aarch64` / `x86_64`) or Linux (`x86_64` / `aarch64`).
- **Compiler:** Zig **0.17.0** (`zig version` `0.17.*`).
- **System library:** `sqlite3` (`libsqlite3-dev` on Debian/Ubuntu; built in on macOS).

## Install

```bash
git clone https://github.com/gke0op/gr0b && cd gr0b && bash install.sh
```

`install.sh` builds a `ReleaseSafe` `gr0b` binary into `~/.local/bin/gr0b` (plus compatibility symlinks `gr0b-brief`, `gr0b-decisions`, `gr0b-doctor`, `gr0b-code`), scaffolds `~/.gr0b`, initializes `~/.gr0b/config.json` and `.gitignore`, wires the 2-call agent protocol idempotently into Claude Code, Gemini, and Codex, and schedules daily `gr0b brief` runs (`launchd` on macOS, `systemd --user` on Linux, or on-demand refresh in containers).

## 2-Call Agent Protocol

```bash
# 1. Start of session (<= 1,600 B: seat check, BRIEF state, top code symbols, live pitfalls/DRs)
gr0b preflight "fix WAL busy timeout in sync" --files src/vault_index.zig --agent claude

# 2. During work (structural code graph + targeted guardrails)
gr0b locate "SQLITE_BUSY when two agents close simultaneously"
gr0b explain runSync --slice
gr0b blast runSync
gr0b guard src/vault_index.zig::runSync

# 3. End of session (verifies 7 headings + Five Checks, seals SHA-256, releases seat, syncs BRIEF)
gr0b close --agent claude \
  --worked "Added BEGIN IMMEDIATE batching and 3000ms busy_timeout" \
  --decisions "none" --shortcuts "none" --unverified "none" --checks "clean" \
  --next "Monitor contention across parallel seats"
```

Run `gr0b --help` for the full command reference.

## Configuration & Cross-Host Vault Sync

Workspace containers, project aliases, and keyword rules live in `~/.gr0b/config.json`:

```bash
gr0b config show            # inspect active configuration
gr0b config init            # write default config.json
gr0b config init --discover # infer known projects from local workspace directories

# Sync portable markdown/decisions/scars/logs across machines via git
gr0b vault init
git -C ~/.gr0b remote add origin <private-git-url>
gr0b vault push
gr0b vault pull             # git pull --rebase --autostash + local gr0b sync + BRIEF refresh
```

## Vault Layout

```
~/.gr0b/
├── config.json            workspace containers, project aliases & keyword rules
├── index.md, BRIEF.md     front page and auto-refreshed cross-project brief
├── session-logs/<agent>/  SHA-256 sealed session logs (claude, gemini, codex)
├── decisions/             DR-NNN architectural decision records
├── integrity/open.md      tagged [SCAR-NNN] engineering guardrails
└── .atlas/gr0b.db         derived local SQLite index (gitignored; rebuilt via gr0b sync)
```

## Development & Verification

```bash
zig build                # ReleaseSafe unified binary in zig-out/bin/gr0b
zig build test           # Debug unit test suite
zig build test -Drelease # ReleaseSafe unit test suite
zig build check-linux    # Cross-compile check for x86_64-linux-gnu & aarch64-linux-gnu
```

The `gr0b.db` schema lives in `src/schema.zig` (`PRAGMA user_version = 2`), OS portability wrappers live in `src/common.zig`, Python graph resolution is detailed in `docs/PYTHON_GRAPH.md`, and CLI conventions are in `docs/TASTE.md`.

## License

MIT. See [LICENSE](LICENSE).
