#!/usr/bin/env bash
# token-condom smoke tests. Fails loudly; one line per check.
set -u
cd "$(dirname "$0")/.." || exit 1
BIN=dist/cli.js
STATE=$(mktemp -d); export TOKEN_CONDOM_STATE="$STATE"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }

python3 - "$STATE/log.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(200):
        f.write("2026-10-24 12:00:00 INFO heartbeat %d\n" % i)
    f.write("2026-10-24 12:00:01 ERROR db refused: ECONNREFUSED 10.0.0.5:5432\n")
    for i in range(100):
        f.write("2026-10-24 12:00:02 DEBUG cache miss key=user:%d\n" % i)
PY

node "$BIN" compress --file "$STATE/log.txt" > "$STATE/log.out" 2>/dev/null
before=$(wc -c < "$STATE/log.txt"); after=$(wc -c < "$STATE/log.out")
if [ "$after" -lt $((before * 6 / 10)) ]; then ok "log compresses >40% ($before -> $after bytes)"; else bad "log compression only $before -> $after"; fi
if grep -q ECONNREFUSED "$STATE/log.out"; then ok "ERROR line survives"; else bad "ERROR line lost"; fi

REF=$(grep -o 'expand [a-f0-9]*' "$STATE/log.out" | awk '{print $2}' | head -1)
node "$BIN" expand "$REF" --stdout > "$STATE/log.restored"
if cmp -s "$STATE/log.txt" "$STATE/log.restored"; then ok "expand is byte-exact"; else bad "expand mismatch"; fi

printf '{"a":1,"b":[1,2,3]}\n' > "$STATE/x.json"
node "$BIN" compress --file "$STATE/x.json" > "$STATE/x.out"
if [ "$(head -1 "$STATE/x.out")" = '{"a":1,"b":[1,2,3]}' ]; then ok "json minified"; else bad "json not minified: $(head -1 "$STATE/x.out")"; fi

# A `git log --format=...` listing can carry an `index <hex>..<hex>` line in a commit body.
# That alone used to route the whole listing to `diff`, whose elider keeps only +/- lines, so
# plain rows were destroyed (2026-12-11: 7773 -> 3951 bytes on a real git-log listing).
printf '   3 Test User <a@b> | Test User\nindex 1a2b3c4..d5e6f78\n  12 Test User <a@b> | Test User\nplain row\nmore rows here\n' > "$STATE/gl.txt"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/gl.txt")
if [ "$kind" != "diff" ]; then ok "git-log text with a stray index line is not a diff ($kind)"; else bad "git-log text misread as diff"; fi
node "$BIN" compress --file "$STATE/gl.txt" > "$STATE/gl.out"
if grep -q 'more rows here' "$STATE/gl.out"; then ok "git-log rows survive compression"; else bad "git-log rows were elided"; fi

printf 'diff --git a/x b/x\nindex 1111111..2222222 100644\n--- a/x\n+++ b/x\n@@ -1,3 +1,3 @@\n context\n-old\n+new\n context\n' > "$STATE/p.diff"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/p.diff")
if [ "$kind" = "diff" ]; then ok "a real patch still reads as diff"; else bad "real patch read as $kind"; fi

# A source file that merely mentions HTML tag names (a regex literal like /<html[\s>]/)
# is not an HTML document: the unanchored match routed it to the tag stripper, which
# deleted code (2026-12-19 log pass: core.ts itself read back mangled as kind html).
printf 'const re = /^\\s*<\\?xml|<!doctype html|<html[\\s>]/i;\nexport function detect(t: string): boolean { return re.test(t); }\n' > "$STATE/htmlsrc.ts"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/htmlsrc.ts")
if [ "$kind" != "html" ]; then ok "source mentioning html tags is not html ($kind)"; else bad "source misread as html"; fi
node "$BIN" compress --file "$STATE/htmlsrc.ts" > "$STATE/htmlsrc.out"
if cmp -s "$STATE/htmlsrc.ts" "$STATE/htmlsrc.out"; then ok "html-mentioning source untouched"; else bad "html-mentioning source was rewritten"; fi
printf '<!DOCTYPE html>\n<html><body><p>hi</p></body></html>\n' > "$STATE/page.html"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/page.html")
if [ "$kind" = "html" ]; then ok "a real html page is still html"; else bad "html page read as $kind"; fi

