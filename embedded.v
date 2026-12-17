// Module embedded is the root facade of radoxv/embedded (Phase 07 V6 ecosystem).
// It exposes library version, capability-checked Device lifecycle, explicit
// PowerState transitions with provider vs simulated provenance, bounded I/O
// FixedBuffer, and genuinely sampled monotonic deadline checks in BoundedReadReport
// (never claiming WCET / hard real-time certification).
// Layer 3: imports embedded.{board,drivers,staticmem}, base.{clock,context,errors,realtime,resources},
// tasks.byteio, time.
module embedded

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import embedded.board
import embedded.drivers
import embedded.staticmem
import tasks.byteio
import time

// version is the current library release version matching v.mod.
pub const version = '0.3.1'

// Local stable error codes for root module embedded (80000..80099).
pub const err_invalid_config = 80001
pub const err_uninitialized = 80002
pub const err_closed = 80003
pub const err_invalid_transition = 80004
pub const err_deadline_missed = 80005
pub const err_canceled = 80006
pub const err_limit_exceeded = 80007
pub const err_unsupported_capability = 80008
pub const err_provider_failed = 80009
pub const err_invalid_context = 80010
pub const err_clock_domain_mismatch = 80011
pub const err_context_deadline_exceeded = 80012

// PowerState represents device power mode. Zero value .unset fails closed.
pub enum PowerState {
	unset
	unknown
	active
	idle
	low_power
	sleep
	off
}

// PowerObservation distinguishes caller-declared initial state, hardware provider
// observation, and local host simulation. Zero value .unset fails closed.
pub enum PowerObservation {
	unset
	caller_declared
	provider_observed
	simulated_local
}

// DeadlinePolicy controls how read_sensor_bounded responds when observed elapsed_ns > budget_ns.
// Zero value .unset fails closed.
pub enum DeadlinePolicy {
	unset
	fail_on_miss
	report_overrun
}

// PowerProviderFn requests a target PowerState transition and returns the actual
// observed PowerState (zero-boxing callback).
pub type PowerProviderFn = fn (voidptr, PowerState) !PowerState

// DeviceConfig configures a capability-checked Device handle.
// board_ref is borrowed and cloned; caller retains ownership.
pub struct DeviceConfig {
pub:
	board_ref       &board.Board = unsafe { nil }
	initial_power   PowerState
	max_io_bytes    resources.Limit
	power_fn        PowerProviderFn = unsafe { nil }
	power_user_data voidptr
}

// BoundedReadReport captures one sensor Reading and its genuinely sampled monotonic
// read latency against budget_ns. is_hard_realtime_certified is always false.
pub struct BoundedReadReport {
pub:
	reading                    drivers.Reading
	elapsed_ns                 u64
	budget_ns                  u64
	deadline_met               bool
	overrun_ns                 u64
	is_hard_realtime_certified bool
}

// Device coordinates target Board capabilities, PowerState transitions with provenance,
// bounded FixedBuffer factory limits, and monotonic deadline-checked sensor reads.
// close() is terminal. Single owner; call close()/destroy() idempotently under -gc none.
pub struct Device {
mut:
	brd             board.Board
	power           PowerState
	power_obs       PowerObservation
	max_io          u64
	power_fn        PowerProviderFn = unsafe { nil }
	power_user_data voidptr
	closed          bool
	valid           bool
}

// FixedBufferConfig configures a bounded root device I/O FixedBuffer.
pub struct FixedBufferConfig {
pub:
	capacity      int
	align         u64
	zero_on_clear bool
	max_io_bytes  resources.Limit
}

// FixedBuffer pairs staticmem.StaticBuffer with an explicit per-transfer resources.Limit
// and tasks.byteio bounded streaming helpers. Single owner; call destroy() idempotently.
pub struct FixedBuffer {
mut:
	inner  staticmem.StaticBuffer
	max_io u64
	valid  bool
}

// is_power_transition_allowed reports whether transitioning directly from from to to is legal.
pub fn is_power_transition_allowed(from PowerState, to PowerState) bool {
	if from == .unset || to == .unset || to == .unknown || from == to {
		return false
	}
	return match from {
		.unknown { to == .active || to == .off }
		.active { to == .idle || to == .low_power || to == .sleep || to == .off }
		.idle { to == .active || to == .low_power || to == .sleep || to == .off }
		.low_power { to == .active || to == .idle || to == .sleep || to == .off }
		.sleep { to == .active || to == .off }
		.off { to == .active }
		.unset { false }
	}
}

