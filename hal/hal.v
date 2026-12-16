// Module hal provides capability- and ownership-checked Hardware Abstraction Layer
// primitives (Hal, Pin, PeripheralClaim, Bus, Peripheral, Sample) bound to a
// validated embedded.board.Board. Exclusivity is enforced within one Hal controller
// instance (one controller per physical target board; cross-process arbitration is external).
// Built-in GPIO pin levels are host-simulated when no external provider is wired.
// Layer 1: imports embedded.board, base.{errors,clock,context}, collections.slots, tasks.byteio, sync.
module hal

import base.clock
import base.context as bctx
import base.errors
import collections.slots
import embedded.board
import sync
import tasks.byteio

// Local stable error codes for module embedded.hal (80300..80399).
pub const err_invalid_config = 80301
pub const err_uninitialized = 80302
pub const err_closed = 80303
pub const err_pin_busy = 80304
pub const err_stale_handle = 80305
pub const err_invalid_mode = 80306
pub const err_unsupported_capability = 80307
pub const err_transfer_too_large = 80308
pub const err_canceled = 80309
pub const err_deadline_exceeded = 80310
pub const err_provider_failed = 80311
pub const err_invalid_context = 80312
pub const err_pool_exhausted = 80313
pub const err_unknown_pin = 80314
pub const err_unknown_peripheral = 80315
pub const err_peripheral_busy = 80316

// PinLevel represents a discrete digital GPIO logic level. Zero value .unset fails closed.
pub enum PinLevel {
	unset
	low
	high
}

// PinMode declares the electrical/logical pin direction mode. Zero value .unset fails closed.
pub enum PinMode {
	unset
	input_floating
	input_pull_up
	input_pull_down
	output_push_pull
	output_open_drain
	alternate
}

// BusKind selects the serial peripheral bus protocol. Zero value .unset fails closed.
pub enum BusKind {
	unset
	i2c
	spi
	uart
}

// TransferMode selects bus transaction directionality. Zero value .unset fails closed.
pub enum TransferMode {
	unset
	read_only
	write_only
	write_then_read
	full_duplex
}

// SampleQuality tags raw hardware sample validity. Zero value .unset fails closed.
pub enum SampleQuality {
	unset
	valid
	saturated
	stale
	fault
}

// PeripheralState tracks explicit peripheral lifecycle state. Zero value .unset fails closed.
pub enum PeripheralState {
	unset
	closed
	open
}

// Pin is an opaque generational handle proving exclusive ownership of a claimed pin.
// Zero value Pin{} is invalid (is_valid() == false). Released handles are permanently invalidated.
pub struct Pin {
	handle slots.Handle
	id     u32
	func   board.PinFunction
	mode   PinMode
}

// is_valid reports whether p carries a valid generational handle.
pub fn (p Pin) is_valid() bool {
	return p.handle.is_valid() && p.func != .unset && p.mode != .unset
}

// pin_id returns the board pin identifier bound to p.
pub fn (p Pin) pin_id() u32 {
	return p.id
}

// function returns the validated PinFunction assigned to p.
pub fn (p Pin) function() board.PinFunction {
	return p.func
}

// mode returns the configured PinMode assigned to p.
pub fn (p Pin) mode() PinMode {
	return p.mode
}

// PeripheralClaim is an opaque generational handle proving exclusive reservation of
// a board peripheral and all of its declared pin_ids within a Hal controller.
// Zero value PeripheralClaim{} is invalid (is_valid() == false).
pub struct PeripheralClaim {
	handle    slots.Handle
	periph_id u32
	kind      board.PeripheralKind
}

// is_valid reports whether c carries a valid generational claim handle.
pub fn (c PeripheralClaim) is_valid() bool {
	return c.handle.is_valid() && c.kind != .unset
}

// peripheral_id returns the board peripheral ID reserved by c.
pub fn (c PeripheralClaim) peripheral_id() u32 {
	return c.periph_id
}

// kind returns the validated board.PeripheralKind reserved by c.
pub fn (c PeripheralClaim) kind() board.PeripheralKind {
	return c.kind
}

// Sample carries one raw hardware sample with monotonic timestamp and explicit quality.
pub struct Sample {
pub:
	channel   u32
	raw_value i64
	timestamp clock.Instant
	quality   SampleQuality
	valid     bool
}

// HalConfig configures pin/peripheral claim limits. Internally uses WrapPolicy.retire_slot
// so released handles are permanently invalidated and can never wrap back to match stale copies.
pub struct HalConfig {
pub:
	max_pins        int
	max_peripherals int
	max_generation  u32
}

