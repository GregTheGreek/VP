# Give a coding agent API keys without handing them over

A coding agent such as Claude Code or Codex needs API keys to call models and services. Whatever key sits on the agent's machine, the agent, the tools it runs and anyone who takes over that machine can read. This page compares the common ways to give an agent keys by what ends up on its machine, what each covers and what you have to trust.

## The options at a glance

| Approach | What the agent's machine holds | What it covers | What you trust |
| --- | --- | --- | --- |
| Env file or sandbox settings | The real key | Everything | Every machine and service the key was copied to |
| Read from a password manager at start | The real key, in the program's environment while it runs | Everything | The agent's machine while the program runs |
| LLM gateway, such as Tailscale Aperture | No provider key | Model calls, and the connectors you set up | The gateway, which holds the provider keys |
| Tool platform over MCP, such as Executor | The agent sees no key; in local mode the platform and its key store usually run on the same machine | Calls made by its tools | The platform, which holds the keys |
| Credential broker: VP | A placeholder that works only from that machine | Any HTTP(S) from programs that honour proxy settings | Your broker, which reads the keys and decrypts the traffic it proxies |

## Copying keys around

The usual way is to paste the key into an env file, a sandbox's settings or a CI secret. It works everywhere, but the same key ends up in a dozen places, every new box means doing it again, and anything on those machines can read it. Rotating it means finding every copy.

## Reading the key at start

For one person with one key on one machine, this is the simplest choice: a script reads the key from your password manager when the program starts. The key no longer sits in a file, but the program, and the agent driving it, still holds the real value while it runs and can print or send it.

## Gateways and tool platforms

An LLM gateway such as [Tailscale Aperture](https://tailscale.com/docs/aperture/what-is-aperture) keeps provider keys on the gateway, and clients point their base URL at it. It covers model calls and the connectors you configure, and adds model routing, usage tracking and spending limits. A tool platform such as Executor holds your credentials and gives agents tools over MCP; the agent calls a tool and never sees the credential. Both keep keys away from the agent for the traffic they handle, though Executor's local mode usually keeps its key store on the agent's machine. Traffic that does not go through them still needs a key of its own.

## A credential broker

VP leaves each key in your password manager: 1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, or AWS Secrets Manager. A broker you host, on an always-on Mac or Linux computer apart from your agents, reads it from there.

1. You grant a machine one secret for given hosts, methods and paths, optionally until an expiry.
2. A program on that machine gets a placeholder in the variable it reads, never the real key.
3. Its requests go through the broker, which swaps in the real key only for requests the grant allows and logs each swap and refusal.
4. Revoking the grant stops the placeholder working. The key itself never moved.

The client keeps its usual API URL, so Claude Code, Codex, curl, SDKs and scripts work unchanged under `vp run`. See [how to set it up](/start) and [how to scope and revoke access](/grants).

## When VP is not the right fit

- **One key on one machine.** Reading it from your password manager at start is simpler, and there is no broker to run.
- **You only need model calls with usage and spending limits.** An LLM gateway does that; VP does not.
- **Programs that ignore proxy settings.** They go direct with only a placeholder, so they fail.
- **You cannot trust one more machine.** The broker reads every key it holds and the content of the requests it swaps keys into, and while it is down every request that needs a key fails. Read [what you are trusting](/security) first.

## The detailed comparison

The [full comparison of VP, Executor and Tailscale Aperture](https://github.com/GregTheGreek/VP/blob/main/docs/comparison.md) covers where each keeps the secret, where the swap happens, access control, coverage and failure cases, with a source for every claim about the other products.
