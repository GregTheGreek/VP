import assert from "node:assert/strict";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { SSEClientTransport } from "@modelcontextprotocol/sdk/client/sse.js";

const mode = process.argv[2];
const placeholder = process.env.MCP_TOKEN;
assert.match(placeholder, /^ph_/);
const headers = { Authorization: `Bearer ${placeholder}` };
const transport = mode === "http"
  ? new StreamableHTTPClientTransport(new URL("https://httpbin.org/mcp"), { requestInit: { headers } })
  : new SSEClientTransport(new URL("https://httpbin.org/sse"), { requestInit: { headers } });
const client = new Client({ name: "vp-mcp-check", version: "1" });
try {
  await client.connect(transport);
  assert.deepEqual((await client.listTools()).tools.map(t => t.name), ["echo"]);
  const start = performance.now();
  const progress = [];
  const result = await client.callTool({ name: "echo", arguments: { ticks: 64 } }, undefined, {
    timeout: 90000,
    onprogress: p => progress.push({ ...p, ms: performance.now() - start }),
  });
  const elapsed = performance.now() - start;
  assert.equal(result.isError, false);
  assert.equal(result.content[0].text, `echo:${placeholder}`);
  assert.equal(progress.length, 64);
  for (const [i, p] of progress.entries()) {
    assert.equal(p.progress, i + 1);
    assert.equal(p.message, "x".repeat(8193) + placeholder + ":" + i);
  }
  assert.ok(elapsed >= 32000, `stream ended too early: ${elapsed}`);
  assert.ok(progress[0].ms < elapsed - 25000, "proxy buffered the stream until completion");
  console.log(JSON.stringify({ transport: mode, progress: progress.length, first_ms: Math.round(progress[0].ms), elapsed_ms: Math.round(elapsed), restored: true }));
} finally {
  await client.close();
}