struct PinRecord {
	pin_id u32
	func   board.PinFunction
	mode   PinMode
}

struct PeriphClaimRecord {
	periph_id u32
	kind      board.PeripheralKind
	bound     bool
}

// Hal manages exclusive pin and peripheral ownership plus host-simulated digital pin levels
// over a Board. Thread-safe via internal mutex. Single owner; call destroy() only after all
// concurrent threads have stopped using Hal (quiescence rule).
pub struct Hal {
mut:
	mtx            &sync.Mutex = unsafe { nil }
	brd            board.Board
	pin_claims     slots.SlotMap[PinRecord]
	periph_claims  slots.SlotMap[PeriphClaimRecord]
	pin_ids        []u32
	pin_claimed    []bool
	pin_levels     []PinLevel
	periph_ids     []u32
	periph_claimed []bool
	valid          bool
}

// BusTransferSpec describes one serialized bus transaction passed to BusProviderFn.
pub struct BusTransferSpec {
pub:
	kind    BusKind
	address u16
	mode    TransferMode
	tx_len  int
	rx_len  int
}

// BusTransferResult reports exact bytes transmitted and received in one bus transaction.
pub struct BusTransferResult {
pub:
	tx_bytes int
	rx_bytes int
}

// BusProviderFn executes a single serialized bus transaction (zero-boxing callback).
pub type BusProviderFn = fn (voidptr, &bctx.Context, BusTransferSpec, []u8, mut []u8) !BusTransferResult

// BusConfig explicitly configures a capability-checked serialized Bus.
pub struct BusConfig {
pub:
	peripheral_id      u32
	kind               BusKind
	clock_hz           u64
	max_transfer_bytes int
	provider_fn        BusProviderFn = unsafe { nil }
	user_data          voidptr
}

// Bus provides mutex-serialized, context-checked bus transactions bound to a claimed
// board peripheral. close() is terminal. Thread-safe; destroy() requires quiescence.
pub struct Bus {
mut:
	mtx         &sync.Mutex = unsafe { nil }
	cfg         BusConfig
	tx_count    u64
	bytes_moved u64
	closed      bool
	valid       bool
}

// PeripheralReadFn reads a raw Sample from a target peripheral (zero-boxing callback).
pub type PeripheralReadFn = fn (voidptr, &bctx.Context) !Sample

// PeripheralCloseFn releases optional provider state once on terminal Peripheral close/destroy.
pub type PeripheralCloseFn = fn (voidptr)

// PeripheralConfig configures an explicit-lifecycle Peripheral bound to a claimed Board peripheral.
// For kinds with a canonical capability (board.required_capability_for_peripheral != .unset),
// the canonical capability is enforced automatically; for .sensor, required_capability must be set.
pub struct PeripheralConfig {
pub:
	peripheral_id       u32
	expected_kind       board.PeripheralKind
	required_capability board.CapabilityKind
	read_fn             PeripheralReadFn  = unsafe { nil }
	close_fn            PeripheralCloseFn = unsafe { nil }
	user_data           voidptr
}

// Peripheral enforces explicit closed -> open -> closed (terminal) hardware lifecycle.
// Single owner; call close()/destroy() idempotently under -gc none.
pub struct Peripheral {
mut:
	cfg              PeripheralConfig
	cur_state        PeripheralState
	ever_closed      bool
	close_cb_invoked bool
	valid            bool
}

// is_transfer_mode_allowed reports whether mode is valid for bus protocol kind.
// - i2c:  read_only, write_only, write_then_read (full_duplex rejected)
// - spi:  read_only, write_only, write_then_read, full_duplex
// - uart: read_only, write_only, write_then_read (full_duplex rejected)
pub fn is_transfer_mode_allowed(kind BusKind, mode TransferMode) bool {
	if kind == .unset || mode == .unset {
		return false
	}
	return match kind {
		.spi { true }
		.i2c, .uart { mode != .full_duplex }
		.unset { false }
	}
}

fn bus_peripheral_kind(k BusKind) board.PeripheralKind {
	return match k {
		.i2c { .i2c_bus }
		.spi { .spi_bus }
		.uart { .uart_port }
		.unset { .unset }
	}
}

fn is_pin_mode_compatible(func board.PinFunction, mode PinMode) bool {
	return match func {
		.unset { false }
		.gpio_in { mode in [.input_floating, .input_pull_up, .input_pull_down] }
		.gpio_out { mode in [.output_push_pull, .output_open_drain] }
		else { mode == .alternate }
	}
}

