// Fixed comparison-network median computation and pure-value bounded sliding-window
// filters for embedded.drivers (N in {3, 5, 7, 9}; optimal median selection networks
// with exact comparator counts 3, 7, 13, 19). Pure value types owning no heap storage
// (successful operations perform zero heap allocations; error paths return standard
// base.errors literals; no destroy()).
// Note: fixed O(1) comparison counts eliminate data-dependent sorting loops but do not
// by themselves constitute hardware WCET certification.
module drivers

import base.clock
import base.errors
import kernels.units
import math

// Additional local stable error codes for embedded.drivers median primitives (80414..80416).
pub const err_unsupported_window = 80414
pub const err_provenance_mismatch = 80415
pub const err_window_not_ready = 80416

// MedianWindow enumerates the supported odd fixed comparison-network window sizes.
// Zero value .unset fails closed.
pub enum MedianWindow {
	unset
	w3
	w5
	w7
	w9
}

// is_valid reports whether w is a supported odd window size (.w3, .w5, .w7, or .w9).
pub fn (w MedianWindow) is_valid() bool {
	return w != .unset
}

// size returns the exact sample count N for w (0 for .unset).
pub fn (w MedianWindow) size() int {
	return match w {
		.unset { 0 }
		.w3 { 3 }
		.w5 { 5 }
		.w7 { 7 }
		.w9 { 9 }
	}
}

// comparison_count returns the exact number of compare-exchange steps executed
// by the optimal oblivious median network for w (3, 7, 13, 19; 0 for .unset).
pub fn (w MedianWindow) comparison_count() int {
	return match w {
		.unset { 0 }
		.w3 { 3 }
		.w5 { 7 }
		.w7 { 13 }
		.w9 { 19 }
	}
}

// MedianQualityPolicy governs how Reading median filters handle non-.good
// ReadingQuality samples within the active window. Zero value .unset fails closed.
pub enum MedianQualityPolicy {
	unset
	require_all_good
	propagate_worst_quality
}

// MedianFilterConfig configures a pure-value fixed-window Reading median filter.
// Zero values (invalid unit or .unset quality_policy) fail closed.
// For uncalibrated raw streams (calibration_version == 0), unit must be
// units.unit_scalar() and quality_policy must be .propagate_worst_quality.
pub struct MedianFilterConfig {
pub:
	unit                 units.Unit
	source_peripheral_id u32
	calibration_version  u32
	quality_policy       MedianQualityPolicy
}

struct MedianSlot {
	val  f64
	raw  i64
	qual ReadingQuality
}

// MedianFilter3 is a pure-value bounded 3-sample sliding median filter for Readings
// using an optimal 3-comparator network. Zero heap allocations; no destroy().
pub struct MedianFilter3 {
mut:
	unit                 units.Unit
	source_peripheral_id u32
	calibration_version  u32
	quality_policy       MedianQualityPolicy
	slots                [3]MedianSlot
	head                 int
	count                int
	last_ts              clock.Instant
	last_obs             clock.Timestamp
	valid                bool
}

// MedianFilter5 is a pure-value bounded 5-sample sliding median filter for Readings
// using an optimal 7-comparator network. Zero heap allocations; no destroy().
pub struct MedianFilter5 {
mut:
	unit                 units.Unit
	source_peripheral_id u32
	calibration_version  u32
	quality_policy       MedianQualityPolicy
	slots                [5]MedianSlot
	head                 int
	count                int
	last_ts              clock.Instant
	last_obs             clock.Timestamp
	valid                bool
}

// MedianFilter7 is a pure-value bounded 7-sample sliding median filter for Readings
// using an optimal 13-comparator network. Zero heap allocations; no destroy().
pub struct MedianFilter7 {
mut:
	unit                 units.Unit
	source_peripheral_id u32
	calibration_version  u32
	quality_policy       MedianQualityPolicy
	slots                [7]MedianSlot
	head                 int
	count                int
	last_ts              clock.Instant
	last_obs             clock.Timestamp
	valid                bool
}

// MedianFilter9 is a pure-value bounded 9-sample sliding median filter for Readings
// using an optimal 19-comparator network. Zero heap allocations; no destroy().
pub struct MedianFilter9 {
mut:
	unit                 units.Unit
	source_peripheral_id u32
	calibration_version  u32
	quality_policy       MedianQualityPolicy
	slots                [9]MedianSlot
	head                 int
	count                int
	last_ts              clock.Instant
	last_obs             clock.Timestamp
	valid                bool
}

// ScalarMedianFilter is a pure-value bounded sliding median filter for finite f64
// streams over a configured MedianWindow (.w3, .w5, .w7, or .w9). Zero heap; no destroy().
pub struct ScalarMedianFilter {
mut:
	win   MedianWindow
	slots [9]f64
	head  int
	count int
	valid bool
}

// IntMedianFilter is a pure-value bounded sliding median filter for i64 streams
// over a configured MedianWindow (.w3, .w5, .w7, or .w9). Zero heap; no destroy().
pub struct IntMedianFilter {
mut:
	win   MedianWindow
	slots [9]i64
	head  int
	count int
	valid bool
}

@[inline]
fn canon_f64(v f64) f64 {
	return if v == 0.0 { 0.0 } else { v }
}

@[inline]
fn canon_f32(v f32) f32 {
	return if v == f32(0.0) { f32(0.0) } else { v }
}

// Trap-independent IEEE-754 f32 finiteness check (avoids widening sNaN via cvtss2sd).
@[inline]
fn is_finite_f32(v f32) bool {
	return (math.f32_bits(v) & u32(0x7f80_0000)) != u32(0x7f80_0000)
}

fn same_unit(a units.Unit, b units.Unit) bool {
	return a.is_valid() && b.is_valid() && a.dimension().equals(b.dimension())
		&& a.scale() == b.scale() && a.offset() == b.offset()
}

