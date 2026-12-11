# Module `embedded.board`

**Import:** `import embedded.board` · **V6 surface:** `embedded.board` · **Layer:** 0 · **Error codes:** `80100..80199`

Single authoritative target hardware inventory (`Board`, `PinSpec`,
`PeripheralSpec`, `Capability`, `BoardProvider`). Never fabricates or infers
unverified hardware capabilities: any unlisted `CapabilityKind` resolves to
`CapabilityState.unknown`.

## Runtime Dependencies

- Internal: none (Layer 0)
- External: `base.errors`, `base.realtime`

## Error Codes (`80100..80199`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80101` | `invalid_input` | Empty board id/revision/arch, invalid `ExecutionProfile`, `.unset` enum, empty pin label/functions, contradictory DMA spec, nil provider callback |
| `err_uninitialized` | `80102` | `invalid_input` | Operation on zero-value or destroyed `Board` / `BoardProvider` |
| `err_duplicate_pin` | `80103` | `conflict` | Duplicate `PinSpec.id` or duplicate `PinFunction` on same pin |
| `err_duplicate_peripheral` | `80104` | `conflict` | Duplicate `PeripheralSpec.id` or duplicate `pin_ids` entry |
| `err_duplicate_capability` | `80105` | `conflict` | Duplicate `Capability.kind` entry |
| `err_unknown_pin` | `80106` | `not_found` | Referenced pin ID not declared on board |
| `err_unsupported_function` | `80107` | `unsupported` | Pin does not support requested `PinFunction` |
| `err_unsupported_capability` | `80108` | `unsupported` | Required `CapabilityKind` is `.unknown` or `.unsupported` |
| `err_provider_failed` | `80109` | `unavailable` | `BoardProvider` callback failed or returned invalid `Board` |
| `err_unknown_peripheral` | `80110` | `not_found` | Referenced peripheral ID not declared or kind mismatch |

## Public API

- `pub enum CapabilityState { unset, unknown, supported, unsupported }`
- `pub enum CapabilityKind { unset, gpio, i2c, spi, uart, pwm, adc, dma, watchdog_hw, flash_xip, low_power_sleep, rtc, timer, can, ble }`
- `pub enum PinFunction { unset, gpio_in, gpio_out, i2c_sda, i2c_scl, spi_mosi, spi_miso, spi_sck, spi_cs, uart_tx, uart_rx, adc_in, pwm_out }`
- `pub enum PeripheralKind { unset, gpio_port, i2c_bus, spi_bus, uart_port, adc_unit, pwm_unit, timer_unit, flash_controller, watchdog_timer, sensor }`
- `pub struct Capability { pub: kind CapabilityKind, state CapabilityState }`
- `pub struct PinSpec { pub: id u32, label string, functions []PinFunction }`
- `pub struct PinView { pub: id u32, label string, functions []PinFunction }` (non-owning)
- `pub struct PeripheralSpec { pub: id u32, name string, kind PeripheralKind, base_addr u64, pin_ids []u32, max_clock_hz u64, dma_capable bool }`
- `pub struct PeripheralView { pub: id u32, name string, kind PeripheralKind, base_addr u64, pin_ids []u32, max_clock_hz u64, dma_capable bool }` (non-owning)
- `pub struct BoardConfig { pub: id string, revision string, arch string, profile &realtime.ExecutionProfile, pins []PinSpec, peripherals []PeripheralSpec, capabilities []Capability }`
- `pub type BoardProviderFn = fn (voidptr) !Board`
- `pub fn required_capability_for_peripheral(kind PeripheralKind) CapabilityKind`
- `pub fn new_board(cfg BoardConfig) !Board`
- `pub fn new_board_provider(describe_fn BoardProviderFn, user_data voidptr) !BoardProvider`
- `pub fn describe(provider BoardProvider) !Board`
- `Board`: `is_valid()`, `id()`, `revision()`, `arch()`, `target_name()`,
  `memory_mode()`, `scheduling()`, `clone_profile() !realtime.ExecutionProfile`,
  `pin_count()`, `peripheral_count()`, `capability_count()`,
  `pin_at(index) ?PinView`, `peripheral_at(index) ?PeripheralView`,
  `capability_at(index) ?Capability`,
  `find_pin(pin_id) ?PinView`, `find_peripheral(periph_id) ?PeripheralView`,
  `capability(kind) CapabilityState`, `supports(kind) bool`,
  `require_capability(kind) !`, `supports_pin_function(pin_id, func) bool`,
  `validate_pin_claim(pin_id, func) !`,
  `validate_peripheral(periph_id, expected_kind) !`, `clone() !Board`,
  `destroy()`

## Invariants & Ownership

- `BoardConfig.profile` is explicitly borrowed (`&realtime.ExecutionProfile`);
  `new_board` deep-clones all strings, nested pin/peripheral slices, and
  `ExecutionProfile` with rollback on validation failure so callers can destroy
  their inputs immediately after `new_board()` returns.
- Every `PeripheralSpec.pin_ids` entry must exist in `cfg.pins`; any peripheral
  whose canonical capability (`required_capability_for_peripheral`) or `.dma`
  (when `dma_capable: true`) is explicitly declared `.unsupported` fails
  construction with `err_invalid_config`.
- `find_pin` / `find_peripheral` / `*_at` are total lookups returning `none` on
  absent ID or invalid `Board`. `Board.destroy()` is strictly idempotent;
  `PinView` / `PeripheralView` are non-owning views invalidated on `destroy()`.
