// Module board provides an explicit, fail-closed hardware and target inventory
// (Board, PinSpec, PeripheralSpec, Capability, BoardProvider) with zero
// unverified hardware inference. Layer 0: imports base.errors and base.realtime only.
module board

import base.errors
import base.realtime

// Local stable error codes for module embedded.board (80100..80199).
pub const err_invalid_config = 80101
pub const err_uninitialized = 80102
pub const err_duplicate_pin = 80103
pub const err_duplicate_peripheral = 80104
pub const err_duplicate_capability = 80105
pub const err_unknown_pin = 80106
pub const err_unsupported_function = 80107
pub const err_unsupported_capability = 80108
pub const err_provider_failed = 80109
pub const err_unknown_peripheral = 80110

// CapabilityState distinguishes explicitly supported, unsupported, and unknown
// hardware capabilities. Zero value .unset fails closed.
pub enum CapabilityState {
	unset
	unknown
	supported
	unsupported
}

// CapabilityKind enumerates target hardware capabilities tracked by Board.
// Zero value .unset fails closed.
pub enum CapabilityKind {
	unset
	gpio
	i2c
	spi
	uart
	pwm
	adc
	dma
	watchdog_hw
	flash_xip
	low_power_sleep
	rtc
	timer
	can
	ble
}

// PinFunction enumerates logical functions supported by a physical pin.
// Zero value .unset fails closed.
pub enum PinFunction {
	unset
	gpio_in
	gpio_out
	i2c_sda
	i2c_scl
	spi_mosi
	spi_miso
	spi_sck
	spi_cs
	uart_tx
	uart_rx
	adc_in
	pwm_out
}

// PeripheralKind enumerates logical peripheral classes on a target board.
// Zero value .unset fails closed.
pub enum PeripheralKind {
	unset
	gpio_port
	i2c_bus
	spi_bus
	uart_port
	adc_unit
	pwm_unit
	timer_unit
	flash_controller
	watchdog_timer
	sensor
}

// Capability pairs a CapabilityKind with its explicitly declared CapabilityState.
pub struct Capability {
pub:
	kind  CapabilityKind
	state CapabilityState
}

// PinSpec declares a physical pin's identity, label, and supported functions.
pub struct PinSpec {
pub:
	id        u32
	label     string
	functions []PinFunction
}

// PinView is a non-owning read-only view of a validated board pin (no destroy()).
// Valid strictly while the owning Board remains alive.
pub struct PinView {
pub:
	id        u32
	label     string
	functions []PinFunction
}

// PeripheralSpec declares a peripheral on a target board and its bound pin IDs.
pub struct PeripheralSpec {
pub:
	id           u32
	name         string
	kind         PeripheralKind
	base_addr    u64
	pin_ids      []u32
	max_clock_hz u64
	dma_capable  bool
}

// PeripheralView is a non-owning read-only view of a validated peripheral (no destroy()).
// Valid strictly while the owning Board remains alive.
pub struct PeripheralView {
pub:
	id           u32
	name         string
	kind         PeripheralKind
	base_addr    u64
	pin_ids      []u32
	max_clock_hz u64
	dma_capable  bool
}

// BoardConfig supplies the explicit target inventory for constructing a Board.
// profile is borrowed and deep-cloned during new_board(); caller retains ownership.
pub struct BoardConfig {
pub:
	id           string
	revision     string
	arch         string
	profile      &realtime.ExecutionProfile = unsafe { nil }
	pins         []PinSpec
	peripherals  []PeripheralSpec
	capabilities []Capability
}

// BoardProviderFn produces a validated Board from an explicit target provider.
pub type BoardProviderFn = fn (voidptr) !Board

// BoardProvider is a zero-boxing handle to an explicit target board descriptor provider.
// Zero value BoardProvider{} is invalid and fails closed in describe().
pub struct BoardProvider {
	describe_fn BoardProviderFn = unsafe { nil }
	user_data   voidptr
}

// Board is the single authoritative immutable target capability and hardware inventory.
// Zero value Board{} is invalid (is_valid() == false). Single owner; call destroy() idempotently.
pub struct Board {
mut:
	board_id     string
	rev          string
	arch_name    string
	exec_profile realtime.ExecutionProfile
	pins         []PinSpec
	peripherals  []PeripheralSpec
	capabilities []Capability
	valid        bool
}

fn find_cap_state(caps []Capability, kind CapabilityKind) CapabilityState {
	for c in caps {
		if c.kind == kind {
			return c.state
		}
	}
	return .unknown
}

fn has_pin_id(pins []PinSpec, pin_id u32) bool {
	for p in pins {
		if p.id == pin_id {
			return true
		}
	}
	return false
}

