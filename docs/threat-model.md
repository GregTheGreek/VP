# Threat model

What VP defends, what it doesn't, and why. Everything here describes the code in this repository; each point links to where the details and the checks live. How VP compares with other products is in [Product comparison](comparison.md). To report a problem, see [SECURITY.md](../SECURITY.md).

## What VP protects

The real values of your API keys and tokens, and the owner's control over who may use them. A machine that runs agents should be able to use a key for the requests you allowed, and never learn its value.

## Who VP trusts, and who it doesn't

| Trusted | Not trusted |
| --- | --- |
| The broker machine, and anyone with root on it | Every program on a machine, including root on that machine |
| Your password manager and the store credentials in `/etc/vp/broker.env` | Every other machine on the tailnet, enrolled or not |
| The owner: the owner page's tailnet login or owner token, and `sudo` on the broker | Anyone who copies a placeholder or a machine token |
| Tailscale, which authenticates each machine's tailnet address | Programs on the broker that run without root, as another user, or as you without `sudo` |
| The upstream API a grant names, with the key you send it | Any host a grant doesn't name |

## What VP defends

| An attacker on a machine tries to… | What stops it | Checked by |
| --- | --- | --- |
| read a key from the environment, files or memory | The machine never holds a real key. Programs under `vp run` get one placeholder per proxy grant (`ph_` and 96 random bits). | `tests/vm/lockdown.sh`: root on the machine finds no real value in its environment or on disk |
| use a placeholder from another machine | Every placeholder is bound to its machine's tailnet address **and** its machine token, checked by the proxy on every request (iron-proxy patches 0002, 0006). A request from the wrong address gets `credential_wrong_machine`; one without the token gets `credential_no_client_credential`. | `tests/smoke/04-grants.sh`; fuzz targets `iron-proxy-binding`, `iron-proxy-placeholders` |
| send the key to a host, method, path or port you didn't grant, or over plain HTTP | The real value is swapped in only when the request matches the grant's rules: one exact host (no wildcards), its port, TLS unless the owner chose `http://`, and the methods and paths given (paths match segment by segment). Anything else gets `credential_outside_rules` (403) and is not forwarded. | `tests/smoke/20-rules.sh`; fuzz target `iron-proxy-rules` |
| hide a placeholder somewhere the binding doesn't look | The proxy looks for placeholders in header names and values, the host, the query and the path, raw, percent-decoded and inside base64 in either alphabet. It swaps only placeholders it approved for this request, so the check and the swap can't disagree (patch 0010). | fuzz target `iron-proxy-binding` |
| get the key back from an upstream that echoes it | The proxy swaps the real value back to the placeholder in response headers, bodies and trailers, also as URL, JSON, base64, hex, `\u` and percent encodings, in gzip and deflate bodies and in streamed responses. A response in any other encoding is refused (`credential_response_unreadable`, 502) (patch 0014). | `tests/smoke/01-proxy.sh` |
| keep using a key after you revoke it or it expires | `vp revoke` takes effect before it returns. A revoked or expired placeholder is refused with a message saying why, never forwarded. | `tests/smoke/04-grants.sh` |
| make the proxy forward the bare placeholder when the store is down | The request is refused with `credential_store_unavailable` (503) (patch 0011). | `tests/smoke/20-rules.sh` |
| find a key or placeholder in logs or listings | The audit log masks placeholders in paths and never holds a real value, because the proxy logs before it swaps. The owner page, `vp list` and the catalog never show values or placeholders. | `tests/smoke/99-leak.sh` (leak sweep) |
| see other machines' grants or what else the vault holds | A machine sees only its own grants, and only the names of secrets the owner added to VP. Store items the owner hasn't added are never listed to machines. | `tests/smoke/08-catalog.sh`, `09-list.sh` |
| turn a grant into code execution or a proxy bypass | A grant's variable can't be one that changes what a program runs, loads or trusts, or where it connects (`LD_PRELOAD`, `NODE_OPTIONS`, `HTTPS_PROXY`, `GIT_*` and many more). Passthrough grants also need a credential-shaped name, such as `*_KEY` or `*_TOKEN`. | `tests/smoke/24-names.sh`; fuzz target `names` |
| reach the owner page, or grant itself more | Registered machines get 403 from the owner page. The tailnet login counts only when it comes from tailscaled (a socket owned by root), never from the broker's own addresses. Cross-site POSTs are refused. | `tests/smoke/15-ui.sh`, `16-ui-tailnet.sh` |

