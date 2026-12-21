# vp-machine, the machine client

How `vp-machine` (the `vp` that every machine other than the broker runs) works, and why. Paths are relative to this crate unless they start with `crates/`. The broker is described in [crates/vp/README.md](../vp/README.md). The code carries no comments (see AGENTS.md); this file holds what the code alone does not say.

## The machine client (src)

`src/lib.rs` is the `vp_machine` library: the client code any machine other than the broker runs (`vp run`, `vp list`, `vp enroll`). The machine build (`vp-machine`, `src/main.rs`, which only calls `cli::main` in `src/cli.rs`) is this library and nothing else; the broker's `vp` (`crates/vp/src/main.rs`) links it too and adds every owner and broker feature on top. So nothing about grants, providers, secrets or how keys are stored is compiled into the build other machines get: what they show about a grant comes from the broker's answer. Granting, revoking and everything about secrets live on the broker; to change what a machine may use, ask the owner.

On a machine, `vp list` also accepts `--mine`, the flag the broker's `vp list` takes for this view, so the same command works on both; on a machine it is the only view.

**Refusals.** A refusal an agent can hit has one format agents read: a JSON object with `error` (a stable code, listed in `install/machine.sh`'s AGENTS.md snippet) and `message` (plain words, saying what to ask the owner for), plus `machine`, `var`, `secret`, `id` (the grant), `grant_link` or `from` when known; empty fields are left out. The proxy's denials (`credential_*`, from our iron-proxy patches) have the same shape. The broker answers its machine endpoints with it, and `vp` prints it on stderr under `vp list --json` or `VP_JSON=1` (JSON mode); otherwise a command's error is just the message. The broker's text endpoints (the installer's files) answer refusals as plain text.

`VP_STATE` names the state directory (default `.state`). `src/json.rs` holds just enough JSON for `vp`: writing strings, and reading the broker's refusals and iron-proxy's log lines.

## `vp up` (src/up.rs)

`vp up` is the machine-level counterpart of `vp run`, for harnesses whose commands start far from any shell you launch, such as nanocode's hands ([nanocode](../../docs/nanocode.md)). It binds a relay on `127.0.0.1` (`--port`, default any free port) and writes an env file (`--env`, default `~/.config/vp/env`, mode 0600) of `export` lines: `vp run`'s proxy and CA settings with the proxy pointing at the relay, `VP_CATALOG` at the relay, `VP_UP` naming the relay, and the machine's proxied placeholders, the same set `vp run` gives without a schema. It asks `/v1/env` every two seconds and rewrites the file only when it changed. It never asks for passthrough values, so no real value is written.

The relay is the only holder of the machine token. A CONNECT or an absolute-form request gets `Proxy-Authorization: Basic` with the token and goes to `VP_PROXY`; a client's own `Proxy-Authorization` is dropped. A plain-HTTP request also gets `Connection: close`, because the token is added to the first request on a connection only. `GET /v1/catalog` and `GET /v1/list` go to `VP_BROKER` with `Authorization: Bearer`. Nothing else is forwarded, so `/v1/env` and its passthrough release stay out of reach of programs that don't hold the token. The relay answers only the user that started it: it matches each connection by its full local and remote address (`vp_machine::peer::held_by_user`) and refuses with `relay_refused` when the client socket belongs to another user or can't be found. On Linux it reads the owner from `/proc/net/tcp` and `/proc/net/tcp6` (`socket_owner`, which the owner page shares). On macOS it can't use the owner page's `net.inet.tcp.pcblist_n` sysctl, because macOS hides every socket in it, the caller's own included, from anyone but root. So it lists the processes of its own user through libproc (`proc_listpids`, `proc_pidinfo`, `proc_pidfdinfo`) and accepts only when one of them holds the client end of the connection. macOS lets a user inspect only their own processes, so another user's client is never found. A refused client gets its 403, then the relay reads what's left of its request for at most a second and 64K before closing, so the 403 isn't lost to a reset and a client sending slowly can't hold the connection open.

`vp up -- <command>` runs the command with the env file's current contents in its environment, `BASH_ENV` and `VP_ENV_FILE` set to the file, and `VP_TOKEN` removed, and exits with its status. Shells the command starts later read `BASH_ENV`, so they see grants as they are now; nanocode's login shell is one of them. It refuses to replace a `BASH_ENV` that is already set.

`vp setup nanocode [DIR]` writes `/etc/vp/AGENTS.md` (or `VP_AGENTS_MD`) plus a nanocode note, between `<!-- vp:begin -->` and `<!-- vp:end -->`, into `DIR/AGENTS.md` (default the current directory, the nanocode brain's workspace, which nanocode's CLI reads) and `$NANOCODE_HOME/AGENTS.md` (default `~/.nanocode`, read by programs that embed nanocode). Re-running it replaces the section and keeps the rest of the file.

### Kits (src/kits.rs)

`vp setup claude|codex|cursor [DIR]` does the same for other harnesses, with a note per harness: Claude Code's goes into `DIR/CLAUDE.md` and `$CLAUDE_CONFIG_DIR/CLAUDE.md` (default `~/.claude`), Codex's into `DIR/AGENTS.md` and `$CODEX_HOME/AGENTS.md` (default `~/.codex`), Cursor's into `DIR/AGENTS.md`. For Codex it also appends the `openai-vp` provider (`OPENAI_API_KEY`) and the `chatgpt-vp` provider (`CHATGPT_ACCESS_TOKEN`, a ChatGPT plan through `chatgpt.com/backend-api/codex`) to `$CODEX_HOME/config.toml` once each. For Cursor it appends one line to `~/.bashrc` and `~/.zshenv` that sources `$VP_ENV_FILE` when set, so Cursor's bash terminals and every zsh read the env file as non-interactive bash reads `BASH_ENV`. Each then asks `/v1/env` whether the harness's model key is granted and prints the one command that starts the harness under `vp up`. The notes are in the kit's own code, not in `/etc/vp/AGENTS.md`.

`vp leave` sends the machine's token to `POST /v1/leave`, which revokes that machine's token and its active grants under the state lock (the same as `vp revoke --machine NAME` on the broker), then deletes the token file. The broker accepts only the token itself, from an address the machine may use, never an enrollment code. It is for machines that live for one job, such as the GitHub Actions kit's runner. `vp leave --after DURATION` sends `?after=SECONDS` instead (`vp enroll CODE --after DURATION` sends the same `?after=` to `POST /v1/enroll`, so the deadline is set in the broker step that enrolls the machine and there is no window with a token and no deadline; a bad value is refused with 400 before anything is written, and a one-time code stays valid when the deadline can't be saved): the broker keeps the earliest deadline the machine set in `leave-at.tsv`, cuts the expiry of the machine's active grants to it, and `save_grants` caps every grant saved for that machine afterwards too, new ones, widened ones and an approved ask's added rules, so the proxy ends them on time even while `vp serve` is down; the file is part of the state directory and so of backups, and `vp serve`'s loop revokes the machine's token and grants once it passes (`run::leave_due`). A machine can only bring its end closer, never move it later. Revoking the machine (`vp revoke --machine`, `vp leave`, the deadline itself) or `vp machine rm` drops its row, so a later machine under the same name starts with no deadline. `revoke_machine` is what drops the row, and only after the token is cut, so a deadline whose revoke fails (an unwritable `machines.tsv`, say) stays and is retried on every pass of the loop until the token is revoked.

`vp up` and `vp run` remove every inherited variable whose value is the machine token, under any name, before they start a program, so a token kept as a sandbox secret never reaches the agent. `vp up --allow-uid UID` lets its relay also serve that one other user (the devcontainer feature's remote user, while `vp up` runs as `vp`) and writes the env file 0644, since it holds only placeholders and the relay's address. The kits themselves are in [`kits/`](../../kits/README.md).

## `vp run` on a machine (src/run.rs)

`src/run.rs` is the client half of the broker's machine endpoints (`vp serve --listen`, served by the broker's `endpoint.rs`). It implements three commands that run on a machine: `vp run -- <cmd>`, `vp enroll` and `vp list`.

### Machine identity and the token

The broker identifies a machine by two things that must agree: the caller's address (the identity the proxy checks with `allow_from`) and the machine's own token. The machine gets the token once, at enrollment: `vp enroll CODE` sends the one-time code the owner issued for this machine to `POST /v1/enroll` and stores the token it gets back with mode 0600. Every later `vp run` presents it.

`vp run` authenticates `POST /v1/run` with its enrolled machine token. The broker issues an opaque random `vpr_` credential and a separate random run ID, never a caller-supplied label. The child's proxy and catalog URLs use the session credential, not the machine token; TLS connections use the existing local relay with that same session credential. `VP_TOKEN` and inherited variables containing the parent token are removed before the child starts. The parent fetches the child's environment, including any passthrough values its schema lists, with its machine token and `run=ID` before starting the child (`GET /v1/env?release=…&run=ID`); the broker accepts that run ID only for an active session of the presenting machine token. A `vpr_` session credential can still proxy and read `/v1/env` placeholders, but a `/v1/env` request with it that names any `release` variable is refused with 403 `release_needs_machine_token`, so a child can't release a passthrough value of its machine, inside or outside its schema, after it starts. Older clients and `vp up` retain machine-only attribution. An address-only legacy machine must enroll before a new `vp run` can start; the broker still accepts old machine-only clients as before.

The supervising `vp run` parent renews a fixed one-hour lease at half-life with `POST /v1/run?action=renew&id=RUN`, authenticated by the same machine token. Renewal keeps the run ID and credential unchanged. Failed renewals retry every 30 seconds and warn once; they cannot extend the proxy's existing deadline. On child exit the parent closes the session. A killed parent or failed close leaves at most the current lease, rather than an unlimited session. The parent preserves the child's exit code, including 128 plus signal for a signaled child.

`runs.tsv` stores only the run ID, session SHA-256, machine, parent-token SHA-256 and expiry. Activation and renewal hold the state lock through acknowledgement of the proxy's operator-authenticated `POST /v1/clients`; failed activation starts no child. A failed activation of a renewal restores the previous lease, so the run stays renewable until that lease ends; a failed open discards the new session, and a failed close leaves the proxy honoring the run until its lease ends. This atomically replaces only the validated client registry, without rebuilding policy, signing caches or request budgets. A paused pipeline refuses new registry activations. Normal grant and machine changes still reload policy with the current persisted registry. There are at most 1,024 live sessions and at most 64 per machine, so one machine that leaks runs cannot exhaust the cap for the others; new session operations discard ended rows. Proxy patch 0022 checks the active session, current parent credential, machine address and deadline on every request, including a request in an already-open CONNECT tunnel. The acknowledged registry or policy change is authoritative for the next request; an already-admitted request may finish. Expiry is enforced by the proxy even while the broker is stopped. Closing the session or rotating/revoking its parent invalidates retained tunnels after acknowledgement. Grants and request budgets stay machine/grant-scoped across runs.

The audit appends `RUN` to the TSV and `run` to JSONL, owner activity API and sanitized exports; the owner page labels authenticated runs beside the machine. Legacy requests and lifecycle rows have an empty run. Passthrough release records name the run given by the parent's verified `run=ID`, but direct upstream use of a released real value is not observable. The unused historical agent column is not trusted: new release rows append the run ID after the placeholder hash instead.

This is authenticated attribution, not process isolation against a malicious program running as the same OS user. Such a program can read another process's environment, steal a session or the parent's token file, or reuse its local relay, and then impersonate that caller. Freeform labels cannot select an identity, but copying an actual credential can. Separate OS users or stronger sandbox boundaries are needed to defend that case. Copying a credential outside the machine's configured addresses remains refused.

The token comes from `VP_TOKEN`, else the file `VP_TOKEN_FILE`, else `~/.config/vp/token` (`$XDG_CONFIG_HOME/vp/token`), else `$VP_STATE/machine-token`, which `tests/setup.sh` writes for the broker's own machine. A machine registered before tokens existed has none: new `vp run` refuses with enrollment guidance rather than inventing a run identity.

`vp list` on a machine shows that machine's own view as the broker renders it (`GET /v1/list` with the machine's token): its grants, their rules in plain words, their expiry, and what else it could ask for. The client only prints the result; all of it comes from the broker.

