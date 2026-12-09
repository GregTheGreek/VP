# Make your first request

Install VP, finish its setup page, pair one machine and make one request with the real key swapped in.

## Before you start

- **Broker:** an always-on Mac (macOS 11+) or Linux server with systemd, where no agents run.
- **Agent machine:** a different computer with Claude Code installed.

## 1. Install on the broker

Run this in the broker's terminal, so the real key stays off the agent machine; it downloads the newest signed release, then opens the setup page on a Mac or prints its link on Linux.

```sh
curl -fsSL https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh | sh
```

**Options**

- Flags, password managers and network choices: [install options](/install).

## 2. Finish the setup page

Follow the setup page on the broker until it reaches First machine; it adds your Anthropic key and chooses the network, so nothing secret goes through chat or a URL.

## 3. Pair the agent machine

Run the line the setup page shows in the agent machine's terminal, so that machine gets a placeholder instead of the key.

```text
Copy the pairing line from the setup page.
```

## 4. Make one request

On the setup page's First request step, grant the key to the machine. Then start Claude Code through VP on the agent machine and send one prompt; the setup page finishes when the broker swaps the real key in.

```sh
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp run -- claude
```

Next: [control access](/grants), [Claude Code and Codex](/integrations) or [troubleshoot setup](/help).
