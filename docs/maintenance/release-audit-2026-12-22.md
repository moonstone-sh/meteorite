# Release Audit — 2026-12-22 (v0.11.1)

Purpose: record the release gate for Meteorite 0.11.1 (embedded Lua:
`Options.embed_lua` / `-Dembed-lua`).

## Result

Status: **pass**. The gate ran from a clean clone of the release commit
`030c633` (`release: Meteorite 0.11.1 embeds run-time Lua on request`, on
`aa6a760`, the embedded-Lua change), with the Ballad sibling checkout at the
locked `v0.4.3`.

Tool versions: Zig `0.16.0`, Moonstone `0.12.0` (standalone), PUC Lua 5.4 from
the synced environment, `b3sum` 1.8.9, x86_64 Linux host.

## Checks Run

| Check | Result | Notes |
| --- | --- | --- |
| `moon run test-release-gate` (`bash tests/release-gate.sh`) | Pass | Every stage below. |
| `bash tests/repository-hygiene.sh` | Pass | |
| `bash tests/registry-export.sh` | Pass | |
| `bash tests/run-all.sh` | Pass | 43 Lua test files, including `tests/embedded_lua.lua`. |
| `bash tests/build-api-native.sh` | Pass | |
| `bash fixtures/tests/web-standards.sh` | Pass | |
| `bash fixtures/tests/ipc-backends.sh` | Pass | |
| `bash fixtures/tests/basic-service-{build,http,contracts}.sh` | Pass | |
| `bash fixtures/tests/release-smoke.sh` | Pass | |
| `bash fixtures/tests/lua-payload-release.sh` | Pass | |
| `bash tests/release-reproducibility.sh` | Pass | |
| `bash fixtures/tests/ipc-release-smoke.sh` | Pass | |
| `zig build` (showcase-service graph) | Pass | |
| `fixtures/tests/cross-target.sh` | Pass | `aarch64-linux-gnu` and `x86_64-linux-gnu`. |

`bash tests/run-all.sh` run outside the project environment (without
`moon exec` / `moon run`) reports `handler_sync.lua` and `init.lua` as failed
because `alter` and `cjson` are not on the plain interpreter's paths. The same
two fail the same way on `d99a171` (0.11.0's main); under `moon run` both pass.

## Known Boundaries

- Embedded chunks are fixed at build time: a reload loads the same copy, and
  an edit needs a rebuild.
- Modules handlers `require` are not embedded; they resolve through
  `package.path` / `package.cpath` as before.
- `fixtures/tests/lifecycle.sh` (with its `embedded_*` variants) is not part
  of the release gate; it runs under `moon run test-lifecycle`. On the audit
  host it could not link its Debug servers (Zig 0.16's linker rejects the
  `R_X86_64_PC64` relocations in the system glibc's `crt1.o` `.sframe`), on
  `d99a171` as well, so it is not counted here.
- The supported-target matrix is unchanged from 0.11.0.
