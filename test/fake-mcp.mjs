#!/usr/bin/env node
/**
 * Deterministic fake MCP server for test/proxy.test.mjs.
 * Speaks just enough JSON-RPC to exercise the proxy's filter and supervisor paths.
 */
import { createInterface } from "readline";

const BIG = Array.from({ length: 600 }, (_, i) => {
  const mm = String(i % 60).padStart(2, "0");
  return `2026-12-11T16:${mm}:${mm}.123Z INFO  http: GET /health 200 1ms`;
}).join("\n") + "\n2026-12-11T16:59:59.000Z ERROR http: GET /api/orders 500 42ms";

function emit(message) {
  process.stdout.write(JSON.stringify(message) + "\n");
}

createInterface({ input: process.stdin, crlfDelay: Infinity }).on("line", (line) => {
  if (!line) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    emit({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } });
    return;
  }
  const id = msg.id ?? null;
  if (msg.method === "initialize") {
    emit({ jsonrpc: "2.0", id, result: { protocolVersion: "2025-06-18", capabilities: {}, serverInfo: { name: "fake", version: "1" } } });
    return;
  }
  if (msg.method === "tools/list") {
    emit({ jsonrpc: "2.0", id, result: { tools: [{ name: "call", description: "fake", inputSchema: { type: "object", properties: {} } }] } });
    return;
  }
  if (msg.method !== "tools/call") {
    emit({ jsonrpc: "2.0", id, error: { code: -32601, message: "no such method" } });
    return;
  }
  const which = msg.params?.arguments?.which;
  const base = { jsonrpc: "2.0", id };
  if (which === "big") {
    emit({ ...base, result: { content: [{ type: "text", text: BIG }] } });
  } else if (which === "small") {
    emit({ ...base, result: { content: [{ type: "text", text: "ok" }] } });
  } else if (which === "image") {
    emit({ ...base, result: { content: [{ type: "image", data: "AAAB", mimeType: "image/png" }] } });
  } else if (which === "error") {
    emit({ ...base, result: { isError: true, content: [{ type: "text", text: BIG }] } });
  } else if (which === "raw") {
    process.stdout.write("this is not json\n");
  } else if (which === "crash") {
    process.exit(3);
  } else if (which === "echo") {
    emit({ ...base, result: { content: [{ type: "text", text: JSON.stringify(msg.params?.arguments ?? null) }] } });
  } else {
    emit({ ...base, result: { content: [{ type: "text", text: "unknown" }] } });
  }
});
