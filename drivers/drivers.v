// Module drivers provides sensor and peripheral driver adapters composing over
// hal.Peripheral with versioned, civil-time temporally bounded Calibration
// (base.clock.Timestamp + kernels.units), verifiable DeviceInfo, and quality/provenance
// annotated Reading values.
// Layer 2: imports embedded.{board,hal}, base.{errors,clock,context}, kernels.units, math.
module drivers

import base.clock
import base.context as bctx
import base.errors
import embedded.board
import embedded.hal
import kernels.units
import math

// Maximum integer raw sample magnitude exactly representable in IEEE-754 f64 (2^53).
pub const max_exact_raw_magnitude = i64(1) << 53

// Local stable error codes for module embedded.drivers (80400..80499).
pub const err_invalid_config = 80401
pub const err_uninitialized = 80402
pub const err_closed = 80403
pub const err_uncalibrated = 80404
pub const err_calibration_expired = 80405
pub const err_invalid_timestamp = 80406
pub const err_unit_mismatch = 80407
pub const err_canceled = 80408
pub const err_deadline_exceeded = 80409
pub const err_provider_failed = 80410
pub const err_invalid_sample = 80411
pub const err_invalid_context = 80412
pub const err_unsupported_capability = 80413

// ReadingQuality explicitly classifies calibrated measurement quality.
// Zero value .unset fails closed.
pub enum ReadingQuality {
	unset
	good
	degraded_uncalibrated
	degraded_expired_calibration
	saturated
	stale
}

// CalibrationPolicy governs how Driver handles absent or expired Calibration.
// Under .raw_uncalibrated, Reading.value uses units.unit_scalar() (dimensionless counts).
// Zero value .unset fails closed.
pub enum CalibrationPolicy {
	unset
	require_valid_calibration
	allow_expired_degraded
	raw_uncalibrated
}

// CalibrationConfig configures a versioned, persistable civil-time affine calibration.
// issued_at and valid_until use base.clock.Timestamp (comparable across reboots by UTC instant).
pub struct CalibrationConfig {
pub:
	version     u32
	unit        units.Unit
	scale       f64
	offset      f64
	min_valid   f64
	max_valid   f64
	issued_at   clock.Timestamp
	valid_until clock.Timestamp
}

// Calibration is a pure value struct applying versioned affine calibration with
// explicit civil-time validity window and saturation bounds. Zero value is invalid. 0 alloc.
pub struct Calibration {
	ver    u32
	u      units.Unit
	scl    f64
	off    f64
	min_v  f64
	max_v  f64
	issued clock.Timestamp
	until  clock.Timestamp
	valid  bool
}

// DeviceInfoConfig configures immutable verifiable hardware device metadata.
pub struct DeviceInfoConfig {
pub:
	vendor_id     u32
	product_id    u32
	revision      u16
	serial        string
	peripheral_id u32
	unit          units.Unit
	capabilities  []board.CapabilityKind
}

// DeviceInfo holds verified sensor identity, unit, and required board capabilities.
// Single owner; call destroy() idempotently under -gc none.
pub struct DeviceInfo {
mut:
	vid       u32
	pid       u32
	rev       u16
	ser       string
	periph_id u32
	u         units.Unit
	caps      []board.CapabilityKind
	valid     bool
}

// Reading pairs a dimensional kernels.units.Quantity with raw provenance, monotonic
// acquisition timestamp, civil calibration-check timestamp, and quality.
pub struct Reading {
pub:
	value                units.Quantity
	raw_value            i64
	quality              ReadingQuality
	timestamp            clock.Instant
	observed_at          clock.Timestamp
	source_peripheral_id u32
	calibration_version  u32
}