A program that ignores the proxy settings goes straight to the internet, but it carries only a placeholder, so the request fails and no key leaves. On a network whose only way out is the broker's proxy, such programs fail closed; `tests/vm/lockdown.sh` checks that.

Details: [crates/vp/README.md](../crates/vp/README.md) (grants, placeholders, machines, the owner page), [iron-proxy/README.md](../iron-proxy/README.md) (each patch and why), [tests/README.md](../tests/README.md) and [fuzz/README.md](../fuzz/README.md) (what is tested).

## What VP does not defend, and why

**Root on the broker.** Root reads VP's state, the store credentials and the CA key, and can impersonate tailscaled to the owner page. Anyone who controls the broker's machine controls your keys. *Why:* something has to read the real key to send it upstream, and that something is the broker. VP keeps the keys off every machine where agents run, so you have one machine to protect, not every laptop and CI runner. Keep the broker on a machine of its own. See [Agents on the same machine as the broker](../install/README.md#agents-on-the-same-machine-as-the-broker).

**The owner's own account on the broker.** An agent that runs as you while `sudo` remembers your password, or that can wait for you to type it, can do anything you can, including `vp grant`. *Why:* VP can't tell you from a program running as you with your privileges. Give agents their own user without `sudo`, or another machine.

**Your password manager.** Whoever controls the vault, or the service account token VP reads it with, has the keys. *Why:* VP deliberately doesn't hold a copy; the password manager remains the source of truth. Give VP a vault of its own and a token that can only read it.

**An upstream that transforms an echoed key.** The swap-back recognises the encodings listed above. An upstream that returns the key split across fields, reversed, as HTML entities, in UTF-16, as base64 inside base64, or compressed without a `Content-Encoding` label gets it to the machine. Values shorter than 4 bytes are never swapped back. *Why:* recognising every transform would need knowledge of each service, and refusing every body that looks compressed would refuse every package download. You already trust the granted upstream with the key; VP assumes it doesn't disguise it on the way back. [Swapping back in responses](../iron-proxy/README.md#swapping-back-in-responses-0014) lists the gaps.

**Misuse inside a grant.** An agent with a grant can make any request the grant's rules allow, with the real key, from its machine, including sending your data to that host. Requests inside a grant's rules are never held for approval. Only a refused request asks the owner (`not_granted` or `credential_outside_rules`): the owner approves or declines it on the owner page, and an approval is a new placeholder grant that expires (1 hour by default), never a passthrough one. [crates/vp/README.md](../crates/vp/README.md#asks-srcaskrs) *Why:* that is what a grant means. Narrow it: provider presets (`vp providers`) leave out account administration and calls that move money out, and `--path`, `--method`, `--read-only` and `--ttl` narrow further. `vp audit` shows every use.

**Programs on one machine are not told apart.** Every program on a machine that can read its machine token (the user it was enrolled for, or root) can use all of that machine's grants. *Why:* the proxy sees a connection from a machine, not a process. Give agents with different trust their own machines.

**Passthrough grants.** A passthrough grant hands the real value to the program on purpose, for tools that can't go through a proxy. Everything above about keys never reaching a machine doesn't apply to it. Prefer proxy grants.

**What the broker sees.** The proxy decrypts the TLS of every request from programs under `vp run` to swap the key, so the broker sees request and response contents, such as prompts and code. Machines trust the broker's CA only for programs under `vp run`, not system-wide. *Why:* the key goes in a header inside TLS, so the proxy must open TLS to swap it. The broker is your machine, which is why VP doesn't run a hosted one.

**Data leaving by other routes.** VP keeps keys in; it doesn't stop a program from sending other data out. Without network lockdown, a program can bypass the proxy and reach any host with its own credentials, or none.

**Availability.** While the broker is asleep, off or off the tailnet, every request that needs a key fails. Without a tailnet (`--no-tailnet`), a host that opens connections fast enough can keep evicting machines' connections before they authenticate; it can never use a key. See [No tailnet](../crates/vp/README.md#no-tailnet---no-tailnet).

**Timing.** Expiry can lag by about a second; revocation doesn't. A key rotated in 1Password is used from the proxy's next reload, because the proxy caches the value it read until then.

## Changing this page

This page states what the code does. When a change moves one of these lines, update this page in the same commit.
