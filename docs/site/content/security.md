# Trust and limits

VP reduces where credentials live. It does not make an agent trustworthy or remove the need to protect your broker.

## Trust the broker and the upstream

The broker can read real credentials and decrypt proxied requests and responses. Anyone controlling the broker or its credential store can control those credentials. Keep the broker separate from machines running agents, and restrict store access to the credentials it needs.

An upstream receives the real credential for the requests you allow. The proxy swaps echoed values back to placeholders in response headers, bodies and trailers, including common encodings and streams. This is not universal redaction: a service can transform a value in a form the proxy does not recognise. Only grant upstreams you trust.

## A grant is permission to act

- Every request within the grant's rules is allowed. VP does not ask a person to approve each allowed request.
- Programs with access to a machine's token share its grants. VP is not process isolation.
- Passthrough grants intentionally hand the real value to the program. Prefer proxy grants.
- An agent can misuse allowed access or send other data out. VP is not a data-loss-prevention boundary.
- Existing real credentials on the agent machine remain exposed to programs that can read them. VP does not remove them for you.

Use narrowly scoped provider credentials, hosts, methods, paths and expiry times. [Revoke access](/grants) when a machine is no longer trusted.

## Availability and networking

Credential-dependent requests fail while the broker is asleep, stopped or unreachable. Tailscale is recommended; internet and local-network modes have different exposure and authentication boundaries. Use the installer's warnings and do not assume a network mode gives process-level isolation.

## Report vulnerabilities privately

Do not post a suspected credential exposure or vulnerability in a public issue. [Report it privately on GitHub](https://github.com/GregTheGreek/VP/security/advisories/new) with a minimal description and reproduction using dummy credentials. Never include a real key, token, private address or full log.

For ordinary setup failures, see [Troubleshooting](/help).