fn clone_pin_spec(p PinSpec) PinSpec {
	mut fns := []PinFunction{len: p.functions.len, cap: p.functions.len}
	for i in 0 .. p.functions.len {
		fns[i] = p.functions[i]
	}
	return PinSpec{
		id:        p.id
		label:     p.label.clone()
		functions: fns
	}
}

fn clone_peripheral_spec(pr PeripheralSpec) PeripheralSpec {
	mut pids := []u32{len: pr.pin_ids.len, cap: pr.pin_ids.len}
	for i in 0 .. pr.pin_ids.len {
		pids[i] = pr.pin_ids[i]
	}
	return PeripheralSpec{
		id:           pr.id
		name:         pr.name.clone()
		kind:         pr.kind
		base_addr:    pr.base_addr
		pin_ids:      pids
		max_clock_hz: pr.max_clock_hz
		dma_capable:  pr.dma_capable
	}
}

// new_board validates cfg and constructs an owning Board with cloned metadata.
pub fn new_board(cfg BoardConfig) !Board {
	if cfg.id == '' || cfg.revision == '' || cfg.arch == '' || cfg.profile == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'incomplete board config')
	}
	cfg.profile.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid execution profile')
	}
	for i in 0 .. cfg.pins.len {
		p := cfg.pins[i]
		if p.label == '' || p.functions.len == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid pin specification')
		}
		for m in 0 .. i {
			if cfg.pins[m].id == p.id {
				return errors.new_literal(err_duplicate_pin, .conflict, 'duplicate pin id')
			}
		}
		for j in 0 .. p.functions.len {
			f := p.functions[j]
			if f == .unset {
				return errors.new_literal(err_invalid_config, .invalid_input, 'unset pin function')
			}
			for k in 0 .. j {
				if p.functions[k] == f {
					return errors.new_literal(err_duplicate_pin, .conflict, 'duplicate pin function')
				}
			}
		}
	}
	for i in 0 .. cfg.capabilities.len {
		c := cfg.capabilities[i]
		if c.kind == .unset || c.state == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset capability field')
		}
		for m in 0 .. i {
			if cfg.capabilities[m].kind == c.kind {
				return errors.new_literal(err_duplicate_capability, .conflict, 'duplicate capability kind')
			}
		}
	}
	for i in 0 .. cfg.peripherals.len {
		pr := cfg.peripherals[i]
		if pr.name == '' || pr.kind == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid peripheral specification')
		}
		for m in 0 .. i {
			if cfg.peripherals[m].id == pr.id {
				return errors.new_literal(err_duplicate_peripheral, .conflict, 'duplicate peripheral id')
			}
		}
		for j in 0 .. pr.pin_ids.len {
			pid := pr.pin_ids[j]
			for k in 0 .. j {
				if pr.pin_ids[k] == pid {
					return errors.new_literal(err_duplicate_peripheral, .conflict, 'duplicate peripheral pin id')
				}
			}
			if !has_pin_id(cfg.pins, pid) {
				return errors.new_literal(err_unknown_pin, .not_found, 'peripheral references unknown pin')
			}
		}
		if pr.dma_capable && find_cap_state(cfg.capabilities, .dma) == .unsupported {
			return errors.new_literal(err_invalid_config, .invalid_input, 'dma_capable peripheral contradicts unsupported dma capability')
		}
		req_cap := required_capability_for_peripheral(pr.kind)
		if req_cap != .unset && find_cap_state(cfg.capabilities, req_cap) == .unsupported {
			return errors.new_literal(err_invalid_config, .invalid_input, 'peripheral contradicts unsupported canonical capability')
		}
	}

	mut b := Board{
		board_id:     cfg.id.clone()
		rev:          cfg.revision.clone()
		arch_name:    cfg.arch.clone()
		exec_profile: cfg.profile.clone()
		pins:         []PinSpec{cap: cfg.pins.len}
		peripherals:  []PeripheralSpec{cap: cfg.peripherals.len}
		capabilities: []Capability{len: cfg.capabilities.len, cap: cfg.capabilities.len}
		valid:        true
	}
	mut ok := false
	defer {
		if !ok {
			b.destroy()
		}
	}
	for i in 0 .. cfg.pins.len {
		b.pins << clone_pin_spec(cfg.pins[i])
	}
	for i in 0 .. cfg.peripherals.len {
		b.peripherals << clone_peripheral_spec(cfg.peripherals[i])
	}
	for i in 0 .. cfg.capabilities.len {
		b.capabilities[i] = cfg.capabilities[i]
	}
	ok = true
	return b
}

// new_board_provider constructs a validated BoardProvider from a non-nil callback.
pub fn new_board_provider(describe_fn BoardProviderFn, user_data voidptr) !BoardProvider {
	if describe_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'nil board provider callback')
	}
	return BoardProvider{
		describe_fn: describe_fn
		user_data:   user_data
	}
}