# 2026-12-27 log pass: a source read whose comment mentions unittest's "... ok" shape
# was routed to tests (the marker matched inside prose instead of at a line end).
printf '// unittest prints "test_x ... ok" on one line\nconst ok1 = "PASS";\nconst ok2 = "ok";\nreturn ok1 + ok2;\n' > "$STATE/okcomment.ts"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/okcomment.ts")
if [ "$kind" != "tests" ]; then ok "source comment mentioning ... ok is not tests ($kind)"; else bad "source comment routed to tests"; fi
printf 'test_a (x.T) ... ok\ntest_b (x.T) ... ok\ntest_c (x.T) ... FAIL\nRan 3 tests in 0.01s\nFAILED (failures=1)\n' > "$STATE/unittest.txt"
kind=$(node -e 'console.log(require("./dist/core.js").detect(require("fs").readFileSync(process.argv[1],"utf8")))' "$STATE/unittest.txt")
if [ "$kind" = "tests" ]; then ok "real unittest ... ok lines are still tests"; else bad "unittest output read as $kind"; fi

printf 'def a():\n    return 1\n' > "$STATE/s.py"
node "$BIN" compress --file "$STATE/s.py" > "$STATE/s.out"
if cmp -s "$STATE/s.py" "$STATE/s.out"; then ok "source untouched"; else bad "source was modified"; fi

node "$BIN" read src/read.ts > "$STATE/r.out"
if grep -q "symbols" "$STATE/r.out"; then ok "read returns an outline"; else bad "read returned no outline"; fi

printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
              '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | node dist/mcp.js 2>/dev/null > "$STATE/mcp.out"
n=$(grep -o 'tc_[a-z]*' "$STATE/mcp.out" | sort -u | wc -l)
if [ "$n" -ge 5 ]; then ok "mcp lists $n tools"; else bad "mcp listed $n tools"; fi

printf 'echo 42\n' > "$STATE/probe.sh"
out=$(BASH_ENV="$PWD/shim/token-condom.sh" bash "$STATE/probe.sh")
if [ "$out" = "42" ]; then ok "shim bypasses plain scripts"; else bad "shim altered a script's output: $out"; fi

out=$(BASH_ENV="$PWD/shim/token-condom.sh" bash -c 'ls /nonexistent-path 2>/dev/null; echo rc=$?')
if [ "$out" = "rc=2" ]; then ok "shim preserves exit codes"; else bad "exit code changed: $out"; fi

# Foreground waits are refused so a turn never burns a request doing nothing; short waits
# and an explicit TOKEN_CONDOM=0 must still work.
out=$(BASH_ENV="$PWD/shim/token-condom.sh" bash -c 'sleep 5; echo reached' 2>&1)
case "$out" in
  *refused*) ok "shim refuses a foreground sleep >3s" ;;
  *) bad "foreground sleep was not refused: $out" ;;
esac
out=$(BASH_ENV="$PWD/shim/token-condom.sh" bash -c 'sleep 1; echo ok-short' 2>&1)
if [ "$out" = "ok-short" ]; then ok "short sleep still allowed"; else bad "short sleep broke: $out"; fi
out=$(BASH_ENV="$PWD/shim/token-condom.sh" TOKEN_CONDOM=0 bash -c 'sleep 4; echo ok-override' 2>&1)
if [ "$out" = "ok-override" ]; then ok "TOKEN_CONDOM=0 overrides the sleep guard"; else bad "override broke: $out"; fi

