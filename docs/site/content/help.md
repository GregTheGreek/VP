# Troubleshooting

Start on the agent machine:

```sh
vp check --json
```

The result includes an overall status and a next step for each failed check. On the broker, `vp check` checks its own setup instead. Do not share the full output without reviewing it for private details.

## The machine has no token

Run `vp pair` in your own terminal on the machine and enter a fresh enrollment code from the broker. Do not paste it into chat. If the machine was revoked, ask the owner to re-enroll it rather than reusing its old token.

## The broker cannot be reached

Check that the broker is awake and its services are running. If using Tailscale, check that both computers are connected to the intended tailnet. A broker outage does not require copying the credential to the agent machine.

## Pairing times out

Check the broker's firewall or NAT forwarding for TCP 8080 and 9094, or use Tailscale. The installer's `vp-setup: ok` line and its `ports-unchecked` warning do not test whether another computer can reach the broker.

## Confirm a swapped request

The setup page's last step finishes when it sees one. From the broker's terminal, list a machine's requests:

```sh
vp audit --machine laptop
```

A `swapped` entry proves VP injected the key; a model response proves the provider accepted it.

## A request is refused

Ask the owner to inspect the grant and audit output on the broker. A grant may have expired, been revoked or been replaced, or the request may be outside its rules. Do not broaden a grant until you understand the requested host, method and path.

## The provider refuses a swapped request

A swap proves credential injection, not provider authorization. Check the key's validity, scopes, billing and the provider response. Start the program again under VP if it still has a placeholder from a replaced grant.

## Upgrade or report a setup problem

The broker owner can run the original installer again to upgrade, then use each machine's own printed upgrade instructions. Automatic updates are off unless the owner enables them. Never paste a token-bearing install or upgrade command into chat.

For support, [open an issue](https://github.com/GregTheGreek/VP/issues) with the error and version information after removing secrets and private identifiers. [Report security problems privately](/security#report-vulnerabilities-privately).
