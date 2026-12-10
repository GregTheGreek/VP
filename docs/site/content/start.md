# Make your first request

Install VP, finish its setup page, pair one machine and make one request with the real key swapped in.

## Before you start

- **Broker:** an always-on Mac (macOS 11+) or Linux server with systemd, where no agents run.
- **Agent machine:** a different computer with Claude Code installed.

## 1. Install on the broker

Run this in the broker's terminal, so the real key stays off the agent machine; it downloads the newest signed release, then opens the setup page on a Mac or prints its link on Linux.

```sh
curl -fsSL https://vp.gregthegreek.com/install | sh
```

**Options**

- Flags, password managers and network choices: [install options](/install).

## 2. Finish the setup page

Follow the setup page on the broker until it reaches Pair a machine; it adds your Anthropic key and chooses the network, so nothing secret goes through chat or a URL.

## 3. Pair the agent machine

On the setup page, pick the agent machine from the list of machines on your tailnet, or type its name and address. Then run the pairing line the page shows in a terminal on that machine, and type the one-time code the page shows at its hidden prompt.

```text
Copy the pairing line from the setup page.
```

**Options**

- The line has your broker's address, and on a public broker its certificate pin.
- The line installs VP, which may ask for your password for sudo, and ends with `vp is set up: this is machine laptop`. The setup page then shows the machine as paired.
- The code works once, only from that machine, for an hour. Run the line yourself, not through an agent, so the code stays out of its transcript.
- Pairing grants nothing: the machine gets its own token and no key until you grant one in the next step.
- Already installed: run `vp pair` there instead.

## 4. Make one request

On the setup page's First request step, grant the key to the machine. Then start Claude Code through VP on the agent machine and send one prompt; the setup page finishes when the broker swaps the real key in.

```sh
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp run -- claude
```

Next: [control access](/grants), [Claude Code and Codex](/integrations) or [troubleshoot setup](/help).
