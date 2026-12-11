# AGENTS.md — radoxv/embedded

Explicit-lifetime V 0.5.3 embedded systems and HAL/RTOS interoperability
library (pin: `tools/v-commit`). Support default GC and `-gc none`.
`embedded.v` is the root module; `board`, `staticmem` (V6 surface
`embedded.memory`), `watchdog`, `flash`, `hal`, `rtos`, and `drivers` are
submodules.

## Read only what the change needs

1. Start with `README.md`, the target module, and its nearby tests. When DRIFT
   is active, query `drift recall query` to locate the relevant seam. Do not
   bulk-read `docs/` or all contracts.
2. Public API → `docs/api-design.md` and `docs/modules/<module>.md`.
3. Manual memory (`-gc none`), ISR/task concurrency, or ownership →
   `docs/ownership-lifetime.md`.
4. Covered behaviour → only the affected `.drift/contracts/embedded-<module>.toml`
   (`embedded-core.toml` for root) and `docs/contract.md`.
5. V compiler or `vlib` bugs → follow the
   [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants

- Keep imports acyclic: `radoxv/base`, `radoxv/memory`, `radoxv/kernels`,
  `radoxv/collections`, `radoxv/codec`, `radoxv/tasks`, and `radoxv/storage`
  (plus `radoxv/state` if ever needed under Phase 07 DAG rules) are the
  **only** allowed external runtime dependencies; `flow`, `query`, `check`,
  `bench`, `observe`, `tensor`, `wire`, `security`, `syncdata`, `search`,
  `ai`, `energy`, `iot`, `robotics`, and `drift_v` are forbidden in
  production. Never create a top-level `memory/` directory (it shadows
  upstream `radoxv/memory` in V's resolver). Always use qualified imports
  (`embedded.board`, `embedded.staticmem`, etc.). Run `make check-imports`.
- Fail closed on `.unset` policies, zero values, unverified hardware
  capabilities, double pin claims, ISR blocking calls, expired calibrations,
  windowed early kicks, non-erased NOR flash writes, worn-out sectors,
  overlapping partitions, and invalid power transitions; never partially mutate
  observable state on validation rejection.
- Keep guarantees honest: `Device.is_hard_realtime_certified()` is always
  `false`, `watchdog.Health.is_safety_supervisor` is always `false`, and
  `flash.FlashInfo.atomic_write_guaranteed` is always `false`. Never claim
  zero-heap MCU execution without binary/FFI verification.
- Keep unsafe code confined, and document lifetimes. Under `-gc none`, make
  `close()`/`destroy()` strictly idempotent on all owning types, release caught
  `IError` with `errors.destroy_error(err)`, isolate narrow-scalar Result
  unwraps from functions owning stack structs, avoid methods with `&T` receiver
  returning `!R` containing pointers/`voidptr`, and avoid fixed-size array
  fields in generic structs. Set `V_C_ERROR_BUG_REPORT_DISABLED=1` for V checks.
- Never weaken checks or oracles. Preserve negative, corruption, torn-write,
  ISR-context, expiry, and failing-seed tests; report missing or blocked
  evidence. Never fabricate observations, edit trust roots/workflows without
  explicit owner approval, or run `drift approve` on the owner's behalf.
- Update `CHANGELOG.md` under `## [Unreleased]` or use the `skip-changelog`
  label. On green code PRs, consider a
  [Countergreen](https://github.com/rad-ox/countergreen) test-adequacy review
  before merge and an [Assertide](https://github.com/rad-ox/assertide)
  evidence-bound check on completion/release handoffs.

## Verify

- Targeted: `make check-imports`, `make check-docs`, `make ext-probe`,
  `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`.
- Full: `make check` runs all checks plus `bridge-provenance`, `drift-check`,
  `drift-sweep`, and `drift-gate`. Report exactly what passed, failed, or was
  not run.