// Explicit severity precedence independent of enum declaration order.
// Matches Driver.read / Calibration.apply across both calibrated and raw streams:
// good < degraded_uncalibrated < saturated < stale < degraded_expired_calibration
// (so stale/saturated readings on raw uncalibrated streams are never hidden behind
// .degraded_uncalibrated, and expired calibration overrides stale/saturated on
// calibrated streams). .unset is rejected fail-closed.
fn quality_severity(q ReadingQuality) int {
	return match q {
		.good { 0 }
		.degraded_uncalibrated { 1 }
		.saturated { 2 }
		.stale { 3 }
		.degraded_expired_calibration { 4 }
		.unset { 5 }
	}
}

fn combine_quality_valid(a ReadingQuality, b ReadingQuality) ReadingQuality {
	return if quality_severity(a) >= quality_severity(b) { a } else { b }
}

// combine_reading_quality combines two ReadingQuality tags under the explicit
// worst-quality semilattice (.good < .degraded_uncalibrated < .saturated < .stale
// < .degraded_expired_calibration). Never relies on implicit enum integer ordering
// and rejects .unset fail-closed with err_invalid_sample.
pub fn combine_reading_quality(a ReadingQuality, b ReadingQuality) !ReadingQuality {
	if a == .unset || b == .unset {
		return errors.new_literal(err_invalid_sample, .corrupt, 'unset reading quality')
	}
	return combine_quality_valid(a, b)
}

// Optimal 3-comparator median selection network (also full sort).
fn net_median3[T](v0 T, v1 T, v2 T) T {
	mut a0 := v0
	mut a1 := v1
	mut a2 := v2
	if a0 > a1 {
		a0, a1 = a1, a0
	}
	if a1 > a2 {
		a1, a2 = a2, a1
	}
	if a0 > a1 {
		a0, a1 = a1, a0
	}
	return a1
}

// Optimal 7-comparator median selection network (Knuth TAOCP Vol 3, U(5) = 7).
fn net_median5[T](v0 T, v1 T, v2 T, v3 T, v4 T) T {
	mut a0 := v0
	mut a1 := v1
	mut a2 := v2
	mut a3 := v3
	mut a4 := v4
	if a0 > a1 {
		a0, a1 = a1, a0
	}
	if a2 > a3 {
		a2, a3 = a3, a2
	}
	if a0 > a2 {
		a0, a2 = a2, a0
	}
	if a1 > a3 {
		a1, a3 = a3, a1
	}
	if a1 > a4 {
		a1, a4 = a4, a1
	}
	if a1 > a2 {
		a1, a2 = a2, a1
	}
	if a2 > a4 {
		a2, a4 = a4, a2
	}
	return a2
}

// Optimal 13-comparator median selection network (U(7) = 13).
fn net_median7[T](v0 T, v1 T, v2 T, v3 T, v4 T, v5 T, v6 T) T {
	mut a0 := v0
	mut a1 := v1
	mut a2 := v2
	mut a3 := v3
	mut a4 := v4
	mut a5 := v5
	mut a6 := v6
	if a0 > a5 {
		a0, a5 = a5, a0
	}
	if a0 > a3 {
		a0, a3 = a3, a0
	}
	if a1 > a6 {
		a1, a6 = a6, a1
	}
	if a2 > a4 {
		a2, a4 = a4, a2
	}
	if a0 > a1 {
		a0, a1 = a1, a0
	}
	if a3 > a5 {
		a3, a5 = a5, a3
	}
	if a2 > a6 {
		a2, a6 = a6, a2
	}
	if a2 > a3 {
		a2, a3 = a3, a2
	}
	if a3 > a6 {
		a3, a6 = a6, a3
	}
	if a4 > a5 {
		a4, a5 = a5, a4
	}
	if a1 > a4 {
		a1, a4 = a4, a1
	}
	if a1 > a3 {
		a1, a3 = a3, a1
	}
	if a3 > a4 {
		a3, a4 = a4, a3
	}
	return a3
}

// Optimal 19-comparator median selection network (Paeth/Smith, U(9) = 19).
fn net_median9[T](v0 T, v1 T, v2 T, v3 T, v4 T, v5 T, v6 T, v7 T, v8 T) T {
	mut a0 := v0
	mut a1 := v1
	mut a2 := v2
	mut a3 := v3
	mut a4 := v4
	mut a5 := v5
	mut a6 := v6
	mut a7 := v7
	mut a8 := v8
	if a1 > a2 {
		a1, a2 = a2, a1
	}
	if a4 > a5 {
		a4, a5 = a5, a4
	}
	if a7 > a8 {
		a7, a8 = a8, a7
	}
	if a0 > a1 {
		a0, a1 = a1, a0
	}
	if a3 > a4 {
		a3, a4 = a4, a3
	}
	if a6 > a7 {
		a6, a7 = a7, a6
	}
	if a1 > a2 {
		a1, a2 = a2, a1
	}
	if a4 > a5 {
		a4, a5 = a5, a4
	}
	if a7 > a8 {
		a7, a8 = a8, a7
	}
	if a0 > a3 {
		a0, a3 = a3, a0
	}
	if a5 > a8 {
		a5, a8 = a8, a5
	}
	if a4 > a7 {
		a4, a7 = a7, a4
	}
	if a3 > a6 {
		a3, a6 = a6, a3
	}
	if a1 > a4 {
		a1, a4 = a4, a1
	}
	if a2 > a5 {
		a2, a5 = a5, a2
	}
	if a4 > a7 {
		a4, a7 = a7, a4
	}
	if a2 > a4 {
		a2, a4 = a4, a2
	}
	if a4 > a6 {
		a4, a6 = a6, a4
	}
	if a2 > a4 {
		a2, a4 = a4, a2
	}
	return a4
}

@[inline]
fn slot_gt(a MedianSlot, b MedianSlot) bool {
	if a.val != b.val {
		return a.val > b.val
	}
	return a.raw > b.raw
}