// describe invokes provider to obtain a validated target Board without hardware guessing.
pub fn describe(provider BoardProvider) !Board {
	if provider.describe_fn == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board provider')
	}
	mut b := provider.describe_fn(provider.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'board provider failed')
	}
	if !b.is_valid() {
		b.destroy()
		return errors.new_literal(err_provider_failed, .unavailable, 'board provider returned invalid board')
	}
	return b
}

// is_valid reports whether b was validly constructed and not destroyed.
pub fn (b &Board) is_valid() bool {
	return b.valid
}

// id returns a borrowed view of the board identifier.
pub fn (b &Board) id() string {
	return b.board_id
}

// revision returns a borrowed view of the board revision string.
pub fn (b &Board) revision() string {
	return b.rev
}

// arch returns a borrowed view of the target architecture label.
pub fn (b &Board) arch() string {
	return b.arch_name
}

// target_name returns a borrowed view of the execution profile target label.
pub fn (b &Board) target_name() string {
	return b.exec_profile.target()
}

// memory_mode returns the declared realtime.MemoryMode of the board profile.
pub fn (b &Board) memory_mode() realtime.MemoryMode {
	return b.exec_profile.memory_mode()
}

// scheduling returns the declared realtime.SchedulingClass of the board profile.
pub fn (b &Board) scheduling() realtime.SchedulingClass {
	return b.exec_profile.scheduling()
}

// clone_profile returns an independent owned clone of the board's ExecutionProfile.
pub fn (b &Board) clone_profile() !realtime.ExecutionProfile {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board')
	}
	return b.exec_profile.clone()
}

// pin_count returns the number of declared pins on b (0 if invalid).
pub fn (b &Board) pin_count() int {
	return if b.valid { b.pins.len } else { 0 }
}

// peripheral_count returns the number of declared peripherals on b (0 if invalid).
pub fn (b &Board) peripheral_count() int {
	return if b.valid { b.peripherals.len } else { 0 }
}

// capability_count returns the number of explicitly declared capabilities on b (0 if invalid).
pub fn (b &Board) capability_count() int {
	return if b.valid { b.capabilities.len } else { 0 }
}

// required_capability_for_peripheral returns the canonical CapabilityKind required
// for kind, or .unset for generic peripherals without a single mandatory capability.
pub fn required_capability_for_peripheral(kind PeripheralKind) CapabilityKind {
	return match kind {
		.gpio_port { .gpio }
		.i2c_bus { .i2c }
		.spi_bus { .spi }
		.uart_port { .uart }
		.adc_unit { .adc }
		.pwm_unit { .pwm }
		.timer_unit { .timer }
		.flash_controller { .flash_xip }
		.watchdog_timer { .watchdog_hw }
		.sensor, .unset { .unset }
	}
}

// pin_at returns a non-owning PinView at 0-based index, or none if invalid/out of bounds.
pub fn (b &Board) pin_at(index int) ?PinView {
	if !b.valid || index < 0 || index >= b.pins.len {
		return none
	}
	p := b.pins[index]
	return PinView{
		id:        p.id
		label:     p.label
		functions: p.functions
	}
}

// peripheral_at returns a non-owning PeripheralView at 0-based index, or none if invalid/out of bounds.
pub fn (b &Board) peripheral_at(index int) ?PeripheralView {
	if !b.valid || index < 0 || index >= b.peripherals.len {
		return none
	}
	pr := b.peripherals[index]
	return PeripheralView{
		id:           pr.id
		name:         pr.name
		kind:         pr.kind
		base_addr:    pr.base_addr
		pin_ids:      pr.pin_ids
		max_clock_hz: pr.max_clock_hz
		dma_capable:  pr.dma_capable
	}
}

// capability_at returns the declared Capability at 0-based index, or none if invalid/out of bounds.
pub fn (b &Board) capability_at(index int) ?Capability {
	if !b.valid || index < 0 || index >= b.capabilities.len {
		return none
	}
	return b.capabilities[index]
}

// find_pin looks up a declared pin by ID, returning a non-owning PinView or none
// (total lookup: returns none on invalid board or absent ID).
pub fn (b &Board) find_pin(pin_id u32) ?PinView {
	if !b.valid {
		return none
	}
	for i in 0 .. b.pins.len {
		if b.pins[i].id == pin_id {
			return b.pin_at(i)
		}
	}
	return none
}

// find_peripheral looks up a declared peripheral by ID, returning a non-owning PeripheralView or none
// (total lookup: returns none on invalid board or absent ID).
pub fn (b &Board) find_peripheral(periph_id u32) ?PeripheralView {
	if !b.valid {
		return none
	}
	for i in 0 .. b.peripherals.len {
		if b.peripherals[i].id == periph_id {
			return b.peripheral_at(i)
		}
	}
	return none
}

