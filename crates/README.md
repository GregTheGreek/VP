# VP's crates

The root `Cargo.toml` is a Cargo workspace of two crates, with one `Cargo.lock` and one `target/`. Each crate's README says how its modules work, and why.

| Crate | Builds | Owns |
| --- | --- | --- |
| [`crates/vp`](vp/README.md) | `vp`, the broker's full tool | owner commands, `vp serve`, grants, secrets and their stores, presets, the owner page, rendering iron-proxy's config, and the broker's machine endpoint |
| [`crates/vp-machine`](vp-machine/README.md) | `vp-machine` and the `vp_machine` library | the client every other machine runs (`vp run`, `vp up`, `vp list`, `vp enroll`, `vp pair`, `vp check`, `vp setup`, `vp leave`), refusals, JSON and TLS helpers |

**`vp-machine` never depends on `vp`.** The broker's `vp` links the `vp_machine` library and adds every owner and broker feature on top; the machine build is that library and nothing else. So nothing about grants, providers, secrets or how keys are stored is compiled into the build other machines get.

## Build layout (Cargo.toml)

One workspace, two builds. `vp` (`crates/vp`) is the broker's full tool: owner commands and `vp serve`. `vp-machine` (`crates/vp-machine`) is what every other machine gets (agents, CI, servers): the `vp_machine` library alone (the client commands in the table above), so no owner feature or provider preset is compiled into it. `cargo build --release` puts both at `target/release/vp` and `target/release/vp-machine`. The version and description live in the root `Cargo.toml` (`[workspace.package]`), which both crates inherit and the release scripts read.

Its one dependency is rustls (with ring, and rustls-webpki for the key pin), for TLS between machines and a broker without a tailnet; the owner chose it over borrowing TLS from openssl or curl, or tunnelling over SSH. Everything else is std.