fn pin_function_capability(func board.PinFunction) board.CapabilityKind {
	return match func {
		.unset { .unset }
		.gpio_in, .gpio_out { .gpio }
		.i2c_sda, .i2c_scl { .i2c }
		.spi_mosi, .spi_miso, .spi_sck, .spi_cs { .spi }
		.uart_tx, .uart_rx { .uart }
		.adc_in { .adc }
		.pwm_out { .pwm }
	}
}

fn map_ctx_error(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	if code == bctx.err_canceled {
		return errors.new_literal(err_canceled, .canceled, 'context canceled')
	}
	if code == bctx.err_deadline_exceeded {
		return errors.new_literal(err_deadline_exceeded, .timeout, 'context deadline exceeded')
	}
	return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
}

fn (h &Hal) find_pin_index(pin_id u32) int {
	for i in 0 .. h.pin_ids.len {
		if h.pin_ids[i] == pin_id {
			return i
		}
	}
	return -1
}

fn (h &Hal) find_periph_index(periph_id u32) int {
	for i in 0 .. h.periph_ids.len {
		if h.periph_ids[i] == periph_id {
			return i
		}
	}
	return -1
}

// new_hal constructs a thread-safe Hal backed by an owned clone of b.
pub fn new_hal(b &board.Board, cfg HalConfig) !Hal {
	if b == unsafe { nil } || !b.is_valid() || cfg.max_pins <= 0 || cfg.max_peripherals <= 0
		|| cfg.max_generation == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid hal config')
	}
	mut cloned_brd := b.clone() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to clone board')
	}
	mut ok := false
	mut pin_claims := slots.new_slot_map[PinRecord](slots.SlotMapConfig{
		capacity:       cfg.max_pins
		max_generation: cfg.max_generation
		wrap_policy:    .retire_slot
	}) or {
		errors.destroy_error(err)
		cloned_brd.destroy()
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid pin claim slot config')
	}
	mut periph_claims := slots.new_slot_map[PeriphClaimRecord](slots.SlotMapConfig{
		capacity:       cfg.max_peripherals
		max_generation: cfg.max_generation
		wrap_policy:    .retire_slot
	}) or {
		errors.destroy_error(err)
		pin_claims.destroy()
		cloned_brd.destroy()
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid peripheral claim slot config')
	}
	pcount := cloned_brd.pin_count()
	prcount := cloned_brd.peripheral_count()
	mut pin_ids := []u32{len: pcount, cap: pcount}
	mut pin_claimed := []bool{len: pcount, cap: pcount}
	mut pin_levels := []PinLevel{len: pcount, cap: pcount, init: PinLevel.low}
	mut periph_ids := []u32{len: prcount, cap: prcount}
	mut periph_claimed := []bool{len: prcount, cap: prcount}
	mut h := Hal{
		mtx:            sync.new_mutex()
		brd:            cloned_brd
		pin_claims:     pin_claims
		periph_claims:  periph_claims
		pin_ids:        pin_ids
		pin_claimed:    pin_claimed
		pin_levels:     pin_levels
		periph_ids:     periph_ids
		periph_claimed: periph_claimed
		valid:          true
	}
	defer {
		if !ok {
			h.destroy()
		}
	}
	for i in 0 .. pcount {
		pv := h.brd.pin_at(i) or {
			return errors.new_literal(err_invalid_config, .invalid_input, 'missing board pin')
		}
		h.pin_ids[i] = pv.id
	}
	for i in 0 .. prcount {
		prv := h.brd.peripheral_at(i) or {
			return errors.new_literal(err_invalid_config, .invalid_input, 'missing board peripheral')
		}
		h.periph_ids[i] = prv.id
	}
	ok = true
	return h
}

