#!/usr/bin/env node
"use strict";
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
/**
 * token-condom proxy MCP server (stdio, JSON-RPC 2.0, zero dependencies).
 *
 * Why this exists (owner, 2026-12-11): "have the entire compactor and everything route thru
 * token condom". The shell side of token-condom already wraps every command through
 * `$BASH_ENV`, but MCP traffic never touches it: tool-call-compactor had its own cruder
 * truncator, and the compactor even ran with TOKEN_CONDOM=0 in its command line.
 *
 * Transparent by design: requests, notifications, tool schemas (tools/list), initialize and
 * error replies go through byte-exact, in order. Only the *text blocks of a successful tool
 * result* are rewritten, and only when core.compress() proves it saved tokens. Everything
 * else — images, audio, structuredContent, isError payloads, malformed lines — is untouched,
 * so a broken upstream still breaks loudly instead of being silently "compressed".
 *
 * The proxy is a process supervisor as well as a filter:
 *   - stdin backpressure pauses the client rather than buffering a payload in memory;
 *   - a slow client pauses the upstream reader instead of growing its queue;
 *   - upstream exit is propagated, and any request still in flight gets a JSON-RPC error,
 *     so the caller never hangs on a dead server;
 *   - SIGINT/SIGTERM/SIGHUP are forwarded to the child before the proxy exits.
 *
 * Usage:
 *   token-condom-proxy -- <command> [args...]
 *   token-condom-proxy --label compactor -- node .../entry.js serve --config ...
 */
const child_process_1 = require("child_process");
const readline_1 = require("readline");
const core = __importStar(require("./core"));
const DEFAULT_MIN_BYTES = 512;
const MARKER = "[token-condom:";
const PROXY_ERROR = -32000;
function parseArgs(argv) {
    const rest = argv.slice(2);
    let label = "mcp";
    let index = 0;
    while (index < rest.length) {
        const arg = rest[index];
        if (arg === "--") {
            index += 1;
            break;
        }
        if (arg === "--label") {
            label = rest[index + 1] || label;
            index += 2;
            continue;
        }
        break;
    }
    return { label, command: rest.slice(index) };
}
function minBytes() {
    const raw = Number(process.env.TOKEN_CONDOM_MIN_BYTES);
    return Number.isFinite(raw) && raw >= 0 ? raw : DEFAULT_MIN_BYTES;
}
/**
 * Compress one text block. Returns the block unchanged when compression saved nothing, so
 * the wrapper stays byte-identical for source, prose, binaries and small payloads.
 *
 * Deliberately skipped:
 *   - non-text blocks (image/audio/resource) — rewriting them would corrupt the payload;
 *   - text that already carries a token-condom marker — re-compressing an elided result
 *     would nest refs and lose the expansion path;
 *   - any failure inside core.compress — a filter that throws is worse than no filter.
 */