# wrap: the universal interception point. Exit code, stderr, binary bytes and compression.
CLI="$PWD/dist/cli.js"
out=$(node "$CLI" wrap -- bash -c 'echo out; echo err >&2; exit 7' 2>/dev/null); rc=$?
if [ "$out" = "out" ] && [ "$rc" = "7" ]; then ok "wrap preserves stdout and exit code"; else bad "wrap rc/out wrong: $rc $out"; fi
err=$(node "$CLI" wrap -- bash -c 'echo boom >&2' 2>&1 >/dev/null)
if [ "$err" = "boom" ]; then ok "wrap preserves stderr"; else bad "wrap stderr wrong: $err"; fi
big=$(printf '2026-12-08T10:00:00Z INFO worker job %s done\n' $(seq 1 3000))
before=$(printf '%s' "$big" | wc -c)
after=$(node "$CLI" wrap -- bash -c 'cat' <<<"$big" | wc -c)
if [ "$after" -lt $((before / 2)) ]; then ok "wrap compresses a big log ($before -> $after bytes)"; else bad "wrap did not compress: $before -> $after"; fi
head -c 4096 /dev/urandom > "$STATE/blob.bin"
same=$(cmp -s "$STATE/blob.bin" <(node "$CLI" wrap -- bash -c "cat '$STATE/blob.bin'") && echo yes || echo no)
if [ "$same" = "yes" ]; then ok "wrap passes binary through byte-exact"; else bad "wrap mangled binary output"; fi

# tests kind: unittest's bare "OK" must be elided, TAP "not ok" must survive (2026-12-09).
python3 - "$STATE/ut.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(30):
        f.write("test_case_%02d (pkg.mod.T) ... ok\n" % i)
    f.write("\n----------------------------------------------------------------------\n")
    f.write("Ran 30 tests in 0.021s\n\nOK\n")
PY
node "$BIN" compress --file "$STATE/ut.txt" > "$STATE/ut.out" 2>/dev/null
ub=$(wc -c < "$STATE/ut.txt"); ua=$(wc -c < "$STATE/ut.out")
if [ "$ua" -lt $((ub / 2)) ] && grep -q "Ran 30 tests" "$STATE/ut.out"; then
  ok "unittest OK output collapses ($ub -> $ua bytes)"
else
  bad "unittest output not compressed: $ub -> $ua"
fi

printf 'ok 1 - alpha\nnot ok 2 - beta is broken\nok 3 - gamma\nok 4 - delta\n' > "$STATE/tap.txt"
node "$BIN" compress --file "$STATE/tap.txt" > "$STATE/tap.out" 2>/dev/null
if grep -q "not ok 2 - beta is broken" "$STATE/tap.out"; then
  ok "TAP failure line survives"
else
  bad "TAP failure line lost"
fi

# tests must not claim prose, timer listings or machine dumps (2026-12-10: AGENTS.md and a
# 375 KB rust-graph DEEP dump were both routed to `tests`).
python3 - "$STATE/prose.md" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    f.write("<!-- generated by memory-condom from AGENTS.jsonl -->\n")
    for i in range(20):
        f.write("## section %d\n\n- PASS the ok word lives in prose here, value %d\n" % (i, i))
PY
node "$BIN" compress --file "$STATE/prose.md" > "$STATE/prose.out" 2>/dev/null
if cmp -s "$STATE/prose.md" "$STATE/prose.out"; then ok "prose with ok/PASS words is untouched"; else bad "prose was reshaped"; fi

python3 - "$STATE/dump.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(2):
        f.write("DEEP sym line=%d events=[\"PASS\",%d,\"ok\"] %s\n" % (i, i, "x" * 100000))
PY
node "$BIN" compress --file "$STATE/dump.txt" > "$STATE/dump.out" 2>/dev/null
db=$(wc -c < "$STATE/dump.txt"); da=$(wc -c < "$STATE/dump.out")
if [ "$da" -lt $((db / 10)) ]; then ok "2-line machine dump is bounded ($db -> $da bytes)"; else bad "machine dump passed through: $db -> $da"; fi
dref=$(grep -o 'token-condom expand [a-f0-9]\{16\}' "$STATE/dump.out" | awk '{print $3}' | head -1)
node "$BIN" expand "$dref" --stdout > "$STATE/dump.restored"
if cmp -s "$STATE/dump.txt" "$STATE/dump.restored"; then ok "bounded dump expands byte-exact"; else bad "bounded dump expand mismatch"; fi