// new_device validates cfg and constructs a capability-checked Device owning a cloned Board.
pub fn new_device(cfg DeviceConfig) !Device {
	if cfg.board_ref == unsafe { nil } || !cfg.board_ref.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'board_ref must be non-nil and valid')
	}
	if cfg.initial_power == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'initial_power must not be .unset')
	}
	cfg.max_io_bytes.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid max_io_bytes')
	}
	if cfg.max_io_bytes.kind() != .finite || cfg.max_io_bytes.value() == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_io_bytes must be finite and positive')
	}
	if cfg.initial_power == .sleep || cfg.initial_power == .low_power {
		if !cfg.board_ref.supports(.low_power_sleep) {
			return errors.new_literal(err_unsupported_capability, .unsupported, 'board does not support low_power_sleep')
		}
	}
	brd := cfg.board_ref.clone() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to clone board_ref')
	}
	return Device{
		brd:             brd
		power:           cfg.initial_power
		power_obs:       .caller_declared
		max_io:          cfg.max_io_bytes.value()
		power_fn:        cfg.power_fn
		power_user_data: cfg.power_user_data
		closed:          false
		valid:           true
	}
}

// power_state returns the current PowerState (.unset if invalid).
pub fn (d &Device) power_state() PowerState {
	return if d.valid { d.power } else { .unset }
}

// power_observation reports whether power_state() came from a provider or local simulation.
pub fn (d &Device) power_observation() PowerObservation {
	return if d.valid { d.power_obs } else { .unset }
}

// request_power_state validates transition legality and board capabilities, invoking
// power_fn (if configured) and updating state. Validation failures leave state unchanged;
// if power_fn returns an error after an attempted external transition, observed state
// transitions to .unknown (honest uncertain hardware completion) and err_provider_failed is returned.
pub fn (mut d Device) request_power_state(target PowerState) !PowerState {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device')
	}
	if d.closed {
		return errors.new_literal(err_closed, .closed, 'device is closed')
	}
	if target == .unset || target == .unknown {
		return errors.new_literal(err_invalid_config, .invalid_input, 'target power state must not be .unset or .unknown')
	}
	if !is_power_transition_allowed(d.power, target) {
		return errors.new_literal(err_invalid_transition, .conflict, 'illegal power state transition')
	}
	if target == .sleep || target == .low_power {
		if !d.brd.supports(.low_power_sleep) {
			return errors.new_literal(err_unsupported_capability, .unsupported, 'board does not support low_power_sleep')
		}
	}
	if d.power_fn != unsafe { nil } {
		observed := d.power_fn(d.power_user_data, target) or {
			errors.destroy_error(err)
			d.power = .unknown
			d.power_obs = .provider_observed
			return errors.new_literal(err_provider_failed, .unavailable, 'power provider transition failed')
		}
		if observed == .unset || observed == .unknown
			|| ((observed == .sleep || observed == .low_power) && !d.brd.supports(.low_power_sleep)) {
			d.power = .unknown
			d.power_obs = .provider_observed
			return errors.new_literal(err_provider_failed, .unavailable, 'power provider returned invalid or unsupported state')
		}
		d.power = observed
		d.power_obs = .provider_observed
		return observed
	}
	d.power = target
	d.power_obs = .simulated_local
	return target
}

fn check_embedded_ctx(ctx &bctx.Context) ! {
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'context canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_context_deadline_exceeded, .timeout, 'context deadline exceeded')
		}
		return errors.new_literal(err_invalid_context, .invalid_input, 'context check failed')
	}
}

