# Control access

A grant allows a machine to use a credential, not to learn its value. The broker enforces the destination and request rules; programs on the same enrolled machine share its grants.

All commands below run on the broker unless stated otherwise. Start with the machine from [First request](/start).

## Add another credential

Save the credential in your password manager, then add it on the broker by its reference (`vp store list` shows them):

```sh
vp secret add anthropic op:op://vault/item/field
```

Grant it with a provider preset and an expiry:

```sh
vp grant anthropic --machine laptop --provider anthropic --ttl 4h
```

This example allows the Anthropic preset's requests for four hours. Presets are starting points, not a substitute for reviewing what an agent needs. `vp providers` lists them; explicit `--method` and `--path` flags can narrow a grant. Requests inside the rules are not held for per-request approval.

One variable on a machine has one current grant. Granting it again replaces the prior grant, and the old placeholder stops working. Restart a program under VP if it still holds the old placeholder.

## Grant a whole item

A password-manager item often holds several keys, such as a client ID and its secret. Each becomes its own secret, and you can grant them together:

```sh
vp grant shop-client-id shop-client-secret --machine laptop
```

Each field gets its own grant and variable (`SHOP_CLIENT_ID`, `SHOP_CLIENT_SECRET`), so you can still grant or revoke one field alone. On the owner page, each item is one entry: pick it in the grant sheet and every field goes to the machine. Without `--host` or a preset, the grant is for the website saved on the item. A field added to the item later reaches every machine that holds the item, within a minute.

## Grant a group of secrets

Put secrets that go together in a named group, such as `dev` or `marketing`, and grant the whole group in one step:

```sh
vp group add dev github sentry linear
vp group add marketing --from op:Marketing   # every secret already added from that 1Password vault
vp grant @dev --machine laptop
```

A group name can have spaces and capitals, such as `Personal assistants`. The broker keys it by its slug, `personal-assistants`, and commands take either: `vp grant "@Personal assistants" --machine laptop`.

Each secret gets its own grant, on its provider preset's host or the website saved on its item. If one secret has neither, nothing is granted and the error names it. On the owner page, pick the group in the grant sheet. `vp revoke @dev --machine laptop` takes back what the machine got through the group; grants you made directly stay.

A secret you add to a group later does not reach machines on its own. Each machine that holds the group shows up as an ask on the owner page, and you approve or decline it. To grant new members at once instead, tick "Give new secrets to this group's machines right away" on the group, or run `vp group follow dev`; you are still notified. Taking a secret out of a group (`vp group rm dev sentry`) revokes the grants it gave through the group.

### Let a CI runner manage a group's machines

A runner that creates sandboxes all day can enroll them itself. Make it the group's leader, with a cap on how many machines it may have at once:

```sh
vp group leader dev --machine ci-runner --max 20
```

On the runner, `vp group enroll dev` registers a new machine that holds `dev` and prints a one-time code for the sandbox's `vp enroll`. `vp group remove NAME` removes one it enrolled, freeing its slot. The leader can't change the group or touch other machines. `vp group leader dev off` stops it.

## Sign-ins to websites without an API

VP swaps a placeholder into a request header, so it can't type a password into a website's sign-in form. To let an agent use a site while signed in, sign in yourself and save the session cookie in the item as a password field. Then grant that field with the cookie header; the owner page picks it for a field named like a cookie or session:

```sh
vp grant shop-session --machine laptop --header Cookie
```

The program sends `Cookie: name=PLACEHOLDER` and the site receives the real cookie. When the site replaces the cookie in a response, the program gets the new one itself, and revoking the grant doesn't end that session; sign out on the site for that. Handing over the real password (`--mode passthrough`) is the alternative for a browser tool that signs in itself.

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