// DriverConfig configures a capability-checked Driver backed by a claimed hal.Peripheral.
// info is borrowed and deep-cloned into Driver; caller retains ownership of info.
pub struct DriverConfig {
pub:
	info                &DeviceInfo = unsafe { nil }
	expected_kind       board.PeripheralKind
	required_capability board.CapabilityKind
	policy              CalibrationPolicy
	read_fn             hal.PeripheralReadFn  = unsafe { nil }
	close_fn            hal.PeripheralCloseFn = unsafe { nil }
	user_data           voidptr
}

// Driver composes over hal.Peripheral to coordinate terminal lifecycle, calibration
// enforcement, and dimensional Readings. Single owner; call close()/destroy() idempotently.
pub struct Driver {
mut:
	dev_info DeviceInfo
	periph   hal.Peripheral
	policy   CalibrationPolicy
	has_cal  bool
	cal      Calibration
	valid    bool
}

fn cmp_timestamp(a clock.Timestamp, b clock.Timestamp) int {
	asec := a.unix_seconds()
	bsec := b.unix_seconds()
	if asec < bsec {
		return -1
	}
	if asec > bsec {
		return 1
	}
	ans := a.nanoseconds()
	bns := b.nanoseconds()
	if ans < bns {
		return -1
	}
	if ans > bns {
		return 1
	}
	return 0
}

// new_calibration validates cfg and constructs a versioned Calibration value.
pub fn new_calibration(cfg CalibrationConfig) !Calibration {
	if cfg.version == 0 || !cfg.unit.is_valid() || !math.is_finite(cfg.scale)
		|| cfg.scale == 0.0 || !math.is_finite(cfg.offset) || !math.is_finite(cfg.min_valid)
		|| !math.is_finite(cfg.max_valid) || cfg.min_valid > cfg.max_valid {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid calibration config')
	}
	if !cfg.issued_at.is_valid() || !cfg.valid_until.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid calibration timestamp')
	}
	if cmp_timestamp(cfg.valid_until, cfg.issued_at) <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'calibration valid_until must be after issued_at')
	}
	return Calibration{
		ver:    cfg.version
		u:      cfg.unit
		scl:    cfg.scale
		off:    cfg.offset
		min_v:  cfg.min_valid
		max_v:  cfg.max_valid
		issued: cfg.issued_at
		until:  cfg.valid_until
		valid:  true
	}
}

// is_valid reports whether c was validly constructed.
pub fn (c Calibration) is_valid() bool {
	return c.valid
}

// version returns the calibration revision number (0 if invalid).
pub fn (c Calibration) version() u32 {
	return if c.valid { c.ver } else { 0 }
}

// unit returns the dimensional kernels.units.Unit of c.
pub fn (c Calibration) unit() units.Unit {
	return c.u
}

// scale returns the linear calibration scale factor.
pub fn (c Calibration) scale() f64 {
	return c.scl
}

// offset returns the affine calibration offset.
pub fn (c Calibration) offset() f64 {
	return c.off
}

// min_valid returns the lower valid calibrated range bound.
pub fn (c Calibration) min_valid() f64 {
	return c.min_v
}

// max_valid returns the upper valid calibrated range bound.
pub fn (c Calibration) max_valid() f64 {
	return c.max_v
}

// issued_at returns the start civil Timestamp of calibration validity.
pub fn (c Calibration) issued_at() clock.Timestamp {
	return c.issued
}

// valid_until returns the inclusive end civil Timestamp of calibration validity.
pub fn (c Calibration) valid_until() clock.Timestamp {
	return c.until
}

// is_expired reports whether civil UTC instant now falls outside [issued_at, valid_until].
pub fn (c Calibration) is_expired(now clock.Timestamp) !bool {
	if !c.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized calibration')
	}
	if !now.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	return cmp_timestamp(now, c.issued) < 0 || cmp_timestamp(now, c.until) > 0
}

