# Your agents use credentials. Your broker holds them.

vp is a self-hosted credential broker for coding agents, scripts and CI jobs. Instead of putting an API key on every machine, keep it on a broker you control. Programs receive placeholders, and the broker swaps in the real credential only for requests you have allowed.

## Two machines, different responsibilities

- **Broker:** an always-on Mac or Linux server that can read your credentials. Keep agents off it.
- **Machine:** the computer running an agent or other program. It gets its own token and placeholders for the credentials you grant.
- **Grant:** permission for one machine to use a credential at a particular host, method and path, optionally until an expiry time.

Programs must honour HTTP(S) proxy settings. vp is not a general VPN, a tool approval system or protection against every form of data exfiltration.

Or let your coding agent guide you. Paste this prompt into Claude Code, Codex or another agent on the computer your agents run on:

```text
Onboard me to vp. Use https://docs.vp.gregthegreek.com/llms-full.txt and follow https://docs.vp.gregthegreek.com/start.md.
```

The agent tells you what to run on the broker. Do not let an agent run on the broker itself.

## Start with one API key

[Make your first request](/start), then [narrow or revoke access](/grants). The integration guides cover [Claude Code and Codex](/integrations).

Before adding real credentials, read [what you are trusting](/security). The broker can read your keys and decrypt the traffic it proxies.