// claim_pin exclusively claims pin_id with validated function and compatible mode.
// Fails with err_pin_busy if pin_id is already claimed directly or reserved by a live peripheral.
pub fn (mut h Hal) claim_pin(pin_id u32, func board.PinFunction, mode PinMode) !Pin {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if func == .unset || mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset pin function or mode')
	}
	h.brd.validate_pin_claim(pin_id, func) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == board.err_unknown_pin {
			return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
		}
		if code == board.err_unsupported_function {
			return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported pin function')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid pin claim')
	}
	h.brd.require_capability(pin_function_capability(func)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported board capability for pin function')
	}
	if !is_pin_mode_compatible(func, mode) {
		return errors.new_literal(err_invalid_mode, .unsupported, 'incompatible pin mode')
	}
	pidx := h.find_pin_index(pin_id)
	if pidx < 0 {
		return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
	}
	if h.pin_claimed[pidx] {
		return errors.new_literal(err_pin_busy, .conflict, 'pin already claimed')
	}
	handle := h.pin_claims.insert(PinRecord{
		pin_id: pin_id
		func:   func
		mode:   mode
	}) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_exhausted {
			return errors.new_literal(err_pool_exhausted, .limit_exceeded, 'pin claim pool exhausted')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'pin claim failed')
	}
	h.pin_claimed[pidx] = true
	return Pin{
		handle: handle
		id:     pin_id
		func:   func
		mode:   mode
	}
}

// release_pin releases a claimed Pin handle and permanently invalidates all copies of it.
pub fn (mut h Hal) release_pin(pin Pin) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if !pin.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale pin handle')
	}
	rec := h.pin_claims.remove(pin.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale pin handle')
	}
	pidx := h.find_pin_index(rec.pin_id)
	if pidx >= 0 {
		h.pin_claimed[pidx] = false
	}
}

// claim_peripheral exclusively reserves periph_id (matching expected_kind) and all its
// declared pin_ids atomically. Fails with err_peripheral_busy or err_pin_busy on conflict.
pub fn (mut h Hal) claim_peripheral(periph_id u32, expected_kind board.PeripheralKind) !PeripheralClaim {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if expected_kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset peripheral kind')
	}
	h.brd.validate_peripheral(periph_id, expected_kind) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown peripheral')
	}
	idx := h.find_periph_index(periph_id)
	if idx < 0 {
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown peripheral')
	}
	if h.periph_claimed[idx] {
		return errors.new_literal(err_peripheral_busy, .conflict, 'peripheral already claimed')
	}
	pv := h.brd.find_peripheral(periph_id) or {
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown peripheral')
	}
	for pid in pv.pin_ids {
		pidx := h.find_pin_index(pid)
		if pidx < 0 {
			return errors.new_literal(err_unknown_pin, .not_found, 'unknown peripheral pin')
		}
		if h.pin_claimed[pidx] {
			return errors.new_literal(err_pin_busy, .conflict, 'peripheral pin already claimed')
		}
	}
	handle := h.periph_claims.insert(PeriphClaimRecord{
		periph_id: periph_id
		kind:      expected_kind
	}) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_exhausted {
			return errors.new_literal(err_pool_exhausted, .limit_exceeded, 'peripheral claim pool exhausted')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'peripheral claim failed')
	}
	h.periph_claimed[idx] = true
	for pid in pv.pin_ids {
		pidx := h.find_pin_index(pid)
		if pidx >= 0 {
			h.pin_claimed[pidx] = true
		}
	}
	return PeripheralClaim{
		handle:    handle
		periph_id: periph_id
		kind:      expected_kind
	}
}

// release_peripheral releases a PeripheralClaim and all its reserved pins atomically,
// permanently invalidating all copies of claim. Caller must close()/destroy() any Bus
// or Peripheral bound to claim before releasing it.
pub fn (mut h Hal) release_peripheral(claim PeripheralClaim) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if !claim.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale peripheral claim')
	}
	rec := h.periph_claims.remove(claim.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale peripheral claim')
	}
	idx := h.find_periph_index(rec.periph_id)
	if idx >= 0 {
		h.periph_claimed[idx] = false
	}
	if pv := h.brd.find_peripheral(rec.periph_id) {
		for pid in pv.pin_ids {
			pidx := h.find_pin_index(pid)
			if pidx >= 0 {
				h.pin_claimed[pidx] = false
			}
		}
	}
}

// read_pin reads the current host-simulated PinLevel of a live claimed Pin handle.
pub fn (mut h Hal) read_pin(pin Pin) !PinLevel {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if !pin.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale pin handle')
	}
	rec := h.pin_claims.get_checked(pin.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale pin handle')
	}
	pidx := h.find_pin_index(rec.pin_id)
	if pidx < 0 {
		return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
	}
	return h.pin_levels[pidx]
}