// apply transforms exact raw (|raw| <= 2^53) into a clamped Quantity and explicit ReadingQuality.
// Rejects non-finite intermediate values before clamping with err_invalid_sample.
pub fn (c Calibration) apply(raw i64, now clock.Timestamp) !(units.Quantity, ReadingQuality) {
	if !c.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized calibration')
	}
	if !now.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	if raw < -max_exact_raw_magnitude || raw > max_exact_raw_magnitude {
		return errors.new_literal(err_invalid_sample, .corrupt, 'raw sample exceeds exact f64 range')
	}
	mut val := f64(raw) * c.scl + c.off
	if !math.is_finite(val) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite calibrated value')
	}
	expired := c.is_expired(now)!
	mut saturated := false
	if val < c.min_v {
		val = c.min_v
		saturated = true
	} else if val > c.max_v {
		val = c.max_v
		saturated = true
	}
	q := units.new_quantity(val, c.u) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_sample, .corrupt, 'invalid calibrated quantity')
	}
	qual := if expired {
		ReadingQuality.degraded_expired_calibration
	} else if saturated {
		ReadingQuality.saturated
	} else {
		ReadingQuality.good
	}
	return q, qual
}

// new_device_info validates cfg and constructs an owning DeviceInfo.
pub fn new_device_info(cfg DeviceInfoConfig) !DeviceInfo {
	if cfg.vendor_id == 0 || cfg.product_id == 0 || cfg.serial == '' || !cfg.unit.is_valid()
		|| cfg.capabilities.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid device info config')
	}
	for i in 0 .. cfg.capabilities.len {
		cap := cfg.capabilities[i]
		if cap == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset device capability')
		}
		for j in 0 .. i {
			if cfg.capabilities[j] == cap {
				return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate device capability')
			}
		}
	}
	mut caps := []board.CapabilityKind{len: cfg.capabilities.len, cap: cfg.capabilities.len}
	for i in 0 .. cfg.capabilities.len {
		caps[i] = cfg.capabilities[i]
	}
	return DeviceInfo{
		vid:       cfg.vendor_id
		pid:       cfg.product_id
		rev:       cfg.revision
		ser:       cfg.serial.clone()
		periph_id: cfg.peripheral_id
		u:         cfg.unit
		caps:      caps
		valid:     true
	}
}

// is_valid reports whether info was validly constructed and not destroyed.
pub fn (info &DeviceInfo) is_valid() bool {
	return info.valid
}

// vendor_id returns the hardware vendor identifier.
pub fn (info &DeviceInfo) vendor_id() u32 {
	return if info.valid { info.vid } else { 0 }
}

// product_id returns the hardware product identifier.
pub fn (info &DeviceInfo) product_id() u32 {
	return if info.valid { info.pid } else { 0 }
}

// revision returns the hardware revision number.
pub fn (info &DeviceInfo) revision() u16 {
	return if info.valid { info.rev } else { 0 }
}

// serial returns a borrowed view of the device serial string.
pub fn (info &DeviceInfo) serial() string {
	return info.ser
}

// peripheral_id returns the bound board peripheral identifier.
pub fn (info &DeviceInfo) peripheral_id() u32 {
	return if info.valid { info.periph_id } else { 0 }
}

// unit returns the declared measurement unit of this device.
pub fn (info &DeviceInfo) unit() units.Unit {
	return info.u
}

// has_capability reports whether kind is declared in info's required capabilities.
pub fn (info &DeviceInfo) has_capability(kind board.CapabilityKind) bool {
	if !info.valid || kind == .unset {
		return false
	}
	for cap in info.caps {
		if cap == kind {
			return true
		}
	}
	return false
}

// capability_count returns the number of required board capabilities.
pub fn (info &DeviceInfo) capability_count() int {
	return if info.valid { info.caps.len } else { 0 }
}

// clone returns an independent owned deep copy of info.
pub fn (info &DeviceInfo) clone() !DeviceInfo {
	if !info.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device info')
	}
	mut caps := []board.CapabilityKind{len: info.caps.len, cap: info.caps.len}
	for i in 0 .. info.caps.len {
		caps[i] = info.caps[i]
	}
	return DeviceInfo{
		vid:       info.vid
		pid:       info.pid
		rev:       info.rev
		ser:       info.ser.clone()
		periph_id: info.periph_id
		u:         info.u
		caps:      caps
		valid:     true
	}
}

