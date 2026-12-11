#!/usr/bin/env node
/**
 * token-condom proxy tests: the filter must save bytes without ever lying about content,
 * and the supervisor must never leave a caller hanging on a dead server.
 *
 * Run by test/run.sh; prints one line per check and exits non-zero on the first failure count.
 */
import { spawn, spawnSync } from "child_process";
import { mkdtempSync, mkdirSync } from "fs";
import { tmpdir } from "os";
import path from "path";
import * as core from "../dist/core.js";

const ROOT = new URL("..", import.meta.url).pathname;
const STATE = mkdtempSync(path.join(tmpdir(), "tcproxy-"));
process.env.TOKEN_CONDOM_STATE = STATE;

let pass = 0;
const failures = [];
const ok = (name) => {
  pass += 1;
  console.log(`  ok   ${name}`);
};
const bad = (name, detail) => {
  failures.push(name);
  console.log(`  FAIL ${name}${detail ? `: ${detail}` : ""}`);
};

/** Drive one proxy instance over a fake server; returns the replies by request id. */
function drive(steps, env = {}) {
  return new Promise((resolve) => {
    const proxy = spawn("node", [path.join(ROOT, "dist/proxy.js"), "--label", "test", "--", "node", path.join(ROOT, "test/fake-mcp.mjs")], {
      cwd: ROOT,
      env: { ...process.env, TOKEN_CONDOM_STATE: STATE, ...env },
    });
    const replies = new Map();
    const raw = [];
    let buffer = "";
    proxy.stdout.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      let nl;
      while ((nl = buffer.indexOf("\n")) !== -1) {
        const line = buffer.slice(0, nl);
        buffer = buffer.slice(nl + 1);
        raw.push(line);
        try {
          const message = JSON.parse(line);
          replies.set(JSON.stringify(message.id), message);
        } catch {
          raw.push(`RAW:${line}`);
        }
      }
    });
    proxy.on("exit", (code) => resolve({ replies, raw, code }));
    let i = 0;
    const sendNext = () => {
      if (i >= steps.length) {
        proxy.stdin.end();
        return;
      }
      const step = steps[i++];
      proxy.stdin.write(JSON.stringify(step) + "\n");
      setTimeout(sendNext, step.wait ?? 120);
    };
    sendNext();
  });
}

const call = (id, which, extra = {}) => ({
  jsonrpc: "2.0",
  id,
  method: "tools/call",
  params: { name: "call", arguments: { which, ...extra } },
});

// --- handshake is byte-exact, and nothing small is touched -------------------------------
{
  const { replies } = await drive([
    { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
    call(3, "small"),
  ]);
  const init = replies.get("1");
  if (init?.result?.serverInfo?.name === "fake") ok("initialize passes through untouched");
  else bad("initialize broken", JSON.stringify(init));
  if (replies.get("2")?.result?.tools?.[0]?.name === "call") ok("tools/list passes through untouched");
  else bad("tools/list broken");
  const small = replies.get("3");
  if (small?.result?.content?.[0]?.text === "ok") ok("a small result is untouched");
  else bad("small result changed", JSON.stringify(small));
}

// --- a big log is compressed, and expand restores it byte-exactly ------------------------
{
  const { replies } = await drive([call(10, "big")]);
  const text = replies.get("10")?.result?.content?.[0]?.text ?? "";
  const marker = /\[token-condom: log, (\d+)[^\d\s]+(\d+) tok/.exec(text);
  const ref = /token-condom expand ([a-f0-9]{16})/.exec(text);
  if (marker && Number(marker[2]) < Number(marker[1]) / 4) ok(`big log compressed ${marker[1]} -> ${marker[2]} tokens`);
  else bad("big log not compressed", text.slice(0, 120));
  if (ref) {
    const expanded = spawnSync("node", [path.join(ROOT, "dist/cli.js"), "expand", ref[1], "--stdout"], {
      env: { ...process.env, TOKEN_CONDOM_STATE: STATE },
      maxBuffer: 32 * 1024 * 1024,
    });
    const expected = Array.from({ length: 600 }, (_, i) => {
      const mm = String(i % 60).padStart(2, "0");
      return `2026-12-11T16:${mm}:${mm}.123Z INFO  http: GET /health 200 1ms`;
    }).join("\n") + "\n2026-12-11T16:59:59.000Z ERROR http: GET /api/orders 500 42ms";
    if (expanded.stdout.toString("utf8").trimEnd() === expected) ok("expand is byte-exact through the proxy");
    else bad("expand mismatch", expanded.stderr?.toString?.().slice(0, 200));
  } else {
    bad("no expand ref in the compressed result");
  }
}

// --- content the proxy must never rewrite -----------------------------------------------
{
  const { replies } = await drive([call(20, "image"), call(21, "error"), call(22, "raw")]);
  const image = replies.get("20")?.result?.content?.[0];
  if (image?.type === "image" && image?.data === "AAAB") ok("image blocks are untouched");
  else bad("image block rewritten", JSON.stringify(image));

  const errorText = replies.get("21")?.result?.content?.[0]?.text ?? "";
  if (replies.get("21")?.result?.isError === true && !errorText.includes("[token-condom:")) ok("isError results are untouched");
  else bad("an error result was compressed", errorText.slice(0, 120));
}

// --- malformed upstream output is forwarded, not swallowed ------------------------------
{
  const { raw } = await drive([call(30, "raw")]);
  if (raw.includes("RAW:this is not json")) ok("a non-JSON upstream line is forwarded verbatim");
  else bad("non-JSON line was dropped");
}

// --- a dying upstream answers the request that was in flight ----------------------------
{
  const { replies, code } = await drive([call(40, "crash"), { jsonrpc: "2.0", id: 41, method: "tools/list", wait: 100 }]);
  const reply = replies.get("40");
  if (reply?.error && /exited/.test(reply.error.message)) ok("a dead upstream produces a JSON-RPC error, not a hang");
  else bad("pending request left unanswered", JSON.stringify(reply));
  if (code === 3) ok("upstream exit code is propagated (3)");
  else bad(`exit code not propagated (got ${code})`);
}

// --- requests reach the upstream unchanged ----------------------------------------------
{
  const payload = { which: "echo", nested: { a: [1, 2, 3] }, unicode: "üñï" };
  const { replies } = await drive([call(50, "echo", payload)]);
  const echoed = JSON.parse(replies.get("50")?.result?.content?.[0]?.text ?? "{}");
  const expected = JSON.stringify(payload);
  if (JSON.stringify(echoed) === expected) ok("request arguments arrive byte-identical");
  else bad("arguments altered", JSON.stringify(echoed));
}

// --- the kill switch is honoured so a debugging session can bypass it --------------------
{
  const { replies } = await drive([call(60, "big")], { TOKEN_CONDOM: "0" });
  const text = replies.get("60")?.result?.content?.[0]?.text ?? "";
  if (!text.includes("[token-condom:")) ok("TOKEN_CONDOM=0 disables compression");
  else bad("kill switch ignored");
}

console.log(`  → ${pass} proxy checks passed, ${failures.length} failed`);
process.exit(failures.length === 0 ? 0 : 1);
