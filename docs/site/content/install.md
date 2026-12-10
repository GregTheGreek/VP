# Install options

The [first request](/start) uses the plain install line and the setup page. Everything here is optional.

## Install flags

Options go after `sh -s --`, for example to connect 1Password during the install.

```sh
curl -fsSL https://vp.gregthegreek.com/install | sh -s -- --store op
```

**Options**

- `--store op`, `bws`, `vault` or `aws`: connect 1Password, Bitwarden Secrets Manager, Vault or OpenBao, or AWS Secrets Manager during the install instead of in the setup page. VP takes keys only from a password manager.
- `--yes`: skip choices; without Tailscale this may select public access.
- `--network tailnet`, `private`, `public` or `local`: choose the network instead of letting the installer detect it; see [Network](#network).
- `VP_VERSION=X.Y.Z`: put immediately before `sh` to install that release instead of the newest.
- Upgrade: run the same line again; your settings are kept.

## Password managers

Choose one in the setup page's Your keys step, which checks the settings before it saves them on the broker.

**Options**

- 1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, and AWS Secrets Manager are supported.
- Use a dedicated vault or project and a read-scoped service account.
- Register each key the broker hands out, as below for 1Password.

### Register a 1Password key

Connecting the service account does not register its API key. Pick the field under Add a key from 1Password on the setup page, or run these on the broker:

```sh
vp store list op
vp secret add anthropic 'op://YOUR_VAULT/YOUR_ITEM/YOUR_FIELD'
```

**Options**

- Replace the uppercase parts privately with the selected field.

## Network

The installer picks [Tailscale](https://tailscale.com) when the broker is signed in, which is recommended on both computers.

**Options**

- `--network tailnet`: require Tailscale.
- `--network private`: use a trusted LAN with plain HTTP; allow TCP 8080 and 9094.
- `--network public`: use TLS; allow and forward TCP 8080 and 9094 to the broker.
- `--network local`: only programs on the broker itself.

## Pair from the terminal

Run this on the broker instead of the setup page's Pair a machine step to add a machine and grant it the key at once.

```sh
vp machine add laptop any --grant anthropic
```

**Options**

- `laptop`: choose a machine name.
- `any`: with Tailscale, replace this with the agent machine's `tailscale ip -4` address.
- Run the printed line in the agent machine's terminal and enter the code at its hidden prompt; on a machine that already has VP, run `vp pair` instead.

## Telemetry

VP sends none. The only request a broker makes on its own is the daily check for a newer release on GitHub; `vp update reminders off` stops it unless automatic updates are on.
