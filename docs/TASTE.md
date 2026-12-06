# gr0b taste brief

How gr0b should look and feel to the agents and people who use it every day. It covers output,
help text, errors, and docs. It does not cover ranking or retrieval: those are measured, and
changing them needs a pre-registered eval.

## Principles

1. **Say what it does, not how fast or how clever.** No "bare-metal", "sub-5ms", "<1ms", or
   approximate counts in help or descriptions. Counts and timings go stale, and they cost an
   agent's context on every call.
2. **Claims carry their measurement, or they aren't made.** If a description says a tool is good at
   something, it cites the number and the evaluation set. Describing implementation details is not
   a quality claim.
3. **Every error says what to do next.** Usage errors go to stderr and exit 2. "Not found" exits 1.
   A missing binary exits 127 and names its path and the fix. Unknown input is never silently
   treated as something else.
4. **`--help` never acts.** It prints usage and exits 0, on every command.
5. **Defaults are the safe, honest choice.** An omitted field never asserts something about the
   caller (such as a guessed agent name or `"all checks clean"`). If there is no safe default, the
   field is required.
6. **Dense for agents, scannable for people.** One header line per block, no 80-column `====`
   banners, no emoji status icons (a bracketed word does the job: `[superseded]`), no repeated
   headers, and no snippet that only repeats the title.
7. **One fact, one place.** The agent protocol lives in the block `install.sh` appends to
   `~/.claude/CLAUDE.md`, `~/.gemini/GEMINI.md`, and `~/.codex/AGENTS.md`. The command reference is
   `gr0b --help`. `README.md` orients and links to them.
8. **Locate's output is part of its measurement.** "seen@all" counts what an agent sees, so any
   format change to `locate` output needs the same eval as a ranking change. Other commands are fair
   game.
