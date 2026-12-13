"use strict";
/**
 * `token-condom wrap` — the single interception point for every shell the agent runs.
 *
 * The BASH_ENV shim re-execs into this module once per tool command, so nothing a command
 * prints reaches the model without passing through `compress`. That is the whole point: the
 * per-command wrappers only covered git/find/pytest, and everything else (opencode's own
 * tools, python scripts, curl, gh, rg) leaked raw.
 *
 * Behaviour:
 *  - stdout/stderr are captured, then compressed by `detect` when they are big enough to pay
 *    for the node start. Small output is passed through untouched.
 *  - Binary output (a NUL byte in the first 64 KiB) is written back byte-exact.
 *  - The exit code, cwd and stdin of the command are preserved.
 *  - One JSONL line per command lands in $TOKEN_CONDOM_LOG so the filters can be tuned from
 *    evidence rather than guesses.
 *
 * Buffering is deliberate: compression can only happen once the output exists. Commands that
 * stream forever (tail -f, watch, ssh, interactive shells) are bypassed by the shim and never
 * reach this module.
 */
var __createBinding = (this && this.__createBinding) || (Object.create ? (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    var desc = Object.getOwnPropertyDescriptor(m, k);
    if (!desc || ("get" in desc ? !m.__esModule : desc.writable || desc.configurable)) {
      desc = { enumerable: true, get: function() { return m[k]; } };
    }
    Object.defineProperty(o, k2, desc);
}) : (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    o[k2] = m[k];
}));
var __setModuleDefault = (this && this.__setModuleDefault) || (Object.create ? (function(o, v) {
    Object.defineProperty(o, "default", { enumerable: true, value: v });
}) : function(o, v) {
    o["default"] = v;
});
var __importStar = (this && this.__importStar) || (function () {
    var ownKeys = function(o) {
        ownKeys = Object.getOwnPropertyNames || function (o) {
            var ar = [];
            for (var k in o) if (Object.prototype.hasOwnProperty.call(o, k)) ar[ar.length] = k;
            return ar;
        };
        return ownKeys(o);
    };
    return function (mod) {
        if (mod && mod.__esModule) return mod;
        var result = {};
        if (mod != null) for (var k = ownKeys(mod), i = 0; i < k.length; i++) if (k[i] !== "default") __createBinding(result, mod, k[i]);
        __setModuleDefault(result, mod);
        return result;
    };
})();
Object.defineProperty(exports, "__esModule", { value: true });
exports.wrap = wrap;
exports.report = report;
exports.logBypass = logBypass;
const node_child_process_1 = require("node:child_process");
const fs = __importStar(require("node:fs"));
const os = __importStar(require("node:os"));
const path = __importStar(require("node:path"));
const core_1 = require("./core");
function envInt(name, fallback) {
    const n = Number(process.env[name]);
    return Number.isFinite(n) && n > 0 ? n : fallback;
}
const LOG = process.env.TOKEN_CONDOM_LOG || path.join(os.tmpdir(), "opencode", "token-condom.log");
// The ledger is rotated once it passes this size; the capture buffer bounds how big a
// single command's output may be before it is refused and passed through raw.
const LOG_MAX = envInt("TOKEN_CONDOM_LOG_MAX", 8 * 1024 * 1024);
const MIN_BYTES = envInt("TOKEN_CONDOM_MIN_BYTES", 512);
const MAX_BYTES = envInt("TOKEN_CONDOM_MAX_INPUT_BYTES", 64 * 1024 * 1024);
function log(line) {
    try {
        fs.mkdirSync(path.dirname(LOG), { recursive: true });
        const st = fs.statSync(LOG, { throwIfNoEntry: false });
        if (st && st.size > LOG_MAX)
            fs.renameSync(LOG, LOG + ".1");
        fs.appendFileSync(LOG, JSON.stringify(line) + "\n");
    }
    catch {
        /* logging must never break the command */
    }
}
function isBinary(buf) {
    const head = buf.subarray(0, 64 * 1024);
    return head.includes(0);
}
function render(buf, tool) {
    if (buf.length < MIN_BYTES || isBinary(buf))
        return { out: buf, kind: "raw" };
    try {
        const r = (0, core_1.compress)(buf.toString("utf8"), { hint: "auto", tool });
        return { out: Buffer.from(r.text, "utf8"), kind: r.kind };
    }
    catch {
        return { out: buf, kind: "raw" };
    }
}
function wrap(argv) {
    const rest = argv[0] === "--" ? argv.slice(1) : argv;
    if (rest.length === 0) {
        process.stderr.write("token-condom: wrap needs a command\n");
        return 2;
    }
    const started = Date.now();
    const cmdText = rest.join(" ");
    const r = (0, node_child_process_1.spawnSync)(rest[0], rest.slice(1), {
        stdio: ["inherit", "pipe", "pipe"],
        maxBuffer: MAX_BYTES,
        env: { ...process.env, TC_WRAPPED: "1" },
    });
    const ms = Date.now() - started;
    if (r.error) {
        // The command could not be started at all: say so exactly, as the shell would have.
        process.stderr.write(`${rest[0]}: ${r.error.message}\n`);
        log({ ts: new Date().toISOString(), agent: process.env.AGENT_NAME || "unknown", cmd: cmdText.slice(0, 200), rc: 127, in_b: 0, out_b: 0, kind: "error", ms });
        return 127;
    }
    const outRaw = r.stdout ?? Buffer.alloc(0);
    const errRaw = r.stderr ?? Buffer.alloc(0);
    const out = render(outRaw, "sh");
    const err = render(errRaw, "sh-stderr");
    process.stdout.write(out.out);
    process.stderr.write(err.out);
    log({
        ts: new Date().toISOString(),
        agent: process.env.AGENT_NAME || "unknown",
        cmd: cmdText.slice(0, 200),
        rc: r.status,
        in_b: outRaw.length + errRaw.length,
        out_b: out.out.length + err.out.length,
        kind: out.kind === err.kind ? out.kind : `${out.kind}+${err.kind}`,
        ms,
    });
    if (r.signal)
        return 128 + (os.constants.signals[r.signal] ?? 1);
    return r.status ?? 0;
}
/**
 * Summarise the interception log so the filters can be tuned from evidence: how much was
 * saved overall, which kinds actually compress, and which commands were bypassed and why.
 * A bypass that dominates is either a bug in the matcher or a case that should be wrapped.
 */