# A single enormous line (grep over minified JS) used to pass through at 0% saving.
python3 - "$STATE/longline.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    f.write("hit.js:1:" + "var a=1;" * 60000 + "\n")
PY
node "$BIN" compress --file "$STATE/longline.txt" > "$STATE/longline.out" 2>/dev/null
lb=$(wc -c < "$STATE/longline.txt"); la=$(wc -c < "$STATE/longline.out")
if [ "$la" -lt $((lb / 10)) ]; then ok "over-long single line is bounded ($lb -> $la bytes)"; else bad "over-long line passed through: $lb -> $la"; fi
lref=$(grep -o 'token-condom expand [a-f0-9]\{16\}' "$STATE/longline.out" | awk '{print $3}' | head -1)
node "$BIN" expand "$lref" --stdout > "$STATE/longline.restored"
if cmp -s "$STATE/longline.txt" "$STATE/longline.restored"; then ok "clipped line expands byte-exact"; else bad "clipped line expand mismatch"; fi

# 150 distinct 300-char rows is 45 KB of plain text: under the 400-line cap and over the
# 32 KB text budget, which used to pass through whole (2026-12-14 log pass: 696 rows,
# 12.7 MB of text at 15% saving).
python3 - "$STATE/wide.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(150):
        f.write("row %03d %s\n" % (i, "y" * 290))
PY
node "$BIN" compress --file "$STATE/wide.txt" > "$STATE/wide.out" 2>/dev/null
wb=$(wc -c < "$STATE/wide.txt"); wa=$(wc -c < "$STATE/wide.out")
if [ "$wa" -lt $((wb * 3 / 5)) ]; then ok "many-line text is bounded by bytes ($wb -> $wa bytes)"; else bad "many-line text passed through: $wb -> $wa"; fi
wref=$(grep -o 'token-condom expand [a-f0-9]\{16\}' "$STATE/wide.out" | awk '{print $3}' | head -1)
node "$BIN" expand "$wref" --stdout > "$STATE/wide.restored"
if cmp -s "$STATE/wide.txt" "$STATE/wide.restored"; then ok "bounded many-line text expands byte-exact"; else bad "many-line text expand mismatch"; fi