// read_sensor_bounded samples ctx.clock_source() immediately before and after drv.read(ctx, now)
// while d is open and .active, checking observed elapsed duration against budget on domain.
// Under .fail_on_miss, overrun returns err_deadline_missed (80005); under .report_overrun,
// returns BoundedReadReport with deadline_met=false and overrun_ns=elapsed-budget.
// Context cancel/deadline before the read returns err_canceled (80006) / err_context_deadline_exceeded (80012).
pub fn (d &Device) read_sensor_bounded(ctx &bctx.Context, mut drv drivers.Driver, now clock.Timestamp, budget time.Duration, domain realtime.ClockDomain, policy DeadlinePolicy) !BoundedReadReport {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device')
	}
	if d.closed {
		return errors.new_literal(err_closed, .closed, 'device is closed')
	}
	if d.power != .active {
		return errors.new_literal(err_invalid_transition, .conflict, 'device must be in .active power state')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'uninitialized context')
	}
	if i64(budget) <= 0 || domain == .unset || policy == .unset || !now.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid budget, domain, policy, or timestamp')
	}
	clk := ctx.clock_source()
	if !clk.is_valid() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context clock source')
	}
	if (domain == .monotonic_local && clk.domain_id() != 0)
		|| (domain == .monotonic_manual && clk.domain_id() == 0) {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
	}
	check_embedded_ctx(ctx)!

	t0 := clk.now_ns()
	reading := drv.read(ctx, now) or {
		code := errors.code_of(err)
		if code == drivers.err_canceled {
			errors.destroy_error(err)
			return errors.new_literal(err_canceled, .canceled, 'context canceled during sensor read')
		}
		if code == drivers.err_deadline_exceeded {
			errors.destroy_error(err)
			return errors.new_literal(err_context_deadline_exceeded, .timeout, 'context deadline exceeded during sensor read')
		}
		return err
	}
	t1 := clk.now_ns()
	if t1 < t0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'monotonic clock regressed')
	}
	elapsed := t1 - t0
	budget_ns := u64(budget)
	if elapsed <= budget_ns {
		return BoundedReadReport{
			reading:                    reading
			elapsed_ns:                 elapsed
			budget_ns:                  budget_ns
			deadline_met:               true
			overrun_ns:                 0
			is_hard_realtime_certified: false
		}
	}
	if policy == .fail_on_miss {
		return errors.new_literal(err_deadline_missed, .timeout, 'bounded sensor read missed deadline')
	}
	return BoundedReadReport{
		reading:                    reading
		elapsed_ns:                 elapsed
		budget_ns:                  budget_ns
		deadline_met:               false
		overrun_ns:                 elapsed - budget_ns
		is_hard_realtime_certified: false
	}
}

// new_fixed_buffer creates a FixedBuffer inheriting d.max_io_bytes() as its per-transfer limit.
pub fn (d &Device) new_fixed_buffer(capacity int, align u64, zero_on_clear bool) !FixedBuffer {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device')
	}
	if d.closed {
		return errors.new_literal(err_closed, .closed, 'device is closed')
	}
	return new_fixed_buffer(FixedBufferConfig{
		capacity:      capacity
		align:         align
		zero_on_clear: zero_on_clear
		max_io_bytes:  resources.finite_limit(d.max_io)
	})
}

// board_id returns a borrowed view of the device's target board ID.
pub fn (d &Device) board_id() string {
	return d.brd.id()
}

// board_revision returns a borrowed view of the device's target board revision.
pub fn (d &Device) board_revision() string {
	return d.brd.revision()
}

// supports reports whether kind is explicitly supported by the device's Board.
pub fn (d &Device) supports(kind board.CapabilityKind) bool {
	return d.valid && d.brd.supports(kind)
}

// max_io_bytes returns the configured bounded I/O ceiling in bytes.
pub fn (d &Device) max_io_bytes() u64 {
	return if d.valid { d.max_io } else { 0 }
}

// is_open reports whether d is valid and not closed.
pub fn (d &Device) is_open() bool {
	return d.valid && !d.closed
}

// is_valid reports whether d is initialized and not destroyed.
pub fn (d &Device) is_valid() bool {
	return d.valid
}

// is_hard_realtime_certified always returns false (honest timing boundary).
pub fn (d &Device) is_hard_realtime_certified() bool {
	return false
}

// close transitions d to closed terminally and idempotently.
pub fn (mut d Device) close() ! {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device')
	}
	d.closed = true
}

// destroy releases the owned cloned Board idempotently under -gc none.
pub fn (mut d Device) destroy() {
	d.brd.destroy()
	d = Device{}
}

// new_fixed_buffer constructs a standalone bounded I/O FixedBuffer over staticmem.StaticBuffer.
pub fn new_fixed_buffer(cfg FixedBufferConfig) !FixedBuffer {
	cfg.max_io_bytes.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid max_io_bytes')
	}
	if cfg.max_io_bytes.kind() != .finite || cfg.max_io_bytes.value() == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_io_bytes must be finite and positive')
	}
	inner := staticmem.new_static_buffer(staticmem.StaticBufferConfig{
		capacity:      cfg.capacity
		align:         cfg.align
		zero_on_clear: cfg.zero_on_clear
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid static buffer config')
	}
	return FixedBuffer{
		inner:  inner
		max_io: cfg.max_io_bytes.value()
		valid:  true
	}
}

