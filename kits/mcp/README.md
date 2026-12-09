# Remote MCP with placeholders

MCP does not need a vp gateway or a tool catalog. A remote MCP server's header credential is an ordinary vp grant. The MCP client gets a placeholder, vp injects the credential only on the granted host and paths, and `swap_back` restores a literal credential in the response to its placeholder, including across streamed writes.

## Streamable HTTP

On the broker, using a secret already added as `mcp-token`:

```sh
vp grant mcp-token --machine laptop --var MCP_TOKEN --host mcp.example.com --header Authorization --method GET --method POST --method DELETE --path /mcp
```

Use the server's actual path. GET supports the optional server event stream, POST carries JSON-RPC, and DELETE permits session termination for stateful servers; omit DELETE if the server does not use it. vp path rules do not restrict which JSON-RPC tools can be invoked. Use the upstream account's permissions or the gateway's policies for that.

For Claude Code, put this in the project's `.mcp.json`, then start `vp run -- claude`:

```json
{
  "mcpServers": {
    "remote": {
      "type": "http",
      "url": "https://mcp.example.com/mcp",
      "headers": { "Authorization": "Bearer ${MCP_TOKEN}" }
    }
  }
}
```

`${MCP_TOKEN}` is Claude Code's environment expansion, not a literal header value and not a real token. Keep only that reference in configuration. If the workspace has a `vp.schema`, include a `MCP_TOKEN proxy` row. Other clients must likewise read the variable and honor vp's proxy and CA settings. Starting a client that was already running outside `vp run` does not change that client's environment.

## Legacy HTTP + SSE

Legacy SSE has two addresses: a GET event stream, and the POST endpoint announced by its `endpoint` event. Both must be allowed and authenticated. For a server that announces `/messages?sessionId=…`:

```sh
vp grant mcp-token --machine laptop --var MCP_TOKEN --host mcp.example.com --header Authorization --method GET --method POST --path /sse --path '/messages*'
```

Use the server's actual endpoint prefix, not a host wildcard. In the Claude Code configuration above, change `type` to `sse` and `url` to `https://mcp.example.com/sse`, keeping the header. Start it under `vp run` too. These client configuration examples are recipes; the automated check runs the real MCP SDK rather than Claude Code.

With MCP JavaScript SDK 1.32.2, `requestInit.headers` supplies authentication to both the EventSource GET and the POST endpoint; no custom fetch wrapper is needed. Streamable HTTP uses the same option. See [check.js](check.js) for the executable example. If another client's EventSource implementation does not inherit its POST headers, configure its GET headers too; authenticating only one endpoint is insufficient.

## Executor local mode

Tested on Linux x86_64 with **Executor 1.6.11** (MIT, npm's stable `executor`, not the separate 2.x beta), Node.js **26.13.1 and 22.23.5**, and MCP SDK **1.32.2**. The lockfile pins the test dependencies, including Executor's native platform binary.

Install these dependencies from the repository root, then start the foreground local server on the enrolled machine:

```sh
npm ci --prefix kits/mcp
vp run -- kits/mcp/node_modules/.bin/executor web --foreground --hostname 127.0.0.1 --port 4788
```

Use Executor's local dashboard to add a remote MCP integration with its URL, the explicit transport (`streamable-http` or `sse`), and header authentication (`Authorization`, prefix `Bearer `). Connect an account whose value is the **vp placeholder** obtained from `MCP_TOKEN` under `vp run`, not the provider's credential and not the unexpanded text `$MCP_TOKEN`. Executor stores that placeholder through its own credential provider and resolves it when calling the tool; vp then swaps it for the broker-held credential. That is the two-layer resolution: Executor account → vp placeholder → upstream credential. Executor's connection metadata does not return the account value.

The automated check does exactly that through Executor's local HTTP API, invokes an actual tool through its code execution API, and asserts the returned echo is the original vp placeholder. Both remote transports pass. Executor's bundled runtime honors the proxy and CA environment provided by `vp run` in this version; no insecure TLS setting or fetch wrapper was needed. The server runs only in the test orb, with a fresh data directory and a public dummy local API token; there is no cloud login, real credential, or service installation.

Start the server itself under vp, not just `executor call` against an existing daemon. The long-lived server makes the outbound calls and must inherit the environment. The recipe deliberately uses `web --foreground`, not `executor install`, which installs an OS service outside this process's lifetime. Keep the local listener on loopback; vp does not authenticate local clients to Executor or replace Executor's own authentication and policies.

## Reproduce and inspect

```sh
VP_NO_SUDO=1 tests/e2e.sh openbao proxy grants mcp
```

The `mcp` section installs from this lockfile and starts a separate real iron-proxy instance pointed at `tests/fakes/mcp-upstream.py`, a TLS-only MCP stand-in. It accepts CONNECT only for `httpbin.org:443` and never forwards to the internet. The normal smoke upstream, configuration template and broker code are unchanged. The stand-in checks the actual Authorization header against the dummy vault value and writes only its hash and authentication verdict to a request ledger.

- Each SDK transport initializes, lists `echo`, and calls it with 64 progress notifications over more than 32 seconds. Every notification carries more than 8 KiB and the dummy credential, deliberately split halfway across flushed writes. The client asserts every byte, order, final placeholder echo, and delivery at least 25 seconds before EOF. A fully buffered response fails.
- An outside-path call is denied before reaching the stand-in. Removing vp's CA makes the same endpoint fail certificate verification.
- Executor creates separate account-backed integrations for Streamable HTTP and SSE, resolves their saved placeholders, and invokes both through its execution API. The upstream must authenticate its requests; the tool outputs must contain only the placeholders.
- The broker credential must be absent from all client output, Executor's database and files, the proxy log and the request ledger. The normal leak sweep also runs. Fixture processes and grants are removed on exit.

Evidence is under `tests/.state/mcp/`: `http.json` and `sse.json` have first-event and completion timing, `executor-result.json` records both transports and the credential provider, `ledger.jsonl` holds upstream verdicts, and `proxy.log` holds the real proxy's request records. `tests/.state/e2e/openbao.log` has the check verdicts. These are local test outputs, not shipped data.

## Limits and unverified cases

- This tests MCP against a local protocol stand-in, not a live provider, Claude Code's UI, or Executor Cloud. Executor 2.x, desktop packages, other operating systems and other Node releases are not covered. The SDK check relies on a Node release that supports `NODE_USE_ENV_PROXY`; do not assume Node 20 honors it.
- The fixture implements stateless Streamable HTTP and legacy SSE. Stateful session resumption, event replay, reconnect after disconnection, OAuth discovery and browser callbacks are not covered. Servers using OAuth need the separate OAuth recipe, not a bearer placeholder pasted into an OAuth browser flow.
- The check proves streams longer than 32 seconds, not an hours-long soak. Grants authorize each HTTP request; it does not prove that revocation or expiry cuts off a response already streaming. Reconnects and later POSTs must authenticate again.
- `swap_back` restores literal credential bytes, including across chunk boundaries. It is not a general data-loss-prevention filter: transformed, partially masked or encoded credentials, and unrelated secrets returned by tools, are not proven safe by this check. Executor can retain placeholders and tool output on disk, so grant scope and expiry still matter.
- Placeholder injection requires traffic to traverse vp with TLS verification enabled. A remote gateway outside this machine cannot use its local relay, and a client that ignores proxy settings is not protected merely because its configuration contains a placeholder.
