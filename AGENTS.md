# vp (vault proxy)

## Testing

- Verify changes end to end against the real stack (see `tests/smoke/`). Extend the e2e checks instead of adding unit tests.
- Do not write unit tests by default. Add one only when an e2e check fails hard and the failure is easier to pin down in isolation. Then promote at most one or two unit tests for that case.

## Workflow

- One monorepo. Outside contributors open a pull request ([CONTRIBUTING.md](CONTRIBUTING.md)). The maintainer's threads ship small features straight to `main`: rebase onto `origin/main` and push. There is no pre-push gate. Test what the change touches where you can (`tests/gate.sh` runs the smoke sections a change reaches, on Linux); on macOS, skip the Linux-only checks or run them in Docker, and let CI catch the rest. If a push breaks a check, fix it at once.
- CI (`.github/workflows/ci.yml`) runs on GitHub-hosted runners for every push to `main` and every pull request. It first checks formatting (`cargo fmt --all --check`, also over `fuzz/`) and lints (`cargo clippy --locked --workspace --all-targets -- -D warnings`), so a change that breaks either fails fast; it then builds, runs core smoke and leak checks, and pilots all ten fuzz targets for three seconds each; it builds the docs site only when a change reaches it, and leaves two 61-second rate-window checks to nightly (`tests/README.md`, CI). When a pushed commit carries the release key of its build inputs, so a release tag can take it, push CI then runs the full gate on it in a second job, `release-gate`; a newer push cancels it. A pull request from a fork gets no secrets.
- The nightly workflow runs full e2e (every section on openbao, the backend sections on hashicorp), the docs build and 600-second fuzz campaigns, four times a day until one run passes on the commit. Pushes cancel older validation runs, including nightly; nightly never cancels push CI. The `red-main` workflow opens a `red-main` issue for a failed push CI or nightly run on `main`, with the commits since its last green run, and closes it when the check is green again; a job that hit its timeout counts as red. Whoever broke a check fixes it before anything else. Testing and artifact delivery are described in `tests/README.md`; a green check is not a release approval.
- Before building, make sure nobody else owns the work: read recent `git log origin/main` and the open issues and pull requests. When two changes must edit the same files, agree who lands first; the other rebases onto it.
- An audit or review does not fix what it finds. It adds a failing check per finding, in the `tests/smoke/` section it belongs to or as a fuzz property, and a separate change writes the fix. The auditor then re-tests.

## Releases

How to build the key, tag and publish is in [release/README.md](release/README.md). The rules:

- An agent can't release. A release is a `vX.Y.Z` tag that the maintainer signs with a release YubiKey (`release/tag-release.sh vX.Y.Z`); the release workflow refuses a tag that no key in `release/allowed_signers` signed, its `publish` job waits for the maintainer's approval in the `release` environment and stages only a draft, and the install line serves a release only after the maintainer signs its manifest with the same YubiKey (`release/sign-release.sh vX.Y.Z`). No signing key is stored in GitHub. When a release is wanted, ask the maintainer.
- Push changes to the build inputs like any other change, with no key build. The build inputs are the `inputs=(` line of `install/release.sh` (`Cargo.*`, `crates`, `iron-proxy`, `install/build-dist.sh`, `install/release.sh`, `install/machine.sh`; Markdown files in them don't count, see `install/build-key.sh`). Between releases `main` runs ahead of `install/broker-builds.sha256`, the release key of the newest prepared release.
- Before a release, run `release/ship.sh --key` on up-to-date `main`. It builds the key, commits `install/broker-builds.sha256` and `THIRD_PARTY_NOTICES` on top and pushes. The maintainer then tags that commit, or a later one with the same build inputs. `release/tag-release.sh` and the release workflow refuse a commit whose key doesn't match its build inputs; push CI does not check the key.
- A release runs `tests/gate.sh --full` on the tagged commit, or takes the `release-gate` job push CI already passed on it. The fast `push-gate` job never replaces it.
- The install line always installs the newest release. Users need a release after every change to the build inputs, `install/broker.sh`, `install/broker-macos.sh`, `install/update.sh`, `install/macos-*`, `install/macho-unsigned.py`, `install/iron-proxy.base.yaml`, `LICENSE` or `THIRD_PARTY_NOTICES`. `install/get.sh` is read from `main`, so a change to it is live when it lands.

## No comments

- The codebase carries no comments: they go out of date. This covers Rust (including `///` and `//!`), shell, Python, JavaScript, CSS, HTML, YAML, TOML, `.gitignore`, the test fixtures, shell and Python embedded in heredocs or workflow `run:` blocks, and every line our iron-proxy patches add. Upstream iron-proxy's own comments, in patch context and outside our patches, stay as they are. Markdown is documentation, not comments.
- What stays because it is functional, not a comment: shebangs, `# shellcheck` directives, Go `//go:` directives and `// +build` constraints, Rust attributes, and `#` or `//` inside strings, regexes, URLs and heredoc data.
- When code needs explaining, make it say so: a name, a small function or constant, a step `name:` in a workflow, a check label in `tests/smoke/`. Knowledge the code can't carry (why a check exists, a security reason, a workaround, how to run a script) goes in the nearest README: `crates/vp/README.md`, `crates/vp-machine/README.md`, `install/README.md`, `release/README.md`, `tests/README.md` (or the README in its subfolder), `fuzz/README.md` or `iron-proxy/README.md`.
- `tests/lint/no-comments.py` lists every comment it finds and fails if there is one; push CI runs it before building. A new file type needs a rule there.