// capability returns the declared CapabilityState for kind, or .unknown if undeclared
// (never infers .supported). Returns .unset if b is invalid or kind is .unset.
pub fn (b &Board) capability(kind CapabilityKind) CapabilityState {
	if !b.valid || kind == .unset {
		return .unset
	}
	for c in b.capabilities {
		if c.kind == kind {
			return c.state
		}
	}
	return .unknown
}

// supports reports whether kind is explicitly declared CapabilityState.supported.
pub fn (b &Board) supports(kind CapabilityKind) bool {
	return b.capability(kind) == .supported
}

// require_capability succeeds iff b is valid and kind is explicitly .supported.
pub fn (b &Board) require_capability(kind CapabilityKind) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset capability kind')
	}
	if b.capability(kind) != .supported {
		return errors.new_literal(err_unsupported_capability, .unsupported, 'capability not supported')
	}
}

// supports_pin_function reports whether pin_id exists on b and supports func.
pub fn (b &Board) supports_pin_function(pin_id u32, func PinFunction) bool {
	if !b.valid || func == .unset {
		return false
	}
	pv := b.find_pin(pin_id) or { return false }
	for f in pv.functions {
		if f == func {
			return true
		}
	}
	return false
}

// validate_pin_claim verifies that pin_id exists on b and supports func.
pub fn (b &Board) validate_pin_claim(pin_id u32, func PinFunction) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board')
	}
	if func == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset pin function')
	}
	pv := b.find_pin(pin_id) or {
		return errors.new_literal(err_unknown_pin, .not_found, 'unknown pin')
	}
	for f in pv.functions {
		if f == func {
			return
		}
	}
	return errors.new_literal(err_unsupported_function, .unsupported, 'unsupported pin function')
}

// validate_peripheral verifies that periph_id exists on b and matches expected_kind.
pub fn (b &Board) validate_peripheral(periph_id u32, expected_kind PeripheralKind) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board')
	}
	if expected_kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset peripheral kind')
	}
	pv := b.find_peripheral(periph_id) or {
		return errors.new_literal(err_unknown_peripheral, .not_found, 'unknown peripheral')
	}
	if pv.kind != expected_kind {
		return errors.new_literal(err_unknown_peripheral, .not_found, 'peripheral kind mismatch')
	}
}

// clone creates an independent owned deep copy of b.
pub fn (b &Board) clone() !Board {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized board')
	}
	mut out := Board{
		board_id:     b.board_id.clone()
		rev:          b.rev.clone()
		arch_name:    b.arch_name.clone()
		exec_profile: b.exec_profile.clone()
		pins:         []PinSpec{cap: b.pins.len}
		peripherals:  []PeripheralSpec{cap: b.peripherals.len}
		capabilities: []Capability{len: b.capabilities.len, cap: b.capabilities.len}
		valid:        true
	}
	mut ok := false
	defer {
		if !ok {
			out.destroy()
		}
	}
	for i in 0 .. b.pins.len {
		out.pins << clone_pin_spec(b.pins[i])
	}
	for i in 0 .. b.peripherals.len {
		out.peripherals << clone_peripheral_spec(b.peripherals[i])
	}
	for i in 0 .. b.capabilities.len {
		out.capabilities[i] = b.capabilities[i]
	}
	ok = true
	return out
}

// destroy releases all owned strings and slices idempotently under -gc none.
pub fn (mut b Board) destroy() {
	for i in 0 .. b.pins.len {
		if b.pins[i].label.len > 0 {
			unsafe { b.pins[i].label.free() }
		}
		if b.pins[i].functions.cap > 0 {
			unsafe { b.pins[i].functions.free() }
		}
	}
	if b.pins.cap > 0 {
		unsafe { b.pins.free() }
	}
	for i in 0 .. b.peripherals.len {
		if b.peripherals[i].name.len > 0 {
			unsafe { b.peripherals[i].name.free() }
		}
		if b.peripherals[i].pin_ids.cap > 0 {
			unsafe { b.peripherals[i].pin_ids.free() }
		}
	}
	if b.peripherals.cap > 0 {
		unsafe { b.peripherals.free() }
	}
	if b.capabilities.cap > 0 {
		unsafe { b.capabilities.free() }
	}
	if b.board_id.len > 0 {
		unsafe { b.board_id.free() }
	}
	if b.rev.len > 0 {
		unsafe { b.rev.free() }
	}
	if b.arch_name.len > 0 {
		unsafe { b.arch_name.free() }
	}
	b.exec_profile.destroy()
	b = Board{}
}
