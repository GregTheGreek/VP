# Claude Code and Codex

These integrations use API keys through the broker. Subscription-account sign-ins are separate and are not managed by VP. Enroll the machine and grant the matching provider before starting the harness.

## Claude Code

With the Anthropic grant from [First request](/start), run on the agent machine:

```sh
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp run -- claude
```

Accept the key it finds. The environment holds a placeholder, not the real API key. Other unrelated credentials already present on the machine are not made safe merely by starting a program under VP.

## Codex

Save an OpenAI API key in your password manager. On the broker, add it by its reference and grant it:

```sh
vp secret add openai op:op://<vault>/<item>/<field>
vp grant openai --machine laptop --provider openai
```

On the agent machine, merge the following into `~/.codex/config.toml` without replacing other configuration:

```toml
[model_providers.openai-vp]
name = "OpenAI through vp"
base_url = "https://api.openai.com/v1"
env_key = "OPENAI_API_KEY"
wire_api = "responses"
```

Then start Codex on that machine:

```sh
vp run -- codex -c model_provider=openai-vp
```

Check the broker's audit output and the provider's response. A successful proxy swap alone does not prove a successful model call.

## Other HTTP clients

Programs must honour the proxy and CA settings supplied by VP. An unsupported client may connect directly with a placeholder and fail. Do not work around that by copying a real key onto the machine; investigate the client's proxy support instead.

If access fails, use [Troubleshooting](/help). Before adding another integration, review its credential handling against [Trust and limits](/security).