// destroy releases owned serial and capability storage idempotently under -gc none.
pub fn (mut info DeviceInfo) destroy() {
	if info.ser.len > 0 {
		unsafe { info.ser.free() }
	}
	if info.caps.cap > 0 {
		unsafe { info.caps.free() }
	}
	info = DeviceInfo{}
}

// new_driver validates cfg.info, board capabilities, and a live single-use claim against h,
// constructing a closed Driver backed by an owned hal.Peripheral.
pub fn new_driver(mut h hal.Hal, claim hal.PeripheralClaim, cfg DriverConfig) !Driver {
	if !h.is_valid() || cfg.info == unsafe { nil } || !cfg.info.is_valid()
		|| cfg.policy == .unset || cfg.read_fn == unsafe { nil } || cfg.expected_kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid driver config')
	}
	if !claim.is_valid() || claim.peripheral_id() != cfg.info.peripheral_id()
		|| claim.kind() != cfg.expected_kind {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid peripheral claim')
	}
	for cap in cfg.info.caps {
		h.require_capability(cap) or {
			errors.destroy_error(err)
			return errors.new_literal(err_unsupported_capability, .unsupported, 'board lacks required device capability')
		}
	}
	mut info_copy := cfg.info.clone()!
	mut ok := false
	defer {
		if !ok {
			info_copy.destroy()
		}
	}
	periph := hal.new_peripheral(mut h, claim, hal.PeripheralConfig{
		peripheral_id:       info_copy.peripheral_id()
		expected_kind:       cfg.expected_kind
		required_capability: cfg.required_capability
		read_fn:             cfg.read_fn
		close_fn:            cfg.close_fn
		user_data:           cfg.user_data
	}) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == hal.err_unsupported_capability {
			return errors.new_literal(err_unsupported_capability, .unsupported, 'unsupported peripheral capability')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to initialize driver peripheral')
	}
	ok = true
	return Driver{
		dev_info: info_copy
		periph:   periph
		policy:   cfg.policy
		valid:    true
	}
}

// open transitions a valid never-closed Driver (and its hal.Peripheral) to open.
// Reopening after close() fails closed with err_closed.
pub fn (mut d Driver) open() ! {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized driver')
	}
	d.periph.open() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == hal.err_closed {
			return errors.new_literal(err_closed, .closed, 'driver is terminally closed')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to open driver')
	}
}

// close transitions d (and its hal.Peripheral) to closed terminally, invoking close_fn at most once.
pub fn (mut d Driver) close() ! {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized driver')
	}
	d.periph.close() or {
		errors.destroy_error(err)
		return errors.new_literal(err_uninitialized, .invalid_input, 'failed to close driver')
	}
}

// is_open reports whether d is valid and open.
pub fn (d &Driver) is_open() bool {
	return d.valid && d.periph.state() == .open
}

// is_valid reports whether d is initialized and not destroyed.
pub fn (d &Driver) is_valid() bool {
	return d.valid
}

// set_calibration atomically installs a dimension-compatible Calibration on d.
pub fn (mut d Driver) set_calibration(cal Calibration) ! {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized driver')
	}
	if !cal.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid calibration')
	}
	if !cal.unit().dimension().equals(d.dev_info.unit().dimension()) {
		return errors.new_literal(err_unit_mismatch, .invalid_input, 'calibration unit dimension mismatch')
	}
	d.cal = cal
	d.has_cal = true
}

// has_calibration reports whether d currently holds an installed Calibration.
pub fn (d &Driver) has_calibration() bool {
	return d.valid && d.has_cal
}