function shrink(block, cfg) {
    const text = block.text;
    if (typeof text !== "string")
        return block;
    if (Buffer.byteLength(text, "utf8") < cfg.minBytes)
        return block;
    if (text.includes(MARKER))
        return block;
    let out;
    try {
        out = core.compress(text, { tool: cfg.label, agent: cfg.agent });
    }
    catch (error) {
        process.stderr.write(`token-condom-proxy: compress failed (${error.message}); passing the block through\n`);
        return block;
    }
    if (!out.ref || out.afterTokens >= out.beforeTokens || out.text === text)
        return block;
    return { ...block, text: out.text };
}
/** Rewrite a tool result in place. Returns true when anything changed. */
function rewrite(result, cfg) {
    if (!result || result.isError === true)
        return false;
    const content = result.content;
    if (!Array.isArray(content))
        return false;
    let changed = false;
    for (let index = 0; index < content.length; index += 1) {
        const block = content[index];
        if (!block || typeof block !== "object" || block.type !== "text")
            continue;
        const next = shrink(block, cfg);
        if (next !== block) {
            content[index] = next;
            changed = true;
        }
    }
    return changed;
}
/** JSON-RPC ids may be strings, numbers or (in theory) null; keep them distinguishable. */
function idKey(id) {
    return JSON.stringify(id);
}
function main() {
    const { label, command } = parseArgs(process.argv);
    if (command.length === 0) {
        process.stderr.write("token-condom-proxy: needs a command after --\n");
        return 2;
    }
    const cfg = {
        label,
        command,
        minBytes: minBytes(),
        agent: process.env.AGENT_NAME || "unknown",
    };
    const upstream = (0, child_process_1.spawn)(command[0], command.slice(1), {
        stdio: ["pipe", "pipe", "inherit"],
        env: { ...process.env, TOKEN_CONDOM: process.env.TOKEN_CONDOM || "1" },
    });
    if (!upstream.stdin || !upstream.stdout) {
        process.stderr.write("token-condom-proxy: upstream has no stdio pipes\n");
        return 1;
    }
    const pending = new Set();
    let shuttingDown = false;
    let upstreamGone = false;
    const write = (message) => {
        process.stdout.write(JSON.stringify(message) + "\n");
    };
    const failPending = (reason) => {
        for (const key of pending) {
            const id = JSON.parse(key);
            write({ jsonrpc: "2.0", id, error: { code: PROXY_ERROR, message: reason } });
        }
        pending.clear();
    };
    upstream.on("error", (error) => {
        process.stderr.write(`token-condom-proxy: cannot start upstream: ${error.message}\n`);
        failPending(`token-condom-proxy: upstream could not start: ${error.message}`);
        process.exitCode = 1;
        process.exit();
    });
    upstream.on("exit", (code, signal) => {
        upstreamGone = true;
        // Any request still open would hang the caller forever: answer it.
        failPending(`token-condom-proxy: upstream exited (${signal ? `signal ${signal}` : `code ${code}`}) before answering`);
        process.exitCode = code ?? (signal ? 1 : 0);
    });
    // A dead child's stdin raises EPIPE; that is the exit path talking, not a bug.
    upstream.stdin.on("error", (error) => {
        if (error.code !== "EPIPE") {
            process.stderr.write(`token-condom-proxy: upstream stdin: ${error.message}\n`);
        }
    });
    for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
        process.on(signal, () => {
            if (shuttingDown)
                return;
            shuttingDown = true;
            if (!upstreamGone)
                upstream.kill(signal);
            // The child's exit handler owns the exit code; do not race it out of existence.
            setTimeout(() => process.exit(1), 2000).unref();
        });
    }
    // client -> upstream, byte-exact, with backpressure.
    const clientIn = (0, readline_1.createInterface)({ input: process.stdin, crlfDelay: Infinity });
    clientIn.on("line", (line) => {
        if (upstreamGone)
            return;
        const ok = upstream.stdin.write(line + "\n");
        if (!ok) {
            process.stdin.pause();
            upstream.stdin.once("drain", () => process.stdin.resume());
        }
        if (!line)
            return;
        try {
            const message = JSON.parse(line);
            if (message && message.id !== undefined && message.id !== null && typeof message.method === "string") {
                pending.add(idKey(message.id));
            }
        }
        catch {
            /* not JSON: let the upstream decide what to do with it */
        }
    });
    process.stdin.on("end", () => {
        if (!upstreamGone)
            upstream.stdin.end();
    });
    // Kill switch mirrors the shell shim: TOKEN_CONDOM=0 makes this a plain supervisor, so a
    // payload that looks wrong can be inspected without unwiring the MCP command.
    const filtering = process.env.TOKEN_CONDOM !== "0";
    // upstream -> client, compressing only successful tool-result text, with backpressure.
    const upstreamOut = (0, readline_1.createInterface)({ input: upstream.stdout, crlfDelay: Infinity });
    upstreamOut.on("line", (line) => {
        if (!line)
            return;
        let message;
        try {
            message = JSON.parse(line);
        }
        catch {
            process.stdout.write(line + "\n");
            return;
        }
        if (message && message.id !== undefined && message.id !== null) {
            pending.delete(idKey(message.id));
            if (filtering && message.result)
                rewrite(message.result, cfg);
        }
        const ok = process.stdout.write(JSON.stringify(message) + "\n");
        if (!ok) {
            upstreamOut.pause();
            process.stdout.once("drain", () => upstreamOut.resume());
        }
    });
    upstreamOut.on("close", () => {
        if (!upstreamGone && !shuttingDown) {
            // stdout closed while the process lives: nothing more can arrive.
            process.stderr.write("token-condom-proxy: upstream stdout closed\n");
            upstream.kill("SIGTERM");
        }
    });
    return 0;
}
process.exitCode = main();