fn net_slot_median3(s [3]MedianSlot) MedianSlot {
	mut a0 := s[0]
	mut a1 := s[1]
	mut a2 := s[2]
	if slot_gt(a0, a1) {
		a0, a1 = a1, a0
	}
	if slot_gt(a1, a2) {
		a1, a2 = a2, a1
	}
	if slot_gt(a0, a1) {
		a0, a1 = a1, a0
	}
	return a1
}

fn net_slot_median5(s [5]MedianSlot) MedianSlot {
	mut a0 := s[0]
	mut a1 := s[1]
	mut a2 := s[2]
	mut a3 := s[3]
	mut a4 := s[4]
	if slot_gt(a0, a1) {
		a0, a1 = a1, a0
	}
	if slot_gt(a2, a3) {
		a2, a3 = a3, a2
	}
	if slot_gt(a0, a2) {
		a0, a2 = a2, a0
	}
	if slot_gt(a1, a3) {
		a1, a3 = a3, a1
	}
	if slot_gt(a1, a4) {
		a1, a4 = a4, a1
	}
	if slot_gt(a1, a2) {
		a1, a2 = a2, a1
	}
	if slot_gt(a2, a4) {
		a2, a4 = a4, a2
	}
	return a2
}

fn net_slot_median7(s [7]MedianSlot) MedianSlot {
	mut a0 := s[0]
	mut a1 := s[1]
	mut a2 := s[2]
	mut a3 := s[3]
	mut a4 := s[4]
	mut a5 := s[5]
	mut a6 := s[6]
	if slot_gt(a0, a5) {
		a0, a5 = a5, a0
	}
	if slot_gt(a0, a3) {
		a0, a3 = a3, a0
	}
	if slot_gt(a1, a6) {
		a1, a6 = a6, a1
	}
	if slot_gt(a2, a4) {
		a2, a4 = a4, a2
	}
	if slot_gt(a0, a1) {
		a0, a1 = a1, a0
	}
	if slot_gt(a3, a5) {
		a3, a5 = a5, a3
	}
	if slot_gt(a2, a6) {
		a2, a6 = a6, a2
	}
	if slot_gt(a2, a3) {
		a2, a3 = a3, a2
	}
	if slot_gt(a3, a6) {
		a3, a6 = a6, a3
	}
	if slot_gt(a4, a5) {
		a4, a5 = a5, a4
	}
	if slot_gt(a1, a4) {
		a1, a4 = a4, a1
	}
	if slot_gt(a1, a3) {
		a1, a3 = a3, a1
	}
	if slot_gt(a3, a4) {
		a3, a4 = a4, a3
	}
	return a3
}

fn net_slot_median9(s [9]MedianSlot) MedianSlot {
	mut a0 := s[0]
	mut a1 := s[1]
	mut a2 := s[2]
	mut a3 := s[3]
	mut a4 := s[4]
	mut a5 := s[5]
	mut a6 := s[6]
	mut a7 := s[7]
	mut a8 := s[8]
	if slot_gt(a1, a2) {
		a1, a2 = a2, a1
	}
	if slot_gt(a4, a5) {
		a4, a5 = a5, a4
	}
	if slot_gt(a7, a8) {
		a7, a8 = a8, a7
	}
	if slot_gt(a0, a1) {
		a0, a1 = a1, a0
	}
	if slot_gt(a3, a4) {
		a3, a4 = a4, a3
	}
	if slot_gt(a6, a7) {
		a6, a7 = a7, a6
	}
	if slot_gt(a1, a2) {
		a1, a2 = a2, a1
	}
	if slot_gt(a4, a5) {
		a4, a5 = a5, a4
	}
	if slot_gt(a7, a8) {
		a7, a8 = a8, a7
	}
	if slot_gt(a0, a3) {
		a0, a3 = a3, a0
	}
	if slot_gt(a5, a8) {
		a5, a8 = a8, a5
	}
	if slot_gt(a4, a7) {
		a4, a7 = a7, a4
	}
	if slot_gt(a3, a6) {
		a3, a6 = a6, a3
	}
	if slot_gt(a1, a4) {
		a1, a4 = a4, a1
	}
	if slot_gt(a2, a5) {
		a2, a5 = a5, a2
	}
	if slot_gt(a4, a7) {
		a4, a7 = a7, a4
	}
	if slot_gt(a2, a4) {
		a2, a4 = a4, a2
	}
	if slot_gt(a4, a6) {
		a4, a6 = a6, a4
	}
	if slot_gt(a2, a4) {
		a2, a4 = a4, a2
	}
	return a4
}

// median3_f64 returns the exact median of 3 finite f64 values using 3 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median3_f64(a f64, b f64, c f64) !f64 {
	if !math.is_finite(a) || !math.is_finite(b) || !math.is_finite(c) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
	}
	return canon_f64(net_median3[f64](a, b, c))
}

// median5_f64 returns the exact median of 5 finite f64 values using 7 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median5_f64(a f64, b f64, c f64, d f64, e f64) !f64 {
	if !math.is_finite(a) || !math.is_finite(b) || !math.is_finite(c)
		|| !math.is_finite(d) || !math.is_finite(e) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
	}
	return canon_f64(net_median5[f64](a, b, c, d, e))
}

// median7_f64 returns the exact median of 7 finite f64 values using 13 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median7_f64(vals [7]f64) !f64 {
	for i in 0 .. 7 {
		if !math.is_finite(vals[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
		}
	}
	return canon_f64(net_median7[f64](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5],
		vals[6]))
}

// median9_f64 returns the exact median of 9 finite f64 values using 19 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median9_f64(vals [9]f64) !f64 {
	for i in 0 .. 9 {
		if !math.is_finite(vals[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
		}
	}
	return canon_f64(net_median9[f64](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5],
		vals[6], vals[7], vals[8]))
}