// write_pin sets the host-simulated output PinLevel of a live output-mode Pin handle.
pub fn (mut h Hal) write_pin(pin Pin, level PinLevel) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if level == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset pin level')
	}
	if !pin.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale pin handle')
	}
	rec := h.pin_claims.get_checked(pin.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale pin handle')
	}
	if rec.mode != .output_push_pull && rec.mode != .output_open_drain {
		return errors.new_literal(err_invalid_mode, .unsupported, 'cannot write non-output pin')
	}
	pidx := h.find_pin_index(rec.pin_id)
	if pidx < 0 {
		return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
	}
	h.pin_levels[pidx] = level
}

// set_simulated_input_level injects a host-simulated external digital level on a declared board pin.
pub fn (mut h Hal) set_simulated_input_level(pin_id u32, level PinLevel) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if level == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset pin level')
	}
	pidx := h.find_pin_index(pin_id)
	if pidx < 0 {
		return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
	}
	h.pin_levels[pidx] = level
}

// claimed_count returns the number of currently claimed standalone pins.
pub fn (mut h Hal) claimed_count() int {
	if !h.valid || h.mtx == unsafe { nil } {
		return 0
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	return if h.valid { h.pin_claims.len() } else { 0 }
}

// is_pin_claimed reports whether pin_id is currently reserved (directly or via a claimed peripheral).
pub fn (mut h Hal) is_pin_claimed(pin_id u32) bool {
	if !h.valid || h.mtx == unsafe { nil } {
		return false
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return false
	}
	pidx := h.find_pin_index(pin_id)
	return pidx >= 0 && h.pin_claimed[pidx]
}

// is_peripheral_claimed reports whether periph_id is currently exclusively reserved.
pub fn (mut h Hal) is_peripheral_claimed(periph_id u32) bool {
	if !h.valid || h.mtx == unsafe { nil } {
		return false
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return false
	}
	idx := h.find_periph_index(periph_id)
	return idx >= 0 && h.periph_claimed[idx]
}

// is_valid reports whether h is initialized and not destroyed.
pub fn (h &Hal) is_valid() bool {
	return h.valid
}

// destroy releases Hal mutex, cloned board, and slot storage idempotently under -gc none.
// Caller must ensure quiescence (no concurrent threads accessing h) before destroy().
pub fn (mut h Hal) destroy() {
	if h.mtx != unsafe { nil } {
		h.mtx.destroy()
		unsafe { free(h.mtx) }
		h.mtx = unsafe { nil }
	}
	if h.pin_ids.cap > 0 {
		unsafe { h.pin_ids.free() }
	}
	if h.pin_claimed.cap > 0 {
		unsafe { h.pin_claimed.free() }
	}
	if h.pin_levels.cap > 0 {
		unsafe { h.pin_levels.free() }
	}
	if h.periph_ids.cap > 0 {
		unsafe { h.periph_ids.free() }
	}
	if h.periph_claimed.cap > 0 {
		unsafe { h.periph_claimed.free() }
	}
	h.brd.destroy()
	h.pin_claims.destroy()
	h.periph_claims.destroy()
	h = Hal{}
}

// is_claim_live reports whether claim is currently live and bound to this Hal instance.
pub fn (mut h Hal) is_claim_live(claim PeripheralClaim) bool {
	if !h.valid || h.mtx == unsafe { nil } || !claim.is_valid() {
		return false
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return false
	}
	rec := h.periph_claims.get_checked(claim.handle) or {
		errors.destroy_error(err)
		return false
	}
	return rec.periph_id == claim.periph_id && rec.kind == claim.kind
}

// require_capability checks whether the Hal's target board explicitly supports kind.
pub fn (mut h Hal) require_capability(kind board.CapabilityKind) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.brd.require_capability(kind) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported board capability')
	}
}

fn (mut h Hal) bind_claim_for_bus(claim PeripheralClaim, cfg BusConfig) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if !claim.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale peripheral claim')
	}
	rec := h.periph_claims.get_checked(claim.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign peripheral claim')
	}
	if rec.periph_id != claim.periph_id || rec.kind != claim.kind {
		return errors.new_literal(err_stale_handle, .conflict, 'peripheral claim metadata mismatch')
	}
	if rec.bound {
		return errors.new_literal(err_peripheral_busy, .conflict, 'peripheral claim already bound to an adapter')
	}
	if claim.peripheral_id() != cfg.peripheral_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'bus peripheral_id does not match claim')
	}
	expected_pkind := bus_peripheral_kind(cfg.kind)
	if claim.kind() != expected_pkind {
		return errors.new_literal(err_invalid_config, .invalid_input, 'peripheral claim kind mismatch')
	}
	h.brd.validate_peripheral(cfg.peripheral_id, expected_pkind) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown bus peripheral')
	}
	h.brd.require_capability(board.required_capability_for_peripheral(expected_pkind)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported bus capability')
	}
	pv := h.brd.find_peripheral(cfg.peripheral_id) or {
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown bus peripheral')
	}
	if cfg.clock_hz > pv.max_clock_hz {
		return errors.new_literal(err_invalid_config, .invalid_input, 'bus clock exceeds peripheral maximum')
	}
	h.periph_claims.replace(claim.handle, PeriphClaimRecord{
		periph_id: rec.periph_id
		kind:      rec.kind
		bound:     true
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'failed to bind peripheral claim')
	}
}