// calibration_version returns the installed calibration version (0 if none).
pub fn (d &Driver) calibration_version() u32 {
	return if d.valid && d.has_cal { d.cal.version() } else { 0 }
}

// read acquires a raw hal.Sample via d's hal.Peripheral and applies CalibrationPolicy at civil time now.
pub fn (mut d Driver) read(ctx &bctx.Context, now clock.Timestamp) !Reading {
	if !d.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized driver')
	}
	if !d.is_open() {
		return errors.new_literal(err_closed, .closed, 'driver is closed')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	if !now.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid timestamp')
	}
	ctx.check() or {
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
	if d.policy == .require_valid_calibration {
		if !d.has_cal {
			return errors.new_literal(err_uncalibrated, .conflict, 'driver has no calibration')
		}
		if d.cal.is_expired(now)! {
			return errors.new_literal(err_calibration_expired, .timeout, 'calibration expired')
		}
	} else if d.policy == .allow_expired_degraded {
		if !d.has_cal {
			return errors.new_literal(err_uncalibrated, .conflict, 'driver has no calibration')
		}
	}
	sample := d.periph.read_sample(ctx) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == hal.err_closed {
			return errors.new_literal(err_closed, .closed, 'driver is closed')
		}
		if code == hal.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'context canceled')
		}
		if code == hal.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'context deadline exceeded')
		}
		if code == hal.err_invalid_context {
			return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
		}
		return errors.new_literal(err_provider_failed, .unavailable, 'hal provider failed')
	}
	if !sample.valid || sample.quality == .unset || sample.quality == .fault
		|| !sample.timestamp.is_valid() {
		return errors.new_literal(err_invalid_sample, .corrupt, 'invalid hal sample')
	}
	if sample.raw_value < -max_exact_raw_magnitude || sample.raw_value > max_exact_raw_magnitude {
		return errors.new_literal(err_invalid_sample, .corrupt, 'raw sample exceeds exact f64 range')
	}
	if d.policy == .raw_uncalibrated {
		q := units.new_quantity(f64(sample.raw_value), units.unit_scalar()) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_sample, .corrupt, 'invalid raw quantity')
		}
		qual := match sample.quality {
			.stale { ReadingQuality.stale }
			.saturated { ReadingQuality.saturated }
			else { ReadingQuality.degraded_uncalibrated }
		}
		return Reading{
			value:                q
			raw_value:            sample.raw_value
			quality:              qual
			timestamp:            sample.timestamp
			observed_at:          now
			source_peripheral_id: d.dev_info.peripheral_id()
			calibration_version:  0
		}
	}
	q, mut qual := d.cal.apply(sample.raw_value, now)!
	if sample.quality == .stale && qual != .degraded_expired_calibration {
		qual = .stale
	} else if sample.quality == .saturated && qual == .good {
		qual = .saturated
	}
	return Reading{
		value:                q
		raw_value:            sample.raw_value
		quality:              qual
		timestamp:            sample.timestamp
		observed_at:          now
		source_peripheral_id: d.dev_info.peripheral_id()
		calibration_version:  d.cal.version()
	}
}

// info_vendor_id returns the vendor ID of the driver's DeviceInfo.
pub fn (d &Driver) info_vendor_id() u32 {
	return d.dev_info.vendor_id()
}

// info_product_id returns the product ID of the driver's DeviceInfo.
pub fn (d &Driver) info_product_id() u32 {
	return d.dev_info.product_id()
}

// info_serial returns a borrowed view of the driver's device serial string.
pub fn (d &Driver) info_serial() string {
	return d.dev_info.serial()
}

// info_unit returns the measurement unit of the driver's DeviceInfo.
pub fn (d &Driver) info_unit() units.Unit {
	return d.dev_info.unit()
}

// destroy closes d's hal.Peripheral (invoking close_fn at most once) and releases DeviceInfo idempotently.
pub fn (mut d Driver) destroy() {
	d.periph.destroy()
	d.dev_info.destroy()
	d = Driver{}
}