// median_f64 computes the exact comparison-network median for samples with length
// in {3, 5, 7, 9}. Rejects other lengths with err_unsupported_window and non-finite
// values with err_invalid_sample. Canonicalizes -0.0 to +0.0.
pub fn median_f64(samples []f64) !f64 {
	if samples.len != 3 && samples.len != 5 && samples.len != 7 && samples.len != 9 {
		return errors.new_literal(err_unsupported_window, .invalid_input, 'unsupported median window length')
	}
	for i in 0 .. samples.len {
		if !math.is_finite(samples[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
		}
	}
	return match samples.len {
		3 {
			canon_f64(net_median3[f64](samples[0], samples[1], samples[2]))
		}
		5 {
			canon_f64(net_median5[f64](samples[0], samples[1], samples[2], samples[3],
				samples[4]))
		}
		7 {
			canon_f64(net_median7[f64](samples[0], samples[1], samples[2], samples[3],
				samples[4], samples[5], samples[6]))
		}
		else {
			canon_f64(net_median9[f64](samples[0], samples[1], samples[2], samples[3],
				samples[4], samples[5], samples[6], samples[7], samples[8]))
		}
	}
}

// median3_f32 returns the exact median of 3 finite f32 values using 3 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median3_f32(a f32, b f32, c f32) !f32 {
	if !is_finite_f32(a) || !is_finite_f32(b) || !is_finite_f32(c) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f32 sample')
	}
	return canon_f32(net_median3[f32](a, b, c))
}

// median5_f32 returns the exact median of 5 finite f32 values using 7 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median5_f32(a f32, b f32, c f32, d f32, e f32) !f32 {
	if !is_finite_f32(a) || !is_finite_f32(b) || !is_finite_f32(c) || !is_finite_f32(d)
		|| !is_finite_f32(e) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f32 sample')
	}
	return canon_f32(net_median5[f32](a, b, c, d, e))
}

// median7_f32 returns the exact median of 7 finite f32 values using 13 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median7_f32(vals [7]f32) !f32 {
	for i in 0 .. 7 {
		if !is_finite_f32(vals[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f32 sample')
		}
	}
	return canon_f32(net_median7[f32](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5],
		vals[6]))
}

// median9_f32 returns the exact median of 9 finite f32 values using 19 comparisons.
// Rejects NaN/Inf with err_invalid_sample and canonicalizes -0.0 to +0.0.
pub fn median9_f32(vals [9]f32) !f32 {
	for i in 0 .. 9 {
		if !is_finite_f32(vals[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f32 sample')
		}
	}
	return canon_f32(net_median9[f32](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5],
		vals[6], vals[7], vals[8]))
}

// median_f32 computes the exact comparison-network median for f32 samples with
// length in {3, 5, 7, 9}. Rejects other lengths with err_unsupported_window and
// non-finite values with err_invalid_sample. Canonicalizes -0.0 to +0.0.
pub fn median_f32(samples []f32) !f32 {
	if samples.len != 3 && samples.len != 5 && samples.len != 7 && samples.len != 9 {
		return errors.new_literal(err_unsupported_window, .invalid_input, 'unsupported median window length')
	}
	for i in 0 .. samples.len {
		if !is_finite_f32(samples[i]) {
			return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f32 sample')
		}
	}
	return match samples.len {
		3 {
			canon_f32(net_median3[f32](samples[0], samples[1], samples[2]))
		}
		5 {
			canon_f32(net_median5[f32](samples[0], samples[1], samples[2], samples[3],
				samples[4]))
		}
		7 {
			canon_f32(net_median7[f32](samples[0], samples[1], samples[2], samples[3],
				samples[4], samples[5], samples[6]))
		}
		else {
			canon_f32(net_median9[f32](samples[0], samples[1], samples[2], samples[3],
				samples[4], samples[5], samples[6], samples[7], samples[8]))
		}
	}
}

// median3_i64 returns the exact median of 3 i64 values using 3 overflow-free comparisons.
pub fn median3_i64(a i64, b i64, c i64) i64 {
	return net_median3[i64](a, b, c)
}

// median5_i64 returns the exact median of 5 i64 values using 7 overflow-free comparisons.
pub fn median5_i64(a i64, b i64, c i64, d i64, e i64) i64 {
	return net_median5[i64](a, b, c, d, e)
}

// median7_i64 returns the exact median of 7 i64 values using 13 overflow-free comparisons.
pub fn median7_i64(vals [7]i64) i64 {
	return net_median7[i64](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6])
}

// median9_i64 returns the exact median of 9 i64 values using 19 overflow-free comparisons.
pub fn median9_i64(vals [9]i64) i64 {
	return net_median9[i64](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6],
		vals[7], vals[8])
}

// median_i64 computes the exact comparison-network median for i64 samples with
// length in {3, 5, 7, 9}. Rejects other lengths with err_unsupported_window.
pub fn median_i64(samples []i64) !i64 {
	return match samples.len {
		3 {
			net_median3[i64](samples[0], samples[1], samples[2])
		}
		5 {
			net_median5[i64](samples[0], samples[1], samples[2], samples[3], samples[4])
		}
		7 {
			net_median7[i64](samples[0], samples[1], samples[2], samples[3], samples[4],
				samples[5], samples[6])
		}
		9 {
			net_median9[i64](samples[0], samples[1], samples[2], samples[3], samples[4],
				samples[5], samples[6], samples[7], samples[8])
		}
		else {
			errors.new_literal(err_unsupported_window, .invalid_input, 'unsupported median window length')
		}
	}
}

// median3_i32 returns the exact median of 3 i32 values using 3 overflow-free comparisons.
pub fn median3_i32(a i32, b i32, c i32) i32 {
	return net_median3[i32](a, b, c)
}

// median5_i32 returns the exact median of 5 i32 values using 7 overflow-free comparisons.
pub fn median5_i32(a i32, b i32, c i32, d i32, e i32) i32 {
	return net_median5[i32](a, b, c, d, e)
}

// median7_i32 returns the exact median of 7 i32 values using 13 overflow-free comparisons.
pub fn median7_i32(vals [7]i32) i32 {
	return net_median7[i32](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6])
}

