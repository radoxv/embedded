# Module `embedded.hal`

**Import:** `import embedded.hal` · **V6 surface:** `embedded.hal` · **Layer:** 1 · **Error codes:** `80300..80399`

Capability- and ownership-checked Hardware Abstraction Layer (`Hal`, `Pin`,
`Bus`, `Peripheral`, `Sample`) bound to a validated `board.Board`. Prohibits
arbitrary unvalidated pin/register access and double pin claims.

## Runtime Dependencies

- Internal: `embedded.board`
- External: `base.errors`, `base.clock`, `base.context`, `collections.slots`,
  `tasks.byteio`, `sync`

## Error Codes (`80300..80399`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80301` | `invalid_input` | Invalid config, `.unset` enum, nil provider callback, clock exceeding peripheral max |
| `err_uninitialized` | `80302` | `invalid_input` | Operation on zero-value or destroyed `Hal` / `Bus` / `Peripheral` |
| `err_closed` | `80303` | `closed` | Operation on closed `Bus` or `Peripheral` |
| `err_pin_busy` | `80304` | `conflict` | Physical pin already claimed by another live `Pin` handle |
| `err_stale_handle` | `80305` | `conflict` | Released, wrong-HAL, or invalid `Pin` handle |
| `err_invalid_mode` | `80306` | `unsupported` | Mode incompatible with pin function or write attempted on input pin |
| `err_unsupported_capability` | `80307` | `unsupported` | Board lacks required capability for requested pin/bus/peripheral |
| `err_transfer_too_large` | `80308` | `limit_exceeded` | Bus `tx`/`rx` length exceeds `max_transfer_bytes` |
| `err_canceled` | `80309` | `canceled` | `base.context.Context` canceled |
| `err_deadline_exceeded` | `80310` | `timeout` | `base.context.Context` deadline exceeded |
| `err_provider_failed` | `80311` | `unavailable` | Underlying bus or peripheral provider returned an error |
| `err_invalid_context` | `80312` | `invalid_input` | Uninitialized `base.context.Context` |
| `err_pool_exhausted` | `80313` | `limit_exceeded` | `Hal` pin claim capacity (`max_pins`) reached |
| `err_unknown_pin` | `80314` | `not_found` | Pin ID not declared on board |
| `err_unknown_peripheral` | `80315` | `not_found` | Peripheral ID not declared or kind mismatch |
| `err_peripheral_busy` | `80316` | `conflict` | Physical peripheral already reserved by another live `PeripheralClaim` |

## Public API

- `pub enum PinLevel { unset, low, high }`
- `pub enum PinMode { unset, input_floating, input_pull_up, input_pull_down, output_push_pull, output_open_drain, alternate }`
- `pub enum BusKind { unset, i2c, spi, uart }`
- `pub enum TransferMode { unset, read_only, write_only, write_then_read, full_duplex }`
- `pub enum SampleQuality { unset, valid, saturated, stale, fault }`
- `pub enum PeripheralState { unset, closed, open }`
- `pub fn is_transfer_mode_allowed(kind BusKind, mode TransferMode) bool`
- `Pin`: opaque generational handle (`is_valid()`, `pin_id()`, `function()`, `mode()`)
- `PeripheralClaim`: opaque generational handle reserving a peripheral and all its `pin_ids` (`is_valid()`, `peripheral_id()`, `kind()`)
- `Sample`: value struct (`channel u32`, `raw_value i64`, `timestamp clock.Instant`, `quality SampleQuality`, `valid bool`)
- `BusTransferResult`: value struct (`tx_bytes int`, `rx_bytes int`)
- `Hal`: `new_hal(b &board.Board, cfg HalConfig) !Hal`,
  `claim_pin(pin_id, func, mode) !Pin`, `release_pin(pin) !`,
  `claim_peripheral(periph_id, expected_kind) !PeripheralClaim`,
  `release_peripheral(claim) !`, `is_claim_live(claim) bool`,
  `require_capability(kind) !`,
  `read_pin(pin) !PinLevel`, `write_pin(pin, level) !`,
  `set_simulated_input_level(pin_id, level) !`, `claimed_count()`,
  `is_pin_claimed(pin_id)`, `is_peripheral_claimed(periph_id)`,
  `is_valid()`, `destroy()`
- `Bus`: `new_bus(mut h Hal, claim PeripheralClaim, cfg BusConfig) !Bus`,
  `transfer(ctx &bctx.Context, address u16, mode TransferMode, tx []u8, mut rx []u8) !BusTransferResult`,
  `write_bytes(ctx &bctx.Context, address u16, src []u8) !int`,
  `read_bytes(ctx &bctx.Context, address u16, mut dst []u8) !int`,
  `copy_to_bus(mut ctx bctx.Context, mut reader byteio.ReaderRef, address u16, chunk_size int, mut progress &byteio.TransferProgress) !u64`,
  `is_open()`, `transfer_count()`, `bytes_transferred()`, `close() !`, `destroy()`
- `Peripheral`: `new_peripheral(mut h Hal, claim PeripheralClaim, cfg PeripheralConfig) !Peripheral`,
  `open() !`, `close() !`, `state()`, `peripheral_id()`,
  `read_sample(ctx &bctx.Context) !Sample`, `destroy()`

## Invariants & Concurrency

- `Hal` enforces exclusive pin and peripheral ownership within one `Hal`
  controller via an internal mutex + `slots.WrapPolicy.retire_slot`: claiming a
  peripheral atomically reserves all of its `pin_ids`, and releasing any `Pin`
  or `PeripheralClaim` permanently invalidates all copies. `new_bus` and
  `new_peripheral` verify claim liveness against `h` under its mutex and bind
  the claim for single use (rejecting released/foreign claims with
  `err_stale_handle` and duplicate bindings with `err_peripheral_busy`). Built-in
  GPIO levels are host-simulated (`set_simulated_input_level`).
- `Bus` enforces the `BusKind x TransferMode` matrix and direction lengths
  (`.read_only` requires empty `tx`/non-empty `rx`; `.write_only` requires
  non-empty `tx`/empty `rx`; `.write_then_read` requires both non-empty;
  `.full_duplex` is SPI-only; `.uart` requires `address == 0`), loops until
  each chunk is completely written in `copy_to_bus` (failing closed on zero
  progress), checks `ctx.check()` before and after acquiring the bus mutex, and
  serializes all transfers, counters, and terminal `close()`.
- `Peripheral` enforces canonical board capabilities (`board.required_capability_for_peripheral`),
  terminal `closed -> open -> closed` lifecycle (reopening returns `err_closed`),
  and invokes optional `close_fn` at most once.