fn (mut h Hal) bind_claim_for_peripheral(claim PeripheralClaim, cfg PeripheralConfig) ! {
	if !h.valid || h.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	h.mtx.@lock()
	defer {
		h.mtx.unlock()
	}
	if !h.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized hal')
	}
	if !claim.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid or stale peripheral claim')
	}
	rec := h.periph_claims.get_checked(claim.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign peripheral claim')
	}
	if rec.periph_id != claim.periph_id || rec.kind != claim.kind {
		return errors.new_literal(err_stale_handle, .conflict, 'peripheral claim metadata mismatch')
	}
	if rec.bound {
		return errors.new_literal(err_peripheral_busy, .conflict, 'peripheral claim already bound to an adapter')
	}
	if claim.peripheral_id() != cfg.peripheral_id || claim.kind() != cfg.expected_kind {
		return errors.new_literal(err_invalid_config, .invalid_input, 'peripheral claim mismatch')
	}
	h.brd.validate_peripheral(cfg.peripheral_id, cfg.expected_kind) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown peripheral')
	}
	canon := board.required_capability_for_peripheral(cfg.expected_kind)
	if canon != .unset {
		if cfg.required_capability != .unset && cfg.required_capability != canon {
			return errors.new_literal(err_invalid_config, .invalid_input, 'peripheral capability mismatch')
		}
		h.brd.require_capability(canon) or {
			errors.destroy_error(err)
			return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported peripheral capability')
		}
	} else {
		if cfg.required_capability == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'sensor requires explicit required_capability')
		}
		h.brd.require_capability(cfg.required_capability) or {
			errors.destroy_error(err)
			return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported peripheral capability')
		}
	}
	h.periph_claims.replace(claim.handle, PeriphClaimRecord{
		periph_id: rec.periph_id
		kind:      rec.kind
		bound:     true
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'failed to bind peripheral claim')
	}
}

// new_bus validates a live single-use PeripheralClaim against h, board capability, and clock limits,
// constructing a serialized Bus. Rejects released, foreign, or already-bound claims.
// max_transfer_bytes is capped at max_int - 64 to match byte-slice allocation headroom in copy_to_bus.
pub fn new_bus(mut h Hal, claim PeripheralClaim, cfg BusConfig) !Bus {
	if cfg.kind == .unset || cfg.clock_hz == 0 || cfg.max_transfer_bytes <= 0
		|| cfg.max_transfer_bytes > max_int - 64 || cfg.provider_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid bus config')
	}
	h.bind_claim_for_bus(claim, cfg)!
	return Bus{
		mtx:   sync.new_mutex()
		cfg:   cfg
		valid: true
	}
}

