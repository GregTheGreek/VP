# Control access

A grant allows a machine to use a credential, not to learn its value. The broker enforces the destination and request rules; programs on the same enrolled machine share its grants.

All commands below run on the broker unless stated otherwise. Start with the machine from [First request](/start).

## Add another credential

Save the credential in your password manager, then add it on the broker by its reference (`vp store list` shows them):

```sh
vp secret add anthropic op:op://<vault>/<item>/<field>
```

Grant it with a provider preset and an expiry:

```sh
vp grant anthropic --machine laptop --provider anthropic --ttl 4h
```

This example allows the Anthropic preset's requests for four hours. Presets are starting points, not a substitute for reviewing what an agent needs. `vp providers` lists them; explicit `--method` and `--path` flags can narrow a grant. Requests inside the rules are not held for per-request approval.

One variable on a machine has one current grant. Granting it again replaces the prior grant, and the old placeholder stops working. Restart a program under VP if it still holds the old placeholder.

## Inspect access and usage

On the broker:

```sh
vp list
vp audit --machine laptop
```

On the agent machine, `vp list` shows that machine's access rather than all machines' grants. Audit output helps distinguish a swap, a refusal and a provider failure. Keep logs private and remove credentials before sharing an error.

## Withdraw access

To revoke all grants and the token for this machine:

```sh
vp revoke --machine laptop
```

Revocation is acknowledged before the command returns; a request already admitted may still finish. A single grant can instead be revoked by its ID from `vp list`. Re-enrollment is required after revoking a machine's token. Expiry is time-limited access, not a replacement for revoking a compromised machine.

Read [Trust and limits](/security) before granting sensitive operations.