# ssh is only interactive when it has no remote command or a tty/forward (2026-12-12 log
# pass: 158 one-shot `ssh host 'sed -n ...'` source reads were bypassed and never compressed).
SSHDIR="$STATE/sshbin"; mkdir -p "$SSHDIR"
cat > "$SSHDIR/ssh" <<'EOF'
#!/usr/bin/env bash
for i in $(seq 1 120); do echo "2026-12-12 10:00:00 INFO heartbeat $i"; done
EOF
chmod +x "$SSHDIR/ssh"
ssh_kind() {
  local logf="$STATE/ssh.log"
  : > "$logf"
  env -u TC_WRAPPED PATH="$SSHDIR:$PATH" BASH_ENV="$PWD/shim/token-condom.sh" \
    TOKEN_CONDOM_LOG="$logf" bash -c "$1" >/dev/null 2>&1
  python3 -c 'import json,sys
for l in open(sys.argv[1]):
    l=l.strip()
    if l: print(json.loads(l)["kind"]); break' "$logf" 2>/dev/null
}
k=$(ssh_kind "ssh -o BatchMode=yes host 'sed -n 1,5p x'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "one-shot ssh is wrapped ($k)"; else bad "one-shot ssh bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host")
if [ "$k" = "bypass" ]; then ok "bare ssh stays interactive"; else bad "bare ssh wrapped, would hang (kind=$k)"; fi
k=$(ssh_kind "ssh -t host top")
if [ "$k" = "bypass" ]; then ok "ssh -t stays interactive"; else bad "ssh -t wrapped (kind=$k)"; fi
# 2026-12-17 log pass: 182 ssh calls bypassed in one day because only a short
# allowlist of first words was wrapped. The remote command line is judged whole.
k=$(ssh_kind "ssh host 'cd /root/rg && cargo build --release'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh build command is wrapped ($k)"; else bad "ssh build command bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host 'pgrep -f cargo || true'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh pgrep is wrapped ($k)"; else bad "ssh pgrep bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host 'tail -f /var/log/syslog'")
if [ "$k" = "bypass" ]; then ok "ssh tail -f stays interactive"; else bad "ssh tail -f wrapped, would hang (kind=$k)"; fi
k=$(ssh_kind "ssh host 'tail --pid=123 -f /dev/null'")
if [ "$k" = "bypass" ]; then ok "ssh tail --pid wait stays interactive"; else bad "ssh tail --pid wrapped, would hang (kind=$k)"; fi
k=$(ssh_kind "ssh host bash")
if [ "$k" = "bypass" ]; then ok "remote shell stays interactive"; else bad "remote shell wrapped (kind=$k)"; fi
k=$(ssh_kind "ssh host 'bash -c \"ls\"'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "remote bash -c is wrapped ($k)"; else bad "remote bash -c bypassed (kind=$k)"; fi
# 2026-12-24 log pass: 31 read-only tmux subcommands were bypassed as interactive,
# and a remote interpreter fed a heredoc/redirect on stdin (bash -s, python3 -) was
# treated as a REPL even though it ends at EOF.
k=$(ssh_kind "ssh host 'bash -s' <<'REMOTE'
echo hi
REMOTE")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh bash -s heredoc is wrapped ($k)"; else bad "ssh bash -s heredoc bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host 'python3 -' <<'PY'
print(1)
PY")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh python3 - heredoc is wrapped ($k)"; else bad "ssh python3 - heredoc bypassed (kind=$k)"; fi
# Remote commands are judged by command position, not substring: "stop" is not "top",
# and "tmux ls" is a read-only subcommand (2026-12-26 log pass: 12 false bypasses).
k=$(ssh_kind "ssh host 'systemctl --user stop thing'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh systemctl stop is not mistaken for top ($k)"; else bad "ssh stop bypassed as interactive (kind=$k)"; fi
k=$(ssh_kind "ssh host 'tmux ls'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh tmux ls is read-only and wrapped ($k)"; else bad "ssh tmux ls bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host 'tmux send-keys -t x Enter'")
if [ "$k" = "bypass" ]; then ok "ssh tmux send-keys stays interactive"; else bad "ssh tmux send-keys wrapped (kind=$k)"; fi
k=$(ssh_kind "ssh host 'grep top file'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh grep top is not the top pager ($k)"; else bad "ssh grep top bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host 'cd /x && timeout 5 tail -f log'")
if [ "$k" = "bypass" ]; then ok "ssh timeout tail -f stays interactive"; else bad "ssh timeout tail -f wrapped (kind=$k)"; fi
TMUXDIR="$STATE/tmuxbin"; mkdir -p "$TMUXDIR"
cat > "$TMUXDIR/tmux" <<'EOF'
#!/usr/bin/env bash
for i in $(seq 1 120); do echo "pane row $i: 2026-12-24T10:00:00Z agent working $i"; done
EOF
chmod +x "$TMUXDIR/tmux"
tmux_kind() {
  local logf="$STATE/tmux.log"
  : > "$logf"
  env -u TC_WRAPPED PATH="$TMUXDIR:$PATH" BASH_ENV="$PWD/shim/token-condom.sh" \
    TOKEN_CONDOM_LOG="$logf" bash -c "$1" >/dev/null 2>&1
  python3 -c 'import json,sys
for l in open(sys.argv[1]):
    l=l.strip()
    if l: print(json.loads(l)["kind"]); break' "$logf" 2>/dev/null
}
k=$(tmux_kind "tmux capture-pane -pt opus | tail -20")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "one-shot tmux capture-pane is wrapped ($k)"; else bad "tmux capture-pane bypassed (kind=$k)"; fi
k=$(tmux_kind "tmux ls")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "tmux ls is wrapped ($k)"; else bad "tmux ls bypassed (kind=$k)"; fi
k=$(tmux_kind "tmux attach -t opus")
if [ "$k" = "bypass" ]; then ok "tmux attach stays interactive"; else bad "tmux attach wrapped, would hang (kind=$k)"; fi
k=$(tmux_kind "tmux new-session -s x")
if [ "$k" = "bypass" ]; then ok "tmux new-session stays interactive"; else bad "tmux new-session wrapped (kind=$k)"; fi
# rsync/scp are one-shot, never streamers (2026-12-16 log pass: 303 bypassed calls).
RSYNCDIR="$STATE/rsyncbin"; mkdir -p "$RSYNCDIR"
cat > "$RSYNCDIR/rsync" <<'EOF'
#!/usr/bin/env bash
for i in $(seq 1 100); do echo "sending incremental file list $i"; done
EOF
chmod +x "$RSYNCDIR/rsync"
rsync_kind() {
  local logf="$STATE/rsync.log"
  : > "$logf"
  env -u TC_WRAPPED PATH="$RSYNCDIR:$PATH" BASH_ENV="$PWD/shim/token-condom.sh" \
    TOKEN_CONDOM_LOG="$logf" bash -c "$1" >/dev/null 2>&1
  python3 -c 'import json,sys
for l in open(sys.argv[1]):
    l=l.strip()
    if l: print(json.loads(l)["kind"]); break' "$logf" 2>/dev/null
}
k=$(rsync_kind "rsync -az src/ host:/dst/")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "one-shot rsync is wrapped ($k)"; else bad "rsync bypassed (kind=$k)"; fi
# 2026-12-27 log pass: a one-shot remote interpreter command was mistaken for a REPL.
k=$(ssh_kind "ssh host 'python3 --version'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh python3 --version is wrapped ($k)"; else bad "ssh python3 --version bypassed (kind=$k)"; fi
k=$(ssh_kind "ssh host python3")
if [ "$k" = "bypass" ]; then ok "ssh bare python3 stays interactive"; else bad "ssh bare python3 wrapped (kind=$k)"; fi
k=$(ssh_kind "ssh host 'uname -a; python3 --version; ls'")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "ssh mixed probe is wrapped ($k)"; else bad "ssh mixed probe bypassed (kind=$k)"; fi
# 2026-12-27 log pass: stream words inside heredocs and a one-shot ffmpeg command
# were bypassed as streams/endless (fake "tail -f" text, for-loop ffmpeg listing).
sh_kind() {
  local logf="$STATE/sh.log"
  : > "$logf"
  env -u TC_WRAPPED PATH="${SH_PATH:-$PATH}" BASH_ENV="$PWD/shim/token-condom.sh" \
    TOKEN_CONDOM_LOG="$logf" bash -c "$1" >/dev/null 2>&1
  python3 -c 'import json,sys
for l in open(sys.argv[1]):
    l=l.strip()
    if l: print(json.loads(l)["kind"]); break' "$logf" 2>/dev/null
}
k=$(sh_kind "python3 - <<'PY'
print('x' * 600)
print('tail -f is only text in a heredoc')
PY")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "heredoc mentioning tail -f is wrapped ($k)"; else bad "heredoc bypassed as stream (kind=$k)"; fi
FFDIR="$STATE/ffbin"; mkdir -p "$FFDIR"
cat > "$FFDIR/ffmpeg" <<'EOF'
#!/usr/bin/env bash
for i in $(seq 1 80); do echo "2026-12-27T10:00:00 INFO frame $i encoded"; done
EOF
chmod +x "$FFDIR/ffmpeg"
k=$(SH_PATH="$FFDIR:$PATH" sh_kind "ffmpeg -v error -i x.xwd out.png")
if [ -n "$k" ] && [ "$k" != "bypass" ]; then ok "one-shot ffmpeg is wrapped ($k)"; else bad "one-shot ffmpeg bypassed (kind=$k)"; fi
k=$(sh_kind "timeout 3 tail -f /dev/null")
if [ "$k" = "bypass" ]; then ok "real tail -f stays bypassed"; else bad "tail -f wrapped (kind=$k)"; fi
# A push transcript carrying "2 failed" was routed to the tests elider, and unanchored
# \bPASSED\b ate the one line that says the gate accepted the push (2026-12-13).
python3 - "$STATE/push.txt" <<'PY'
import sys
esc = "\x1b"
rows = "\n".join("tests/test_x.py::test_%d PASSED [ 10%%]" % i for i in range(12))
body = ("remote: " + esc + "[92;1m[✓] Gate PASSED: Staged changes comply with policy limits."
        + esc + "[0m\n" + "remote: filler push output line\n" * 40 + rows + "\n2 failed\n")
open(sys.argv[1], "w").write(body)
PY
node "$BIN" compress --file "$STATE/push.txt" > "$STATE/push.out" 2>/dev/null
if grep -q "Gate PASSED" "$STATE/push.out"; then ok "gate verdict survives a tests-shaped push log"; else bad "gate verdict elided from push log"; fi
if grep -q "test_3 PASSED" "$STATE/push.out"; then bad "pass rows not elided"; else ok "pass rows elided in a tests payload"; fi
# A marker is not free: when it eats the saving the output must stay byte-identical.
printf '{"a": 1, "b": 2}\n' > "$STATE/tiny.json"
node "$BIN" compress --file "$STATE/tiny.json" > "$STATE/tiny.out" 2>/dev/null
if cp "$STATE/tiny.json" "$STATE/tiny.want" && cmp -s "$STATE/tiny.want" "$STATE/tiny.out"; then ok "no marker on a payload that saves nothing"; else bad "marker grew a tiny payload"; fi

# A tmux capture of a coding-agent screen embeds test result lines; a right-aligned checkmark
# status row was trimmed to "✔ ..." and dropped as a passing test line (2026-12-28 log pass).
python3 - "$STATE/pane.txt" <<'PY3'
import sys
rows = "\n".join("test result: ok. %d passed; 0 failed" % i for i in range(3))
passes = "\n".join("test suite::case_%d ... ok" % i for i in range(8))
ui = " " * 110 + "✔ Update i"
open(sys.argv[1], "w").write("\n".join([
    "Fri Dec 25 08:29:14 AM UTC 2026",
    ui,
    "  ● Bash(cargo test)",
    rows,
    passes,
    "  ✻ Worked for 5s",
]) + "\n")
PY3
node "$BIN" compress --file "$STATE/pane.txt" > "$STATE/pane.out" 2>/dev/null
if grep -q "✔ Update i" "$STATE/pane.out"; then ok "right-aligned checkmark status line survives"; else bad "checkmark status line elided"; fi
if grep -q "case_7" "$STATE/pane.out"; then bad "test pass rows not elided"; else ok "left-anchored pass rows still elided"; fi

# git log and git status were passthrough compressors: a long log saved nothing (2026-12-22).
python3 - "$STATE/gitlog.txt" <<'PY2'
import sys
lines=[]
for i in range(120):
    lines.append("commit %040x" % i)
    lines.append("Author: A <a@b>")
    lines.append("Date:   Mon Dec 22 00:00:00 2026 +0000")
    lines.append("    subject %d" % i)
    lines.append(" src/file%d.rs | 4 ++--" % i)
    lines.append("")
open(sys.argv[1],"w").write("\n".join(lines))
PY2
node "$BIN" compress --file "$STATE/gitlog.txt" > "$STATE/gitlog.out" 2>/dev/null
if [ "$(wc -c < "$STATE/gitlog.out")" -lt "$(wc -c < "$STATE/gitlog.txt")" ]; then ok "a long git log is compressed"; else bad "git log passed through"; fi
if head -1 "$STATE/gitlog.out" | grep -q "^commit "; then ok "the newest commit header survives a git log"; else bad "git log head lost"; fi
printf 'On branch main
nothing to commit
' > "$STATE/gitstatus.txt"
node "$BIN" compress --file "$STATE/gitstatus.txt" > "$STATE/gitstatus.out" 2>/dev/null
if cmp -s "$STATE/gitstatus.txt" "$STATE/gitstatus.out"; then ok "a short git status is untouched"; else bad "short git status rewritten"; fi

# The MCP proxy: compression, byte-exact expand, untouched non-text/error payloads,
# supervision (a dead upstream must answer its in-flight request) and the kill switch.
if timeout 300 node test/proxy.test.mjs; then ok "MCP proxy suite"; else bad "MCP proxy suite"; fi

printf '── %d passed, %d failed\n' "$pass" "$fail"
rm -rf "$STATE"
[ "$fail" -eq 0 ]
