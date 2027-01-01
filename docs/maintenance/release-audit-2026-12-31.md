# Meteorite 0.12.0 candidate audit, 2026-12-31

The candidate at `2827ebf` uses Moonstone 0.13.0, Ballad 0.6.0,
Lua 5.4.9 and Zig 0.16.0. Local checks ran on macOS arm64. The integration
tests used Ballad source at `cfea048`. The export used the published tool.

## Evidence

- Generated the root lock with `moon sync --update` in a fresh Moonstone
  home. Replayed in another directory and empty home with `moon sync --locked`
  after retrying a registry timeout. Both `moon sync --locked --offline` and
  `moon sync --check --offline` passed. The lock bytes matched.
- `moon exec -- ballad play partiture.lua` produced
  `meteorite-0.12.0-source.tar.gz` without a sibling checkout.
- The integration run passed repository hygiene, registry export, all 43
  Lua test files, the Zig Build API test and the web standards fixture.

## Pending native checks

The local gate stopped in `fixtures/tests/ipc-backends.sh`. macOS Bash 3
rejected the empty target array under nounset. Supplying the native target
reached the idle-client checks, but the host lacked the GNU `timeout`
command needed by the next check. The remaining gate stages require CI
verification before release.

The lock covers macOS arm64. A cross-target sync stopped at
`CannotCrossLockCommandMaterializer` for command-built dependencies.
Resolve on the native Linux runner and run `moon exec -- bash tests/release-gate.sh`.
Review the Windows service lifecycle job separately. This audit certifies
no additional target.