### Environment variables

| Variable | Meaning | Default |
| --- | --- | --- |
| `VP_BROKER` | broker endpoint (`run::broker_url`) | `http://127.0.0.1:9094` |
| `VP_TOKEN`, `VP_TOKEN_FILE` | this machine's token, or the file that holds it | `~/.config/vp/token`, else `$VP_STATE/machine-token` |
| `VP_PROXY` | iron-proxy tunnel | `http://127.0.0.1:8080` |
| `VP_CA` | the proxy's CA certificate | `$VP_STATE/ca/ca.crt` |
| `VP_SCHEMA` | schema file (also `--schema FILE`) | `vp.schema` in the working directory, if present |
| `VP_CATALOG` | catalog URL passed on to the program | `$VP_BROKER/v1/catalog` |

### Schema modes

The schema file has one `NAME MODE` per line; `#` starts a comment and blank lines are skipped. Each variable follows a Varlock-style mode:

- `proxy`: a placeholder from this machine's grant. The proxy swaps in the real value on the way out.
- `withheld`: a fresh placeholder (`ph_withheld_…`) that no grant swaps anywhere.
- `omit`: unset in the child, even if the caller's environment has it.
- `passthrough`: the real value, which the broker releases only for a passthrough grant bound to this machine. It exists only in the child's environment and is never written to disk.