// append atomically appends all of src if src.len <= max_io_bytes and fits remaining capacity.
pub fn (mut fb FixedBuffer) append(src []u8) !int {
	if !fb.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized fixed buffer')
	}
	if u64(src.len) > fb.max_io || src.len > fb.inner.remaining() {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'append exceeds max_io_bytes or buffer capacity')
	}
	n := fb.inner.append(src) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'static buffer append failed')
	}
	return n
}

// read_into copies dst.len bytes from [offset, offset+dst.len) within len() into dst.
pub fn (fb &FixedBuffer) read_into(offset int, mut dst []u8) !int {
	if !fb.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized fixed buffer')
	}
	if u64(dst.len) > fb.max_io {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'read_into exceeds max_io_bytes')
	}
	n := fb.inner.read_at(offset, mut dst) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'read_into out of bounds or invalid')
	}
	return n
}

// copy_from_reader reads up to max_bytes (enforcing max_io_bytes and remaining) from r,
// recording exact completed progress in progress (even on error).
pub fn (mut fb FixedBuffer) copy_from_reader(mut ctx bctx.Context, mut r byteio.ReaderRef, max_bytes int, mut progress &byteio.TransferProgress) !int {
	if !fb.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized fixed buffer')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'uninitialized context')
	}
	if max_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_bytes must be positive')
	}
	if u64(max_bytes) > fb.max_io || max_bytes > fb.inner.remaining() {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_bytes exceeds max_io_bytes or buffer capacity')
	}
	mut tmp := []u8{len: max_bytes, cap: max_bytes}
	defer {
		unsafe { tmp.free() }
	}
	mut total := 0
	for total < max_bytes {
		check_embedded_ctx(&ctx)!
		n := r.read(mut tmp[total..max_bytes]) or {
			if byteio.is_eof(err) {
				errors.destroy_error(err)
				break
			}
			return err
		}
		if n < 0 || n > max_bytes - total {
			return errors.new_literal(err_invalid_config, .invalid_input, 'reader returned invalid byte count')
		}
		if n == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'reader returned zero bytes without eof')
		}
		_ = fb.inner.append(tmp[total..total + n]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'static buffer append failed')
		}
		total += n
		if progress != unsafe { nil } {
			progress.bytes_read += u64(n)
			progress.bytes_written += u64(n)
		}
	}
	return total
}

// copy_to_writer writes all len() buffered bytes to w within max_io_bytes, recording
// exact completed progress in progress (even on error).
pub fn (fb &FixedBuffer) copy_to_writer(mut ctx bctx.Context, mut w byteio.WriterRef, mut progress &byteio.TransferProgress) !int {
	if !fb.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized fixed buffer')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'uninitialized context')
	}
	total_len := fb.inner.len()
	if u64(total_len) > fb.max_io {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'buffered bytes exceed max_io_bytes')
	}
	if total_len == 0 {
		return 0
	}
	mut tmp := []u8{len: total_len, cap: total_len}
	defer {
		unsafe { tmp.free() }
	}
	_ = fb.inner.read_at(0, mut tmp) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to read fixed buffer')
	}
	mut sent := 0
	for sent < total_len {
		check_embedded_ctx(&ctx)!
		n := w.write(tmp[sent..total_len])!
		if n < 0 || n > total_len - sent {
			return errors.new_literal(err_invalid_config, .invalid_input, 'writer returned invalid byte count')
		}
		if n == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'writer returned zero bytes')
		}
		sent += n
		if progress != unsafe { nil } {
			progress.bytes_read += u64(n)
			progress.bytes_written += u64(n)
		}
	}
	return sent
}

// len returns the current written byte count.
pub fn (fb &FixedBuffer) len() int {
	return if fb.valid { fb.inner.len() } else { 0 }
}

// cap returns the fixed byte capacity.
pub fn (fb &FixedBuffer) cap() int {
	return if fb.valid { fb.inner.cap() } else { 0 }
}

// remaining returns remaining writable byte capacity.
pub fn (fb &FixedBuffer) remaining() int {
	return if fb.valid { fb.inner.remaining() } else { 0 }
}

// clear resets buffered length to 0 (zeroizing if configured).
pub fn (mut fb FixedBuffer) clear() {
	if fb.valid {
		fb.inner.clear()
	}
}

// is_valid reports whether fb is initialized and not destroyed.
pub fn (fb &FixedBuffer) is_valid() bool {
	return fb.valid
}

// destroy releases inner StaticBuffer idempotently under -gc none.
pub fn (mut fb FixedBuffer) destroy() {
	fb.inner.destroy()
	fb = FixedBuffer{}
}