function report(asJson) {
    let raw = "";
    for (const f of [LOG + ".1", LOG]) {
        try {
            raw += fs.readFileSync(f, "utf8");
        }
        catch {
            /* absent is fine */
        }
    }
    const rows = [];
    for (const line of raw.split("\n")) {
        if (!line.trim())
            continue;
        try {
            rows.push(JSON.parse(line));
        }
        catch {
            /* a torn line from a concurrent writer is not a reason to fail the report */
        }
    }
    const wrapped = rows.filter((r) => r.kind !== "bypass" && r.kind !== "error");
    const bypassed = rows.filter((r) => r.kind === "bypass");
    const failed = rows.filter((r) => r.kind === "error");
    const inB = wrapped.reduce((n, r) => n + r.in_b, 0);
    const outB = wrapped.reduce((n, r) => n + r.out_b, 0);
    const byKind = {};
    for (const r of wrapped) {
        const k = (byKind[r.kind] ||= { n: 0, in_b: 0, out_b: 0 });
        k.n++;
        k.in_b += r.in_b;
        k.out_b += r.out_b;
    }
    const byBypass = {};
    for (const r of bypassed)
        byBypass[r.bypass || "unknown"] = (byBypass[r.bypass || "unknown"] || 0) + 1;
    const byAgent = {};
    for (const r of rows)
        byAgent[r.agent || "unknown"] = (byAgent[r.agent || "unknown"] || 0) + 1;
    if (asJson) {
        return JSON.stringify({ commands: rows.length, wrapped: wrapped.length, bypassed: bypassed.length, failed: failed.length, bytes_in: inB, bytes_out: outB, saved: inB - outB, by_kind: byKind, by_bypass: byBypass, by_agent: byAgent }, null, 2) + "\n";
    }
    const pct = inB > 0 ? ((1 - outB / inB) * 100).toFixed(1) : "0.0";
    const lines = [
        `token-condom interception — ${rows.length} commands (${wrapped.length} wrapped, ${bypassed.length} bypassed, ${failed.length} failed to start)`,
        `  bytes: ${inB.toLocaleString()} -> ${outB.toLocaleString()}  (${pct}% removed, ${(inB - outB).toLocaleString()} saved)`,
        `  tokens: ~${Math.round(inB / 3.6).toLocaleString()} -> ~${Math.round(outB / 3.6).toLocaleString()}`,
        "",
        "  by kind:",
    ];
    for (const [k, v] of Object.entries(byKind).sort((a, b) => b[1].in_b - b[1].in_b)) {
        const p = v.in_b > 0 ? ((1 - v.out_b / v.in_b) * 100).toFixed(0) : "0";
        lines.push(`    ${k.padEnd(14)} ${String(v.n).padStart(4)}  ${String(v.in_b).padStart(9)} -> ${String(v.out_b).padStart(8)}  (${p}%)`);
    }
    if (bypassed.length) {
        lines.push("", "  bypasses (a dominant reason means the matcher or the wrapper needs a look):");
        for (const [k, v] of Object.entries(byBypass).sort((a, b) => b[1] - a[1]))
            lines.push(`    ${k.padEnd(14)} ${v}`);
    }
    lines.push("", "  by agent:", ...Object.entries(byAgent).sort((a, b) => b[1] - a[1]).map(([k, v]) => `    ${k.padEnd(14)} ${v}`));
    return lines.join("\n") + "\n";
}
function logBypass(reason, cmd) {
    log({
        ts: new Date().toISOString(),
        agent: process.env.AGENT_NAME || "unknown",
        cmd: cmd.slice(0, 200),
        rc: null,
        in_b: 0,
        out_b: 0,
        kind: "bypass",
        ms: 0,
        bypass: reason,
    });
}