Without a schema, the child gets every proxied placeholder this machine holds; passthrough grants are skipped with a warning, because they need an explicit `NAME passthrough` line. A machine has one active grant per variable (see Grants); a name `var_problem` refuses is never set, even if an older broker sends it. A mode in the schema that differs from the grant's mode is an error.

If wanted variables have no grant, `vp run` refuses once for all of them (`not_granted`), carrying the variable list and the first missing variable's secret and grant link. When the broker has an owner page (`VP_UI_URL` set there), the message has one sentence and grant link per variable.

### How `vp run` starts the program

`vp run` fails fast, so no program starts with dead credentials: it connects to the proxy first and stops with `proxy_unreachable` if that fails, then asks the broker for the environment (`GET /v1/env?release=…&want=…`) and stops if the broker refuses or cannot be reached. It then `exec`s the program instead of spawning it, so signals and the exit status are the program's own.

### Proxy and CA variables for the child

The child gets the proxy and CA variables, plus fixes for individual runtimes, so the proxied path works without any setup in the program:

- `HTTPS_PROXY`, `https_proxy`, `HTTP_PROXY`, `http_proxy` all hold the proxy URL with the token. Both cases are set because curl reads only the lowercase `http_proxy`, while other clients read either case.
- `VP_CATALOG` is where the program can list, by name, the secrets it could ask for: the broker's machine endpoint `GET /v1/catalog`. Like the broker's other endpoints, it is not proxied: its host is added to `NO_PROXY`/`no_proxy` together with `localhost,127.0.0.1,::1`.
- `NODE_USE_ENV_PROXY=1`, because without it Node's `fetch` and `http(s)` ignore the proxy variables (Node 22.21+/24.5+).
- `NODE_EXTRA_CA_CERTS` and `DENO_CERT` point at the proxy CA alone. Node, Bun and Claude Code add the `NODE_EXTRA_CA_CERTS` certificate to their bundled roots.
- `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE`, `GIT_SSL_CAINFO`, `AWS_CA_BUNDLE` and `CODEX_CA_CERTIFICATE` replace the trust store instead of adding to it, so they point at a bundle of the system roots plus the proxy CA. This covers OpenSSL users (Python urllib/httpx, Ruby, Go on Linux, .NET), requests and pip, curl, git, the AWS CLI and SDKs, and Codex.

The bundle is built from the caller's `SSL_CERT_FILE` or the first system bundle found, plus the proxy CA. It is cached by a hash of its content under `$XDG_CACHE_HOME/vp` (else `~/.cache/vp`, else the temp directory), and written through a temporary file and a rename. It contains only public certificates, so nothing secret is written to disk.