// transfer performs one mutex-serialized, context-checked bus transaction.
// Context is checked both before acquiring the bus lock and immediately after acquiring it.
pub fn (mut bus Bus) transfer(ctx &bctx.Context, address u16, mode TransferMode, tx []u8, mut rx []u8) !BusTransferResult {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized bus')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid bus context')
	}
	if mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset transfer mode')
	}
	if !is_transfer_mode_allowed(bus.cfg.kind, mode) {
		return errors.new_literal(err_invalid_mode, .unsupported, 'unsupported transfer mode for bus kind')
	}
	if bus.cfg.kind == .uart && address != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'uart transfer requires zero address')
	}
	if mode == .full_duplex && (tx.len == 0 || tx.len != rx.len) {
		return errors.new_literal(err_invalid_mode, .unsupported, 'full duplex requires equal non-empty tx and rx')
	}
	if mode == .read_only && (rx.len == 0 || tx.len != 0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'read_only requires empty tx and non-empty rx')
	}
	if mode == .write_only && (tx.len == 0 || rx.len != 0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'write_only requires non-empty tx and empty rx')
	}
	if mode == .write_then_read && (tx.len == 0 || rx.len == 0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'write_then_read requires non-empty tx and rx')
	}
	if tx.len > bus.cfg.max_transfer_bytes || rx.len > bus.cfg.max_transfer_bytes {
		return errors.new_literal(err_transfer_too_large, .limit_exceeded, 'transfer exceeds max_transfer_bytes')
	}
	ctx.check() or {
		return map_ctx_error(err)
	}
	bus.mtx.@lock()
	defer {
		bus.mtx.unlock()
	}
	if !bus.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized bus')
	}
	if bus.closed {
		return errors.new_literal(err_closed, .closed, 'bus is closed')
	}
	ctx.check() or {
		return map_ctx_error(err)
	}
	spec := BusTransferSpec{
		kind:    bus.cfg.kind
		address: address
		mode:    mode
		tx_len:  tx.len
		rx_len:  rx.len
	}
	res := bus.cfg.provider_fn(bus.cfg.user_data, ctx, spec, tx, mut rx) or {
		code := errors.code_of(err)
		if code == bctx.err_canceled || code == bctx.err_deadline_exceeded {
			return map_ctx_error(err)
		}
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'bus provider failed')
	}
	if res.tx_bytes < 0 || res.tx_bytes > tx.len || res.rx_bytes < 0 || res.rx_bytes > rx.len {
		return errors.new_literal(err_provider_failed, .unavailable, 'bus provider returned invalid byte counts')
	}
	bus.tx_count = if bus.tx_count == max_u64 { max_u64 } else { bus.tx_count + 1 }
	moved := u64(res.tx_bytes) + u64(res.rx_bytes)
	bus.bytes_moved = if bus.bytes_moved > max_u64 - moved {
		max_u64
	} else {
		bus.bytes_moved + moved
	}
	return res
}

// write_bytes performs a write-only serialized bus transaction.
pub fn (mut bus Bus) write_bytes(ctx &bctx.Context, address u16, src []u8) !int {
	mut empty := []u8{}
	res := bus.transfer(ctx, address, .write_only, src, mut empty)!
	return res.tx_bytes
}

// read_bytes performs a read-only serialized bus transaction into dst.
pub fn (mut bus Bus) read_bytes(ctx &bctx.Context, address u16, mut dst []u8) !int {
	empty := []u8{}
	res := bus.transfer(ctx, address, .read_only, empty, mut dst)!
	return res.rx_bytes
}

// copy_to_bus streams bounded chunks from reader onto bus up to EOF, recording exact
// completed progress in progress (even on error) and checking ctx on every chunk.
pub fn (mut bus Bus) copy_to_bus(mut ctx bctx.Context, mut reader byteio.ReaderRef, address u16, chunk_size int, mut progress &byteio.TransferProgress) !u64 {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized bus')
	}
	if progress == unsafe { nil } || chunk_size <= 0 || chunk_size > bus.cfg.max_transfer_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid copy_to_bus config')
	}
	if bus.cfg.kind == .uart && address != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'uart transfer requires zero address')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid bus context')
	}
	ctx.check() or {
		return map_ctx_error(err)
	}
	if !bus.is_open() {
		return errors.new_literal(err_closed, .closed, 'bus is closed')
	}
	mut chunk := []u8{len: chunk_size, cap: chunk_size}
	defer {
		unsafe { chunk.free() }
	}
	mut total_written := u64(0)
	chunk_u64 := u64(chunk_size)
	for {
		ctx.check() or {
			return map_ctx_error(err)
		}
		if progress.bytes_read > max_u64 - chunk_u64
			|| progress.bytes_written > max_u64 - chunk_u64 || total_written > max_u64 - chunk_u64 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'transfer progress counter overflow')
		}
		n := reader.read(mut chunk) or {
			if byteio.is_eof(err) {
				errors.destroy_error(err)
				break
			}
			errors.destroy_error(err)
			return errors.new_literal(err_provider_failed, .unavailable, 'reader failed')
		}
		if n < 0 || n > chunk_size {
			return errors.new_literal(err_provider_failed, .unavailable, 'reader returned invalid byte count')
		}
		if n == 0 {
			return errors.new_literal(err_provider_failed, .unavailable, 'reader made zero progress without eof')
		}
		progress.bytes_read += u64(n)
		mut off := 0
		for off < n {
			ctx.check() or {
				return map_ctx_error(err)
			}
			written := bus.write_bytes(&ctx, address, chunk[off..n])!
			if written <= 0 || written > n - off {
				return errors.new_literal(err_provider_failed, .unavailable, 'bus made zero or invalid progress during copy')
			}
			progress.bytes_written += u64(written)
			total_written += u64(written)
			off += written
		}
	}
	return total_written
}

