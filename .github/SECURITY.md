# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.x` | Yes |

## Reporting a Vulnerability

Do not disclose vulnerabilities in public issues, discussions, or pull requests.
Use [GitHub Private Vulnerability Reporting](https://github.com/radoxv/embedded/security/advisories/new).

Include the affected version, OS and architecture, V version (`v version`),
a minimal reproduction, and the impact and conditions needed to trigger it.
Sanitize device logs, calibration records, and flash images before sharing.

## Security Model and Verification

- **Minimal acyclic dependencies.** All 8 modules depend exclusively on
  `radoxv/base`, `radoxv/memory`, `radoxv/kernels`, `radoxv/collections`,
  `radoxv/codec`, `radoxv/tasks`, `radoxv/storage`, and pinned V 0.5.3 `vlib`,
  enforced by `python3 tools/check_imports.py`.
- **Fail-closed defaults and policy separation.** Zero values (`Struct{}`,
  `.unset`), undeclared hardware capabilities (`.unknown`), double pin claims,
  ISR blocking calls, expired calibrations, windowed early watchdog kicks,
  non-erased NOR flash writes, worn-out sector erases, overlapping partitions,
  and illegal power transitions fail closed rather than falling back to hidden
  defaults.
- **Integrity vs cryptographic authentication.** Castagnoli CRC32C in
  `embedded.flash` detects accidental bit flips and torn writes; it is **not**
  a cryptographic MAC and does not defend against an active attacker who can
  modify flash bytes and recompute checksums.
- **Manual-memory and concurrency safety.** `make lsan` compiles and runs every
  module test suite and example under `-gc none` with ASan, LSan, and UBSan
  (`0` leaks), `make tsan` checks concurrent RTOS and HAL suites under GCC
  ThreadSanitizer (`0` data races), and `vlint` enforces the schema v2 policy
  in [`vlint.toml`](../vlint.toml).
- **Offline verification.** The Makefile exports
  `V_C_ERROR_BUG_REPORT_DISABLED=1` so V compiler checks do not send compile
  snippets externally. `make bridge-provenance` checks the vendored MIT DRIFT V
  bridge against `tools/drift/bridges/drift_v/PROVENANCE.sha256`.

See the [release checklist](../docs/release.md) and
[governance guide](../docs/governance.md) for repository controls.