// median9_i32 returns the exact median of 9 i32 values using 19 overflow-free comparisons.
pub fn median9_i32(vals [9]i32) i32 {
	return net_median9[i32](vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6],
		vals[7], vals[8])
}

// median_i32 computes the exact comparison-network median for i32 samples with
// length in {3, 5, 7, 9}. Rejects other lengths with err_unsupported_window.
pub fn median_i32(samples []i32) !i32 {
	return match samples.len {
		3 {
			net_median3[i32](samples[0], samples[1], samples[2])
		}
		5 {
			net_median5[i32](samples[0], samples[1], samples[2], samples[3], samples[4])
		}
		7 {
			net_median7[i32](samples[0], samples[1], samples[2], samples[3], samples[4],
				samples[5], samples[6])
		}
		9 {
			net_median9[i32](samples[0], samples[1], samples[2], samples[3], samples[4],
				samples[5], samples[6], samples[7], samples[8])
		}
		else {
			errors.new_literal(err_unsupported_window, .invalid_input, 'unsupported median window length')
		}
	}
}

// new_scalar_median_filter constructs a pure-value sliding median filter for f64 streams.
// Rejects .unset with err_invalid_config.
pub fn new_scalar_median_filter(window MedianWindow) !ScalarMedianFilter {
	if !window.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'median window must not be .unset')
	}
	return ScalarMedianFilter{
		win:   window
		valid: true
	}
}

// push validates and appends value into f's bounded ring buffer atomically.
// Rejects uninitialized filter with err_uninitialized and NaN/Inf with err_invalid_sample.
pub fn (mut f ScalarMedianFilter) push(value f64) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scalar median filter')
	}
	if !math.is_finite(value) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-finite f64 sample')
	}
	n := f.win.size()
	f.slots[f.head] = canon_f64(value)
	f.head = (f.head + 1) % n
	if f.count < n {
		f.count++
	}
}

// median computes the exact fixed comparison-network median over f's full window
// without mutating f. Fails closed with err_window_not_ready while len() < window_size().
pub fn (f &ScalarMedianFilter) median() !f64 {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scalar median filter')
	}
	n := f.win.size()
	if f.count < n {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	return match f.win {
		.w3 {
			canon_f64(net_median3[f64](f.slots[0], f.slots[1], f.slots[2]))
		}
		.w5 {
			canon_f64(net_median5[f64](f.slots[0], f.slots[1], f.slots[2], f.slots[3],
				f.slots[4]))
		}
		.w7 {
			canon_f64(net_median7[f64](f.slots[0], f.slots[1], f.slots[2], f.slots[3],
				f.slots[4], f.slots[5], f.slots[6]))
		}
		.w9 {
			canon_f64(net_median9[f64](f.slots[0], f.slots[1], f.slots[2], f.slots[3],
				f.slots[4], f.slots[5], f.slots[6], f.slots[7], f.slots[8]))
		}
		.unset {
			errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scalar median filter')
		}
	}
}

// reset clears buffered samples while preserving the configured window size.
pub fn (mut f ScalarMedianFilter) reset() {
	if !f.valid {
		return
	}
	f.slots = [9]f64{}
	f.head = 0
	f.count = 0
}

// is_valid reports whether f was validly constructed.
pub fn (f &ScalarMedianFilter) is_valid() bool {
	return f.valid
}

// is_ready reports whether f has collected a full window of samples.
pub fn (f &ScalarMedianFilter) is_ready() bool {
	return f.valid && f.count == f.win.size()
}

// len returns the current number of buffered samples (0..window_size()).
pub fn (f &ScalarMedianFilter) len() int {
	return if f.valid { f.count } else { 0 }
}

// window returns the configured MedianWindow (.unset if invalid).
pub fn (f &ScalarMedianFilter) window() MedianWindow {
	return if f.valid { f.win } else { .unset }
}

// window_size returns the configured sample count N (0 if invalid).
pub fn (f &ScalarMedianFilter) window_size() int {
	return if f.valid { f.win.size() } else { 0 }
}

// new_int_median_filter constructs a pure-value sliding median filter for i64 streams.
// Rejects .unset with err_invalid_config.
pub fn new_int_median_filter(window MedianWindow) !IntMedianFilter {
	if !window.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'median window must not be .unset')
	}
	return IntMedianFilter{
		win:   window
		valid: true
	}
}

// push appends value into f's bounded ring buffer.
pub fn (mut f IntMedianFilter) push(value i64) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized int median filter')
	}
	n := f.win.size()
	f.slots[f.head] = value
	f.head = (f.head + 1) % n
	if f.count < n {
		f.count++
	}
}

// median computes the exact fixed comparison-network median over f's full window
// without mutating f. Fails closed with err_window_not_ready while len() < window_size().
pub fn (f &IntMedianFilter) median() !i64 {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized int median filter')
	}
	n := f.win.size()
	if f.count < n {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	return match f.win {
		.w3 {
			net_median3[i64](f.slots[0], f.slots[1], f.slots[2])
		}
		.w5 {
			net_median5[i64](f.slots[0], f.slots[1], f.slots[2], f.slots[3], f.slots[4])
		}
		.w7 {
			net_median7[i64](f.slots[0], f.slots[1], f.slots[2], f.slots[3], f.slots[4],
				f.slots[5], f.slots[6])
		}
		.w9 {
			net_median9[i64](f.slots[0], f.slots[1], f.slots[2], f.slots[3], f.slots[4],
				f.slots[5], f.slots[6], f.slots[7], f.slots[8])
		}
		.unset {
			errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized int median filter')
		}
	}
}

// reset clears buffered samples while preserving the configured window size.
pub fn (mut f IntMedianFilter) reset() {
	if !f.valid {
		return
	}
	f.slots = [9]i64{}
	f.head = 0
	f.count = 0
}

// is_valid reports whether f was validly constructed.
pub fn (f &IntMedianFilter) is_valid() bool {
	return f.valid
}

