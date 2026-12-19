# Behaviour Contracts and DRIFT Assurance — `radoxv/embedded`

DRIFT schema `0.3` is the sole authoritative behavioural contract in
`radoxv/embedded`. README, module specifications, and code comments explain the
API but never override approved contracts in `.drift/contracts/embedded-*.toml`.

## 1. Assurance Perimeter

- **Area config:** [`.drift/config.toml`](../.drift/config.toml) (`core@1`,
  `proof = "verified"`, owner approval required).
- **Typed profile:** [`.drift/profiles/embedded-api@1.toml`](../.drift/profiles/embedded-api@1.toml).
- **Vendored V bridge:** `tools/drift/bridges/drift_v/` verified by
  `make bridge-provenance` (`PROVENANCE.sha256`).
- **Scope:** 8 contracts / 76 cases (8 cases per module; 12 cases each for
  `embedded.drivers`, `embedded.rtos`, and `embedded.flash`), each bound to its
  production code via `[bind].code` (verified by `make drift-sweep`) and tested
  under `-W -gc none` with assertion-mutant verification (`make drift-gate`).

## 2. Claim Limits

- `verified` means every case in the approved contract was observed against the
  actual implementation through the V bridge and satisfied its `then` predicates
  with fresh provenance — it is **not** a universal correctness proof or formal
  verification.
- `killed` measures sensitivity of the bridge assertions to contract assertion
  mutants (`drift mutants`), not full implementation mutation score.
- Local `make drift-gate` does not replace owner-controlled protected CI or
  signed release acceptance (see [docs/governance.md](governance.md)).

## 3. Contract Registry

Full case definitions, inputs, and expected observations live exclusively in
`.drift/contracts/*.toml` (queried and verified via `make drift-check` and
`make drift-gate`). They are intentionally not duplicated in Markdown.
