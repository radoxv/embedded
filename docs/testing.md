# Verification & Testing Strategy — `radoxv/embedded`

`radoxv/embedded` verifies every module across native unit/negative/boundary
tests, pinned-seed mathematical law suites, sanitizer builds (`-gc none`
ASan/LSan/UBSan and TSan), static analysis (`vlint` schema v2), external
consumer probes (`make ext-probe`), Windows cross-checking, and DRIFT 0.3
contract + assertion-mutant gating.

## 1. Local & CI Verification Gates

| Target | Command | What It Verifies |
| --- | --- | --- |
| Import DAG | `make check-imports` | Acyclic Phase-07 runtime DAG, per-module allow-list, bare-submodule rejection, forbidden downstream/lateral prefixes |
| Docs & Snippets | `make check-docs` | Version parity (`v.mod` vs `embedded.v`, `.v-version` vs `vlint.toml` vs `README.md`), DRIFT counts, module docs coverage, link integrity, README Quick Start `-W -gc none -check` |
| External Probe | `make ext-probe` | External `VMODULES` consumer importing `embedded` + all 7 submodules alongside `memory` and `log` (zero shadowing), compiled and executed under default GC and `-gc none` + ASan/LSan/UBSan |
| Format & Vet | `make fmt`, `make vet` | `v fmt -verify` and fail-closed `v vet` across **all** `.v` files including `*_test.v` |
| Native Tests | `make test` | All `*_test.v` and `*_laws_test.v` files plus `examples/basic` under default GC |
| Leak & UB Check | `make lsan` | Every `*_test.v` and `examples/*/main.v` compiled directly under `-gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined'` (**0 leaks**, 0 UB) |
| Race Check (local) | `make tsan` | Concurrent thread tests (`rtos/rtos_test.v`, `hal/hal_test.v`) under `-gc none -cc gcc -cflags '-O0 -fsanitize=thread'` with ASLR disabled (**0 races**; local Linux gate — GitHub CI sets `run_tsan: false`) |
| Static Lint | `make lint` | `vlint check-config` and `vlint --config vlint.toml .` (**0 diagnostics**) |
| Bridge Integrity | `make bridge-provenance` | SHA-256 verification of vendored `tools/drift/bridges/drift_v/` |
| DRIFT Contracts | `make drift-check`, `make drift-sweep`, `make drift-gate` | Schema check, binding/code coverage sweep, and full 8-contract / 64-case gate with contract assertion mutants under `-W -gc none` (local gate; GitHub CI runs `drift check .drift` only) |
| Windows Check | `VMODULES=... v -os windows -check` | Cross-platform type/portability check prior to push; native Windows CI runs full test suite |

## 2. Test Architecture per Module

Each module ships two native test files plus one DRIFT bridge suite (verified
locally via `make check` and on Linux + Windows CI):
- `<mod>/<mod>_test.v` (and `embedded_test.v`): unit, negative, boundary,
  lifecycle, zero-value/unset fail-closed, error atomicity, fault/corruption
  injection, and concurrency tests.
- `<mod>/<mod>_laws_test.v` (and `embedded_laws_test.v`): pinned-seed
  state-machine and property tests backed by independent reference oracles (see
  [docs/laws.md](laws.md)).
- `tools/drift/tests/embedded_<mod>_drift_test.v`: DRIFT 0.3 bridge suites
  emitting verified observations and mutation attestations.

## 3. Claim Boundaries

- Passing host simulation, unit, law, LSan, TSan, and DRIFT gates validates
  the V library semantics and contracts on supported host toolchains (Linux
  and Windows).
- It does **not** constitute hardware-in-the-loop (HIL) target validation,
  WCET/hard-real-time certification, functional safety certification (IEC
  61508 / ISO 26262), or bare-metal binary zero-allocation proof. Target
  qualification remains the responsibility of the integrating firmware project.