// is_ready reports whether f has collected a full window of samples.
pub fn (f &IntMedianFilter) is_ready() bool {
	return f.valid && f.count == f.win.size()
}

// len returns the current number of buffered samples (0..window_size()).
pub fn (f &IntMedianFilter) len() int {
	return if f.valid { f.count } else { 0 }
}

// window returns the configured MedianWindow (.unset if invalid).
pub fn (f &IntMedianFilter) window() MedianWindow {
	return if f.valid { f.win } else { .unset }
}

// window_size returns the configured sample count N (0 if invalid).
pub fn (f &IntMedianFilter) window_size() int {
	return if f.valid { f.win.size() } else { 0 }
}

fn validate_median_filter_config(cfg MedianFilterConfig) ! {
	if !cfg.unit.is_valid() || cfg.quality_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid median filter config')
	}
	if cfg.calibration_version == 0 {
		if cfg.quality_policy == .require_all_good || !same_unit(cfg.unit, units.unit_scalar()) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'uncalibrated median filter requires unit_scalar and propagate_worst_quality')
		}
	}
}

fn validate_reading_slot(r Reading, expected_unit units.Unit, expected_periph u32, expected_cal u32, policy MedianQualityPolicy, has_prev bool, prev_ts clock.Instant) !MedianSlot {
	if !r.value.is_valid() || !math.is_finite(r.value.value()) || r.quality == .unset {
		return errors.new_literal(err_invalid_sample, .corrupt, 'invalid reading sample')
	}
	if !r.timestamp.is_valid() || !r.observed_at.is_valid() {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'invalid reading timestamp')
	}
	if has_prev
		&& (r.timestamp.domain_id() != prev_ts.domain_id() || r.timestamp.nanos() < prev_ts.nanos()) {
		return errors.new_literal(err_invalid_timestamp, .invalid_input, 'reading timestamp regressed or changed clock domain')
	}
	if !same_unit(r.value.unit(), expected_unit) {
		return errors.new_literal(err_unit_mismatch, .invalid_input, 'reading unit mismatch')
	}
	if r.source_peripheral_id != expected_periph || r.calibration_version != expected_cal {
		return errors.new_literal(err_provenance_mismatch, .conflict, 'reading peripheral or calibration mismatch')
	}
	if (r.calibration_version == 0
		&& (r.quality == .good || r.quality == .degraded_expired_calibration))
		|| (r.calibration_version != 0 && r.quality == .degraded_uncalibrated) {
		return errors.new_literal(err_invalid_sample, .corrupt, 'contradictory reading calibration quality')
	}
	if policy == .require_all_good && r.quality != .good {
		return errors.new_literal(err_invalid_sample, .corrupt, 'non-good reading rejected under require_all_good')
	}
	return MedianSlot{
		val:  canon_f64(r.value.value())
		raw:  r.raw_value
		qual: r.quality
	}
}

fn build_filtered_reading(med MedianSlot, worst_qual ReadingQuality, u units.Unit, periph_id u32, cal_ver u32, last_ts clock.Instant, last_obs clock.Timestamp) !Reading {
	q := units.new_quantity(canon_f64(med.val), u) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_sample, .corrupt, 'invalid filtered median quantity')
	}
	return Reading{
		value:                q
		raw_value:            med.raw
		quality:              worst_qual
		timestamp:            last_ts
		observed_at:          last_obs
		source_peripheral_id: periph_id
		calibration_version:  cal_ver
	}
}

// new_median_filter3 validates cfg and constructs a pure-value 3-sample Reading median filter.
pub fn new_median_filter3(cfg MedianFilterConfig) !MedianFilter3 {
	validate_median_filter_config(cfg)!
	return MedianFilter3{
		unit:                 cfg.unit
		source_peripheral_id: cfg.source_peripheral_id
		calibration_version:  cfg.calibration_version
		quality_policy:       cfg.quality_policy
		valid:                true
	}
}

// push validates reading against f's unit, peripheral, calibration, non-decreasing
// same-domain monotonic timestamp, and quality policy, appending it atomically on
// success. Any failure leaves f completely unchanged.
pub fn (mut f MedianFilter3) push(reading Reading) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	slot := validate_reading_slot(reading, f.unit, f.source_peripheral_id, f.calibration_version,
		f.quality_policy, f.count > 0, f.last_ts)!
	f.slots[f.head] = slot
	f.head = (f.head + 1) % 3
	if f.count < 3 {
		f.count++
	}
	f.last_ts = reading.timestamp
	f.last_obs = reading.observed_at
}