// is_open reports whether bus is valid and not closed (synchronized).
pub fn (mut bus Bus) is_open() bool {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return false
	}
	bus.mtx.@lock()
	defer {
		bus.mtx.unlock()
	}
	return bus.valid && !bus.closed
}

// transfer_count returns total completed transfers executed on bus (synchronized).
pub fn (mut bus Bus) transfer_count() u64 {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return 0
	}
	bus.mtx.@lock()
	defer {
		bus.mtx.unlock()
	}
	return if bus.valid { bus.tx_count } else { u64(0) }
}

// bytes_transferred returns total bytes transferred across completed bus transactions (synchronized).
pub fn (mut bus Bus) bytes_transferred() u64 {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return 0
	}
	bus.mtx.@lock()
	defer {
		bus.mtx.unlock()
	}
	return if bus.valid { bus.bytes_moved } else { u64(0) }
}

// close transitions bus to closed terminally and idempotently (synchronized).
pub fn (mut bus Bus) close() ! {
	if !bus.valid || bus.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized bus')
	}
	bus.mtx.@lock()
	defer {
		bus.mtx.unlock()
	}
	if !bus.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized bus')
	}
	bus.closed = true
}

// destroy closes and releases bus mutex idempotently under -gc none (requires quiescence).
pub fn (mut bus Bus) destroy() {
	if bus.mtx != unsafe { nil } {
		bus.mtx.destroy()
		unsafe { free(bus.mtx) }
		bus.mtx = unsafe { nil }
	}
	bus = Bus{}
}

// new_peripheral validates a live single-use PeripheralClaim against h and board capability,
// constructing a closed Peripheral. Rejects released, foreign, or already-bound claims.
pub fn new_peripheral(mut h Hal, claim PeripheralClaim, cfg PeripheralConfig) !Peripheral {
	if cfg.expected_kind == .unset || cfg.read_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid peripheral config')
	}
	h.bind_claim_for_peripheral(claim, cfg)!
	return Peripheral{
		cfg:       cfg
		cur_state: .closed
		valid:     true
	}
}

// open transitions a valid never-closed Peripheral into .open.
// Reopening after close() fails closed with err_closed (terminal close).
pub fn (mut p Peripheral) open() ! {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized peripheral')
	}
	if p.ever_closed {
		return errors.new_literal(err_closed, .closed, 'peripheral is terminally closed')
	}
	p.cur_state = .open
}

// close transitions p to .closed terminally and invokes optional close_fn at most once.
pub fn (mut p Peripheral) close() ! {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized peripheral')
	}
	p.cur_state = .closed
	p.ever_closed = true
	if !p.close_cb_invoked && p.cfg.close_fn != unsafe { nil } {
		p.close_cb_invoked = true
		p.cfg.close_fn(p.cfg.user_data)
	}
}

// state returns the current PeripheralState (.unset if uninitialized).
pub fn (p &Peripheral) state() PeripheralState {
	return if p.valid { p.cur_state } else { .unset }
}

// peripheral_id returns the board peripheral ID bound to p.
pub fn (p &Peripheral) peripheral_id() u32 {
	return if p.valid { p.cfg.peripheral_id } else { 0 }
}

// read_sample reads one raw Sample from an open Peripheral after checking ctx.
pub fn (mut p Peripheral) read_sample(ctx &bctx.Context) !Sample {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized peripheral')
	}
	if p.cur_state != .open {
		return errors.new_literal(err_closed, .closed, 'peripheral is closed')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid peripheral context')
	}
	ctx.check() or {
		return map_ctx_error(err)
	}
	s := p.cfg.read_fn(p.cfg.user_data, ctx) or {
		code := errors.code_of(err)
		if code == bctx.err_canceled || code == bctx.err_deadline_exceeded {
			return map_ctx_error(err)
		}
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'peripheral read failed')
	}
	ctx.check() or {
		return map_ctx_error(err)
	}
	return s
}

// destroy closes p (invoking close_fn at most once) and resets state idempotently.
pub fn (mut p Peripheral) destroy() {
	if p.valid {
		if !p.close_cb_invoked && p.cfg.close_fn != unsafe { nil } {
			p.close_cb_invoked = true
			p.cfg.close_fn(p.cfg.user_data)
		}
	}
	p = Peripheral{}
}
