# Contributing to vp

Thank you for helping. vp holds people's API keys, so changes are small, tested end to end and easy to review.

## Before you start

- For a bug or a feature, open an issue first, unless the fix is a few lines. It saves you work if someone else already has it.
- For a vulnerability, do not open an issue or a pull request. Follow [SECURITY.md](SECURITY.md).
- Never put a real key, token, private address or full log in an issue, a pull request or a test. Tests use mock values only.

## Build and test

vp is a Rust workspace (`crates/`) plus a patched [iron-proxy](iron-proxy/README.md). You need Rust (stable, through rustup). The end-to-end suite runs on Linux.

```sh
cargo build --workspace
cargo fmt --all --check
cargo clippy --locked --workspace --all-targets -- -D warnings
tests/lint/no-comments.py
tests/gate.sh
```

`tests/gate.sh` runs the smoke sections your change reaches; [tests/README.md](tests/README.md) explains the suite and what each section proves. On macOS, run the Rust checks and let CI run the rest.

## Rules of the codebase

[AGENTS.md](AGENTS.md) holds the rules for people and coding agents alike. The ones that surprise people:

- **End-to-end checks, not unit tests.** Extend the section of `tests/smoke/` that your change belongs to.
- **No comments in code.** Make the code say it with a name, and put the reasons in the nearest README. `tests/lint/no-comments.py` fails CI on a comment.
- **Keep iron-proxy patches small and upstreamable** ([iron-proxy/README.md](iron-proxy/README.md)).
- **Do not touch release files.** `install/broker-builds.sha256` and `THIRD_PARTY_NOTICES` are generated before a release. Only the maintainer releases ([release/README.md](release/README.md)).

## Pull requests

- One logical change per pull request, with a short description of what it does and why, and how you tested it.
- CI runs on every pull request, on GitHub-hosted runners and without secrets. It must be green before review.
- By contributing, you agree that your contribution is licensed under the [Apache License 2.0](LICENSE), as section 5 of the licence states.