// median returns the exact 3-sample comparison-network median Reading (value and
// raw_value from the median sample selected by (value, raw_value), combined
// worst-window ReadingQuality, and the most recently pushed sample's timestamps).
pub fn (f &MedianFilter3) median() !Reading {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	if f.count < 3 {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	med := net_slot_median3(f.slots)
	mut worst := f.slots[0].qual
	worst = combine_quality_valid(worst, f.slots[1].qual)
	worst = combine_quality_valid(worst, f.slots[2].qual)
	return build_filtered_reading(med, worst, f.unit, f.source_peripheral_id, f.calibration_version,
		f.last_ts, f.last_obs)
}

// reset clears buffered samples while preserving configuration.
pub fn (mut f MedianFilter3) reset() {
	if !f.valid {
		return
	}
	f.slots = [3]MedianSlot{}
	f.head = 0
	f.count = 0
	f.last_ts = clock.Instant{}
	f.last_obs = clock.Timestamp{}
}

// is_valid reports whether f was validly constructed.
pub fn (f &MedianFilter3) is_valid() bool {
	return f.valid
}

// is_ready reports whether f holds 3 buffered readings.
pub fn (f &MedianFilter3) is_ready() bool {
	return f.valid && f.count == 3
}

// len returns the current buffered sample count (0..3).
pub fn (f &MedianFilter3) len() int {
	return if f.valid { f.count } else { 0 }
}

// window_size returns 3 when valid (0 if uninitialized).
pub fn (f &MedianFilter3) window_size() int {
	return if f.valid { 3 } else { 0 }
}

// comparison_count returns the exact comparator count (3) when valid (0 if uninitialized).
pub fn (f &MedianFilter3) comparison_count() int {
	return if f.valid { 3 } else { 0 }
}

// unit returns the configured measurement Unit.
pub fn (f &MedianFilter3) unit() units.Unit {
	return f.unit
}

// source_peripheral_id returns the configured peripheral ID.
pub fn (f &MedianFilter3) source_peripheral_id() u32 {
	return if f.valid { f.source_peripheral_id } else { 0 }
}

// calibration_version returns the configured calibration revision.
pub fn (f &MedianFilter3) calibration_version() u32 {
	return if f.valid { f.calibration_version } else { 0 }
}

// quality_policy returns the configured MedianQualityPolicy (.unset if uninitialized).
pub fn (f &MedianFilter3) quality_policy() MedianQualityPolicy {
	return if f.valid { f.quality_policy } else { .unset }
}

// new_median_filter5 validates cfg and constructs a pure-value 5-sample Reading median filter.
pub fn new_median_filter5(cfg MedianFilterConfig) !MedianFilter5 {
	validate_median_filter_config(cfg)!
	return MedianFilter5{
		unit:                 cfg.unit
		source_peripheral_id: cfg.source_peripheral_id
		calibration_version:  cfg.calibration_version
		quality_policy:       cfg.quality_policy
		valid:                true
	}
}

// push validates reading against f's unit, peripheral, calibration, non-decreasing
// same-domain monotonic timestamp, and quality policy, appending it atomically on
// success. Any failure leaves f completely unchanged.
pub fn (mut f MedianFilter5) push(reading Reading) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	slot := validate_reading_slot(reading, f.unit, f.source_peripheral_id, f.calibration_version,
		f.quality_policy, f.count > 0, f.last_ts)!
	f.slots[f.head] = slot
	f.head = (f.head + 1) % 5
	if f.count < 5 {
		f.count++
	}
	f.last_ts = reading.timestamp
	f.last_obs = reading.observed_at
}

// median returns the exact 5-sample comparison-network median Reading (value and
// raw_value from the median sample selected by (value, raw_value), combined
// worst-window ReadingQuality, and the most recently pushed sample's timestamps).
pub fn (f &MedianFilter5) median() !Reading {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	if f.count < 5 {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	med := net_slot_median5(f.slots)
	mut worst := f.slots[0].qual
	for i in 1 .. 5 {
		worst = combine_quality_valid(worst, f.slots[i].qual)
	}
	return build_filtered_reading(med, worst, f.unit, f.source_peripheral_id, f.calibration_version,
		f.last_ts, f.last_obs)
}

// reset clears buffered samples while preserving configuration.
pub fn (mut f MedianFilter5) reset() {
	if !f.valid {
		return
	}
	f.slots = [5]MedianSlot{}
	f.head = 0
	f.count = 0
	f.last_ts = clock.Instant{}
	f.last_obs = clock.Timestamp{}
}

// is_valid reports whether f was validly constructed.
pub fn (f &MedianFilter5) is_valid() bool {
	return f.valid
}

// is_ready reports whether f holds 5 buffered readings.
pub fn (f &MedianFilter5) is_ready() bool {
	return f.valid && f.count == 5
}

// len returns the current buffered sample count (0..5).
pub fn (f &MedianFilter5) len() int {
	return if f.valid { f.count } else { 0 }
}

// window_size returns 5 when valid (0 if uninitialized).
pub fn (f &MedianFilter5) window_size() int {
	return if f.valid { 5 } else { 0 }
}

// comparison_count returns the exact comparator count (7) when valid (0 if uninitialized).
pub fn (f &MedianFilter5) comparison_count() int {
	return if f.valid { 7 } else { 0 }
}

// unit returns the configured measurement Unit.
pub fn (f &MedianFilter5) unit() units.Unit {
	return f.unit
}

// source_peripheral_id returns the configured peripheral ID.
pub fn (f &MedianFilter5) source_peripheral_id() u32 {
	return if f.valid { f.source_peripheral_id } else { 0 }
}

// calibration_version returns the configured calibration revision.
pub fn (f &MedianFilter5) calibration_version() u32 {
	return if f.valid { f.calibration_version } else { 0 }
}

// quality_policy returns the configured MedianQualityPolicy (.unset if uninitialized).
pub fn (f &MedianFilter5) quality_policy() MedianQualityPolicy {
	return if f.valid { f.quality_policy } else { .unset }
}

// new_median_filter7 validates cfg and constructs a pure-value 7-sample Reading median filter.
pub fn new_median_filter7(cfg MedianFilterConfig) !MedianFilter7 {
	validate_median_filter_config(cfg)!
	return MedianFilter7{
		unit:                 cfg.unit
		source_peripheral_id: cfg.source_peripheral_id
		calibration_version:  cfg.calibration_version
		quality_policy:       cfg.quality_policy
		valid:                true
	}
}

// push validates reading against f's unit, peripheral, calibration, non-decreasing
// same-domain monotonic timestamp, and quality policy, appending it atomically on
// success. Any failure leaves f completely unchanged.
pub fn (mut f MedianFilter7) push(reading Reading) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	slot := validate_reading_slot(reading, f.unit, f.source_peripheral_id, f.calibration_version,
		f.quality_policy, f.count > 0, f.last_ts)!
	f.slots[f.head] = slot
	f.head = (f.head + 1) % 7
	if f.count < 7 {
		f.count++
	}
	f.last_ts = reading.timestamp
	f.last_obs = reading.observed_at
}

