# token-condom

Filter every byte of shell output **before** it enters an agent's context — the only place
compression actually pays.

## Why write-time, not proxy-time

DeepSeek V4.1 Flash bills a cache hit at $0.006/M and a cache **miss** at $0.30/M — a miss
costs 50x a hit. Rewriting history mid-session invalidates the provider's prefix cache and
turns a saving into a 50x loss. So everything here happens at the moment content is produced,
and the output is deterministic: the same input always yields the same bytes.

## Intercepting everything

A shell tool call ends up in `bash -c "<command>"`, which sources `$BASH_ENV`. The shim
(`shim/token-condom.sh`) therefore sees **every** command a tool runs and re-executes it as

```
token-condom wrap -- bash -c "<command>"
```

The wrapper captures stdout and stderr, passes the full text through `detect()`/`compress()`,
then replays what survives, preserving exit code and stream separation. One hook, all
commands — no per-tool list that silently misses the next one.

It steps aside, and says why, for:

- binaries — a NUL in the first 64 KiB passes through byte-exact, untouched
- tiny output — under `MIN_BYTES` nothing is worth a marker line
- streamers, pagers and interactive tools (`watch`, `tail -f`, `less`, `top`, `tmux` attach)
- long-running servers (`--watch`, `serve`, `dev`)
- anything where the pipe/redirect target is not the agent's eyes
- `TOKEN_CONDOM=0` (kill switch) and `TC_WRAPPED=1` (already inside the wrapper)

Every bypass is logged with its reason, so a filter that skipped something is a data point,
never a mystery.

## What it compresses

| type | what happens | typical |
|---|---|---|
| logs | runs of lines that differ only in timestamps/ids collapse to `xN`; ERROR/FATAL/PANIC and their frames always survive | 40-70% |
| tests | passing lines elided with a count; failures, assertions, `file:line` kept | 50-80% |
| JSON | minified, large arrays key-sampled | 40-95% |
| HTML | scripts/styles/nav stripped, text kept | 60-85% |
| diffs | context lines elided, hunks and changed lines kept | 30-60% |
| **source, prose** | **never touched** — byte-identical output | 0% |

Anything compressed is stored as a blob and printed with a marker containing its ref, so
`token-condom expand <ref>` restores the original byte-exact. Blobs are kept forever.

## The log is the tuning surface

One JSON line per command lands in `/tmp/opencode/token-condom.log` (rotates at 8 MB to
`.1`): input and output bytes, detected `kind`, exit code, duration, agent name, and the
bypass reason when it stood aside.

```bash
token-condom report          # totals, compression by kind, worst offenders
token-condom report --json   # same, machine-readable
```

A row that saves 0% is either a false negative (compressible payload that slipped through)
or honest source code; a row that broke an agent's parsing is a false positive. The log
exists so both are visible and fixable, and a daily pass at 09:00 reviews it, acts, then
archives it with `log-archive`. That pass is installed as
`morning-log-wake.timer` (user unit, `-*-* 09:00:00`): it greps the last day of logs for
actionable lines, writes `~/.local/state/opencode/morning-log-sweep.md`, then wakes the agent
with the path and compresses/rotates the logs so the next day starts on an empty file.

## Companion rules (the rest of the burn)

Compression only fixes shell output. The other leaks are fixed by rules every agent config
loads through `instructions`:

- `$WORKSPACE/infra/stack/shared/BATCH-RULES.md` — up to 5 independent tool calls per message,
  combined shell commands, one subagent for a broad sweep, never polling a background job.
  Every tool call is a full-context request, so N sequential independent calls cost N times
  a batched message.
- `$WORKSPACE/infra/stack/shared/REPLY-FIRST.md` — answer the owner on tele before resuming work,
  so a silent but working agent never reads as a dead one.
- 250k autocompaction (`compaction.buffer`) plus `cache-warm` pinging only the 3 main pinned
  sessions every 90 s inside their 1-hour warm window. Warming a session you will not touch
  is itself a token spend.

## Read surgically

```bash
token-condom read src/app.py            # symbol outline for anything over 80 lines
token-condom read src/app.py --start 120 --end 180
token-condom read src/app.py --full     # only when the whole file is genuinely needed
```

The native read tool cannot be intercepted (opencode2 exposes no `tool.execute` hook), so
this ships as MCP tools — a schema an agent cannot "forget" the way it forgets a rule.

## Install

```bash
node_modules/.bin/tsc                   # build dist/
chmod +x dist/cli.js

# MCP (tc_* tools): node bin/tc-mcp.js

# shell: one line in ~/.profile covers every agent on this box
export BASH_ENV=/path/to/token-condom/shim/token-condom.sh
export TOKEN_CONDOM=1
```

The shim locates the binary via `TOKEN_CONDOM_BIN`, then `$TOKEN_CONDOM_ROOT`, then
`$HOME/Roni_workspace/infra/condoms/token-condom/dist/cli.js`. Agent attribution comes from `AGENT_NAME`
(set by `agent-tmux`), falling back to the tmux session name.

### Configuration

| variable | default | meaning |
| --- | --- | --- |
| `TOKEN_CONDOM` | `1` | set to `0` to bypass compression entirely |
| `TOKEN_CONDOM_BIN` | — | explicit path to `dist/cli.js` |
| `TOKEN_CONDOM_ROOT` | `/home/roni/Roni_workspace` | workspace root searched for `infra/condoms/token-condom/dist/cli.js` |
| `TOKEN_CONDOM_LOG` | `/tmp/opencode/token-condom.log` | the byte ledger |
| `TOKEN_CONDOM_STATE` | `~/.local/state/token-condom` | state directory |
| `TOKEN_CONDOM_MIN_BYTES` | `512` | output smaller than this is passed through untouched |
| `TOKEN_CONDOM_LOG_MAX` | `8388608` | rotate the ledger (`.log.1`) once it grows past this many bytes |
| `TOKEN_CONDOM_MAX_INPUT_BYTES` | `67108864` | capture buffer: a command producing more than this is passed through raw |
| `TOKEN_CONDOM_MAX_LINES` | `400` | line cap for a compressed result |
| `TOKEN_CONDOM_MAX_BYTES` | `65536` | byte cap for a compressed result |
| `TOKEN_CONDOM_MAX_LINE_CHARS` | `2000` | per-line character cap |
| `TOKEN_CONDOM_SLEEP_MAX` | `3` | longest foreground `sleep` allowed in an agent one-liner |

## Test

```bash
bash test/run.sh     # 16 checks: exit codes, stderr, binary exactness, big-log compression, sleep guard
```

## Ledger

```bash
token-condom stats          # per tool and per agent, calibrated token counts
token-condom doctor         # state dir, blob count, ledger totals
```

State lives in `~/.local/state/token-condom/` (`blobs/`, `ledger.jsonl`); the interception
log lives in `/tmp/opencode/`.

## Our stack

Built inside our own agent stack and recommended alongside it:

- [tool-call-compactor](https://github.com/ronisaguey-ux/tool-call-compactor) — one MCP entry point for the agent: grouped tools, budgeted results, a single config line.
- [memory-condom](https://github.com/ronisaguey-ux/memory-condom) — append-only agent memory rendered into AGENTS.md, artifacts for the long text.
- [commit-condom](https://github.com/ronisaguey-ux/commit-condom) — the pre-push gate these commits go through: file and line caps, conventional subjects, secret scan.

This project still runs standalone, but outside that stack you re-wire delivery, model fallback
and the commit gate yourself.