// median returns the exact 7-sample comparison-network median Reading (value and
// raw_value from the median sample selected by (value, raw_value), combined
// worst-window ReadingQuality, and the most recently pushed sample's timestamps).
pub fn (f &MedianFilter7) median() !Reading {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	if f.count < 7 {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	med := net_slot_median7(f.slots)
	mut worst := f.slots[0].qual
	for i in 1 .. 7 {
		worst = combine_quality_valid(worst, f.slots[i].qual)
	}
	return build_filtered_reading(med, worst, f.unit, f.source_peripheral_id, f.calibration_version,
		f.last_ts, f.last_obs)
}

// reset clears buffered samples while preserving configuration.
pub fn (mut f MedianFilter7) reset() {
	if !f.valid {
		return
	}
	f.slots = [7]MedianSlot{}
	f.head = 0
	f.count = 0
	f.last_ts = clock.Instant{}
	f.last_obs = clock.Timestamp{}
}

// is_valid reports whether f was validly constructed.
pub fn (f &MedianFilter7) is_valid() bool {
	return f.valid
}

// is_ready reports whether f holds 7 buffered readings.
pub fn (f &MedianFilter7) is_ready() bool {
	return f.valid && f.count == 7
}

// len returns the current buffered sample count (0..7).
pub fn (f &MedianFilter7) len() int {
	return if f.valid { f.count } else { 0 }
}

// window_size returns 7 when valid (0 if uninitialized).
pub fn (f &MedianFilter7) window_size() int {
	return if f.valid { 7 } else { 0 }
}

// comparison_count returns the exact comparator count (13) when valid (0 if uninitialized).
pub fn (f &MedianFilter7) comparison_count() int {
	return if f.valid { 13 } else { 0 }
}

// unit returns the configured measurement Unit.
pub fn (f &MedianFilter7) unit() units.Unit {
	return f.unit
}

// source_peripheral_id returns the configured peripheral ID.
pub fn (f &MedianFilter7) source_peripheral_id() u32 {
	return if f.valid { f.source_peripheral_id } else { 0 }
}

// calibration_version returns the configured calibration revision.
pub fn (f &MedianFilter7) calibration_version() u32 {
	return if f.valid { f.calibration_version } else { 0 }
}

// quality_policy returns the configured MedianQualityPolicy (.unset if uninitialized).
pub fn (f &MedianFilter7) quality_policy() MedianQualityPolicy {
	return if f.valid { f.quality_policy } else { .unset }
}

// new_median_filter9 validates cfg and constructs a pure-value 9-sample Reading median filter.
pub fn new_median_filter9(cfg MedianFilterConfig) !MedianFilter9 {
	validate_median_filter_config(cfg)!
	return MedianFilter9{
		unit:                 cfg.unit
		source_peripheral_id: cfg.source_peripheral_id
		calibration_version:  cfg.calibration_version
		quality_policy:       cfg.quality_policy
		valid:                true
	}
}

// push validates reading against f's unit, peripheral, calibration, non-decreasing
// same-domain monotonic timestamp, and quality policy, appending it atomically on
// success. Any failure leaves f completely unchanged.
pub fn (mut f MedianFilter9) push(reading Reading) ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	slot := validate_reading_slot(reading, f.unit, f.source_peripheral_id, f.calibration_version,
		f.quality_policy, f.count > 0, f.last_ts)!
	f.slots[f.head] = slot
	f.head = (f.head + 1) % 9
	if f.count < 9 {
		f.count++
	}
	f.last_ts = reading.timestamp
	f.last_obs = reading.observed_at
}

// median returns the exact 9-sample comparison-network median Reading (value and
// raw_value from the median sample selected by (value, raw_value), combined
// worst-window ReadingQuality, and the most recently pushed sample's timestamps).
pub fn (f &MedianFilter9) median() !Reading {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized median filter')
	}
	if f.count < 9 {
		return errors.new_literal(err_window_not_ready, .conflict, 'median window is not yet full')
	}
	med := net_slot_median9(f.slots)
	mut worst := f.slots[0].qual
	for i in 1 .. 9 {
		worst = combine_quality_valid(worst, f.slots[i].qual)
	}
	return build_filtered_reading(med, worst, f.unit, f.source_peripheral_id, f.calibration_version,
		f.last_ts, f.last_obs)
}

// reset clears buffered samples while preserving configuration.
pub fn (mut f MedianFilter9) reset() {
	if !f.valid {
		return
	}
	f.slots = [9]MedianSlot{}
	f.head = 0
	f.count = 0
	f.last_ts = clock.Instant{}
	f.last_obs = clock.Timestamp{}
}

// is_valid reports whether f was validly constructed.
pub fn (f &MedianFilter9) is_valid() bool {
	return f.valid
}

// is_ready reports whether f holds 9 buffered readings.
pub fn (f &MedianFilter9) is_ready() bool {
	return f.valid && f.count == 9
}

// len returns the current buffered sample count (0..9).
pub fn (f &MedianFilter9) len() int {
	return if f.valid { f.count } else { 0 }
}

// window_size returns 9 when valid (0 if uninitialized).
pub fn (f &MedianFilter9) window_size() int {
	return if f.valid { 9 } else { 0 }
}

// comparison_count returns the exact comparator count (19) when valid (0 if uninitialized).
pub fn (f &MedianFilter9) comparison_count() int {
	return if f.valid { 19 } else { 0 }
}

// unit returns the configured measurement Unit.
pub fn (f &MedianFilter9) unit() units.Unit {
	return f.unit
}

// source_peripheral_id returns the configured peripheral ID.
pub fn (f &MedianFilter9) source_peripheral_id() u32 {
	return if f.valid { f.source_peripheral_id } else { 0 }
}

// calibration_version returns the configured calibration revision.
pub fn (f &MedianFilter9) calibration_version() u32 {
	return if f.valid { f.calibration_version } else { 0 }
}

// quality_policy returns the configured MedianQualityPolicy (.unset if uninitialized).
pub fn (f &MedianFilter9) quality_policy() MedianQualityPolicy {
	return if f.valid { f.quality_policy } else { .unset }
}
