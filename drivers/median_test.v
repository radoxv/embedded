module drivers

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import embedded.board
import embedded.hal
import kernels.units
import math
import time

struct MedianE2eState {
mut:
	raw_value i64
	quality   hal.SampleQuality = .valid
	ts        clock.Instant
}

fn median_e2e_read_cb(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	st := unsafe { &MedianE2eState(user_data) }
	return hal.Sample{
		channel:   0
		raw_value: st.raw_value
		timestamp: st.ts
		quality:   st.quality
		valid:     true
	}
}

fn make_median_reading(val f64, raw i64, u units.Unit, qual ReadingQuality, periph_id u32, cal_ver u32, inst clock.Instant, obs_sec i64) !Reading {
	q := units.new_quantity(val, u)!
	obs := clock.new_timestamp(obs_sec, 0, 0, .utc_z, 0, .system_utc)!
	return Reading{
		value:                q
		raw_value:            raw
		quality:              qual
		timestamp:            inst
		observed_at:          obs
		source_peripheral_id: periph_id
		calibration_version:  cal_ver
	}
}

fn check_f32_median_err(vals []f32, expected_code int) {
	if _ := median_f32(vals) {
		assert false
	} else {
		assert errors.code_of(err) == expected_code
		errors.destroy_error(err)
	}
}

fn check_i32_median_err(vals []i32, expected_code int) {
	if _ := median_i32(vals) {
		assert false
	} else {
		assert errors.code_of(err) == expected_code
		errors.destroy_error(err)
	}
}

fn check_f32_median_ok(vals []f32, expected f32) ! {
	m := median_f32(vals)!
	assert m == expected
	assert math.f32_bits(m) == math.f32_bits(expected)
}

fn check_i32_median_ok(vals []i32, expected i32) ! {
	m := median_i32(vals)!
	assert m == expected
}

fn test_median_window_metadata_and_fail_closed() {
	assert !MedianWindow.unset.is_valid()
	assert MedianWindow.unset.size() == 0
	assert MedianWindow.unset.comparison_count() == 0

	assert MedianWindow.w3.is_valid() && MedianWindow.w3.size() == 3
		&& MedianWindow.w3.comparison_count() == 3
	assert MedianWindow.w5.is_valid() && MedianWindow.w5.size() == 5
		&& MedianWindow.w5.comparison_count() == 7
	assert MedianWindow.w7.is_valid() && MedianWindow.w7.size() == 7
		&& MedianWindow.w7.comparison_count() == 13
	assert MedianWindow.w9.is_valid() && MedianWindow.w9.size() == 9
		&& MedianWindow.w9.comparison_count() == 19
}

fn verify_fixed_f32_medians() ! {
	nz32 := math.f32_from_bits(u32(0x8000_0000))
	sub_pos32 := math.f32_from_bits(u32(0x0000_0001))
	sub_neg32 := math.f32_from_bits(u32(0x8000_0001))
	assert math.f32_bits(median3_f32(nz32, nz32, nz32)!) == u32(0)
	assert math.f32_bits(median3_f32(f32(1.0), nz32, f32(-1.0))!) == u32(0)
	assert median3_f32(-math.max_f32, sub_pos32, math.max_f32)! == sub_pos32
	assert median3_f32(sub_neg32, f32(-1.0), sub_pos32)! == sub_neg32
	assert median5_f32(f32(5.0), f32(1.0), f32(3.0), f32(4.0), f32(2.0))! == f32(3.0)
	assert median7_f32([f32(7.0), 1.0, 6.0, 2.0, 5.0, 3.0, 4.0]!)! == f32(4.0)
	assert median9_f32([f32(9.0), 1.0, 8.0, 2.0, 7.0, 3.0, 6.0, 4.0, 5.0]!)! == f32(5.0)
}

fn assert_filter3_state_eq(a MedianFilter3, b MedianFilter3) {
	assert a.valid == b.valid
	assert a.head == b.head
	assert a.count == b.count
	assert a.last_ts.nanos() == b.last_ts.nanos()
	assert a.last_ts.domain_id() == b.last_ts.domain_id()
	assert a.last_obs.unix_seconds() == b.last_obs.unix_seconds()
	assert a.last_obs.nanoseconds() == b.last_obs.nanoseconds()
	for i in 0 .. 3 {
		assert math.f64_bits(a.slots[i].val) == math.f64_bits(b.slots[i].val)
		assert a.slots[i].raw == b.slots[i].raw
		assert a.slots[i].qual == b.slots[i].qual
	}
}

fn test_median_stateless_f64_f32_i64_i32_basic_and_extremes() ! {
	assert median3_f64(10.0, -2.5, 4.25)! == 4.25
	assert median5_f64(9.0, 1.0, 5.0, 3.0, 7.0)! == 5.0
	assert median7_f64([7.0, 1.0, 6.0, 2.0, 5.0, 3.0, 4.0]!)! == 4.0
	assert median9_f64([9.0, 1.0, 8.0, 2.0, 7.0, 3.0, 6.0, 4.0, 5.0]!)! == 5.0

	// Negative zero canonicalizes to +0.0 regardless of input order
	nz64 := math.f64_from_bits(u64(0x8000_0000_0000_0000))
	m_nz1 := median3_f64(nz64, 0.0, 1.0)!
	m_nz2 := median3_f64(0.0, nz64, 1.0)!
	m_nz3 := median3_f64(nz64, nz64, nz64)!
	m_nz4 := median3_f64(1.0, nz64, -1.0)!
	assert math.f64_bits(m_nz1) == u64(0)
	assert math.f64_bits(m_nz2) == u64(0)
	assert math.f64_bits(m_nz3) == u64(0)
	assert math.f64_bits(m_nz4) == u64(0)

	// Subnormals (pos/neg) and extreme finite f64
	sub_pos := math.f64_from_bits(u64(1))
	sub_neg := math.f64_from_bits(u64(0x8000_0000_0000_0001))
	assert median3_f64(-math.max_f64, sub_pos, math.max_f64)! == sub_pos
	assert median3_f64(sub_neg, -1.0, sub_pos)! == sub_neg

	// Isolated f32 fixed-size assertions (zero owned locals / defer in helper)
	verify_fixed_f32_medians()!

	// Signed integer extremes (min_i64/max_i64, min_i32/max_i32) with no overflow
	assert median3_i64(min_i64, max_i64, min_i64 + 1) == min_i64 + 1
	assert median5_i64(max_i64, min_i64, max_i64 - 1, min_i64 + 1, 0) == 0
	assert median7_i64([max_i64, min_i64, 0, max_i64 - 1, min_i64 + 1, -1, 1]!) == 0
	assert median9_i64([max_i64, min_i64, 5, -5, max_i64 - 1, min_i64 + 1, 0, -1, 1]!) == 0

	assert median3_i32(min_i32, max_i32, min_i32 + 1) == min_i32 + 1
	assert median5_i32(max_i32, min_i32, max_i32 - 1, min_i32 + 1, 0) == 0
	assert median7_i32([max_i32, min_i32, 0, max_i32 - 1, min_i32 + 1, -1, 1]!) == 0
	assert median9_i32([max_i32, min_i32, 5, -5, max_i32 - 1, min_i32 + 1, 0, -1, 1]!) == 0

	// Slice helpers
	s5_f64 := [9.0, -1.0, 3.0, 7.0, 2.0]
	defer {
		unsafe { s5_f64.free() }
	}
	assert median_f64(s5_f64)! == 3.0

	s5_f32 := [f32(9.0), -1.0, 3.0, 7.0, 2.0]
	defer {
		unsafe { s5_f32.free() }
	}
	check_f32_median_ok(s5_f32, f32(3.0))!

	s5_i64 := [max_i64, min_i64, i64(-42), i64(100), i64(0)]
	defer {
		unsafe { s5_i64.free() }
	}
	assert median_i64(s5_i64)! == 0

	s5_i32 := [max_i32, min_i32, i32(-42), i32(100), i32(0)]
	defer {
		unsafe { s5_i32.free() }
	}
	check_i32_median_ok(s5_i32, i32(0))!
}

fn test_median_stateless_rejects_nan_inf_and_unsupported_windows() {
	nan64 := math.nan()
	pinf64 := math.inf(1)
	ninf64 := math.inf(-1)

	if _ := median3_f64(nan64, 1.0, 2.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := median5_f64(1.0, pinf64, 2.0, 3.0, 4.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := median7_f64([1.0, 2.0, 3.0, ninf64, 5.0, 6.0, 7.0]!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := median9_f64([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, nan64]!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}

	// f32 NaN / sNaN / +-Inf rejection (positive & negative quiet/signaling NaN bit patterns)
	pos_qnan32 := math.f32_from_bits(u32(0x7fc0_0000))
	neg_qnan32 := math.f32_from_bits(u32(0xffc0_0000))
	pos_snan32 := math.f32_from_bits(u32(0x7f80_0001))
	neg_snan32 := math.f32_from_bits(u32(0xff80_0001))
	pinf32 := math.f32_from_bits(u32(0x7f80_0000))
	ninf32 := math.f32_from_bits(u32(0xff80_0000))
	for bad32 in [pos_qnan32, neg_qnan32, pos_snan32, neg_snan32, pinf32, ninf32]! {
		if _ := median3_f32(f32(1.0), bad32, f32(2.0)) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_sample
			errors.destroy_error(err)
		}
	}
	if _ := median5_f32(f32(1.0), f32(2.0), pinf32, f32(4.0), f32(5.0)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := median7_f32([f32(1.0), 2.0, 3.0, 4.0, 5.0, 6.0, pos_snan32]!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := median9_f32([f32(1.0), 2.0, 3.0, 4.0, ninf32, 6.0, 7.0, 8.0, 9.0]!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}

	// Unsupported window lengths: 0, 1, 2, 4, 6, 8, 10
	bad_lens := [0, 1, 2, 4, 6, 8, 10]
	defer {
		unsafe { bad_lens.free() }
	}
	for n in bad_lens {
		mut a64 := []f64{len: n, cap: n}
		if _ := median_f64(a64) {
			unsafe { a64.free() }
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_window
			errors.destroy_error(err)
		}
		unsafe { a64.free() }

		mut a32 := []f32{len: n, cap: n}
		check_f32_median_err(a32, err_unsupported_window)
		unsafe { a32.free() }

		mut ai64 := []i64{len: n, cap: n}
		if _ := median_i64(ai64) {
			unsafe { ai64.free() }
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_window
			errors.destroy_error(err)
		}
		unsafe { ai64.free() }

		mut ai32 := []i32{len: n, cap: n}
		check_i32_median_err(ai32, err_unsupported_window)
		unsafe { ai32.free() }
	}
}

fn test_scalar_and_int_median_filters_sliding_and_atomicity() ! {
	// Zero-value and .unset fail closed
	if _ := new_scalar_median_filter(.unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	mut zsf := ScalarMedianFilter{}
	assert !zsf.is_valid() && !zsf.is_ready() && zsf.len() == 0 && zsf.window() == .unset
	if _ := zsf.push(1.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zsf.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut sf := new_scalar_median_filter(.w5)!
	assert sf.is_valid() && !sf.is_ready() && sf.window_size() == 5
	sf.push(10.0)!
	sf.push(2.0)!
	if _ := sf.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_window_not_ready
		errors.destroy_error(err)
	}
	sf.push(100.0)!
	sf.push(5.0)!
	sf.push(7.0)!
	assert sf.is_ready() && sf.len() == 5
	assert sf.median()! == 7.0

	// Failed NaN push preserves full state atomically
	if _ := sf.push(math.nan()) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	assert sf.len() == 5 && sf.median()! == 7.0

	// Sliding window overwrites oldest (10.0 -> 1.0): window is [1, 2, 100, 5, 7] => median 5.0
	sf.push(1.0)!
	assert sf.median()! == 5.0

	sf.reset()
	assert sf.is_valid() && !sf.is_ready() && sf.len() == 0

	// Table-driven lifecycle across all 4 windows (.w3, .w5, .w7, .w9) for ScalarMedianFilter & IntMedianFilter
	if _ := new_int_median_filter(.unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	mut zimf := IntMedianFilter{}
	assert !zimf.is_valid() && !zimf.is_ready() && zimf.len() == 0 && zimf.window() == .unset
		&& zimf.window_size() == 0
	if _ := zimf.push(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zimf.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	wins := [MedianWindow.w3, .w5, .w7, .w9]
	defer {
		unsafe { wins.free() }
	}
	for w in wins {
		n := w.size()
		mut sf_w := new_scalar_median_filter(w)!
		mut imf_w := new_int_median_filter(w)!
		assert sf_w.window() == w && sf_w.window_size() == n
		assert imf_w.window() == w && imf_w.window_size() == n

		// Warmup: median fails with err_window_not_ready until N samples arrive
		for i in 0 .. n - 1 {
			if _ := sf_w.median() {
				assert false
			} else {
				assert errors.code_of(err) == err_window_not_ready
				errors.destroy_error(err)
			}
			if _ := imf_w.median() {
				assert false
			} else {
				assert errors.code_of(err) == err_window_not_ready
				errors.destroy_error(err)
			}
			sf_w.push(f64(i + 1))!
			imf_w.push(i64(i + 1))!
		}
		// Reject NaN, +Inf, -Inf atomically during warmup
		for bad in [math.nan(), math.inf(1), math.inf(-1)]! {
			if _ := sf_w.push(bad) {
				assert false
			} else {
				assert errors.code_of(err) == err_invalid_sample
				errors.destroy_error(err)
			}
		}
		assert sf_w.len() == n - 1 && !sf_w.is_ready()

		sf_w.push(f64(n))!
		imf_w.push(i64(n))!
		assert sf_w.is_ready() && sf_w.median()! == f64((n + 1) / 2)
		assert imf_w.is_ready() && imf_w.median()! == i64((n + 1) / 2)

		// Reject NaN, +Inf, -Inf atomically when full
		for bad in [math.nan(), math.inf(1), math.inf(-1)]! {
			if _ := sf_w.push(bad) {
				assert false
			} else {
				assert errors.code_of(err) == err_invalid_sample
				errors.destroy_error(err)
			}
		}
		assert sf_w.median()! == f64((n + 1) / 2)

		// reset() -> err_window_not_ready -> refill
		sf_w.reset()
		imf_w.reset()
		assert sf_w.is_valid() && !sf_w.is_ready() && sf_w.len() == 0
		assert imf_w.is_valid() && !imf_w.is_ready() && imf_w.len() == 0
		if _ := sf_w.median() {
			assert false
		} else {
			assert errors.code_of(err) == err_window_not_ready
			errors.destroy_error(err)
		}
		if _ := imf_w.median() {
			assert false
		} else {
			assert errors.code_of(err) == err_window_not_ready
			errors.destroy_error(err)
		}
		for i in 0 .. n {
			sf_w.push(f64(100 + i))!
			imf_w.push(i64(100 + i))!
		}
		assert sf_w.median()! == f64(100 + n / 2)
		assert imf_w.median()! == i64(100 + n / 2)
	}

	mut imf := new_int_median_filter(.w3)!
	imf.push(max_i64)!
	imf.push(min_i64)!
	imf.push(42)!
	assert imf.is_ready() && imf.median()! == 42
	imf.push(-10)!
	assert imf.median()! == -10
}

fn test_combine_reading_quality_explicit_precedence() ! {
	if _ := combine_reading_quality(.unset, .good) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _ := combine_reading_quality(.good, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}

	// Explicit precedence: good < degraded_uncalibrated < saturated < stale < degraded_expired_calibration
	assert combine_reading_quality(.good, .good)! == .good
	assert combine_reading_quality(.good, .degraded_uncalibrated)! == .degraded_uncalibrated
	assert combine_reading_quality(.degraded_uncalibrated, .saturated)! == .saturated
	assert combine_reading_quality(.saturated, .stale)! == .stale
	assert combine_reading_quality(.stale, .degraded_expired_calibration)! == .degraded_expired_calibration
	// Commutativity check
	assert combine_reading_quality(.degraded_expired_calibration, .stale)! == .degraded_expired_calibration
	assert combine_reading_quality(.stale, .saturated)! == .stale
	assert combine_reading_quality(.saturated, .degraded_uncalibrated)! == .saturated
}

fn test_reading_median_filters_coherence_quality_and_atomicity() ! {
	// Zero-value and invalid configs fail closed
	if _ := new_median_filter3(MedianFilterConfig{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_median_filter5(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  0
		quality_policy:       .require_all_good
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_median_filter5(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  0
		quality_policy:       .propagate_worst_quality
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	wall := clock.new_timestamp(1500, 0, 0, .utc_z, 0, .system_utc)!
	mut mc := clock.new_manual_clock(wall, 100)!
	defer {
		mc.destroy()
	}
	t100 := mc.monotonic_now()!
	mc.advance(100 * time.nanosecond)!
	t200 := mc.monotonic_now()!
	mc.advance(100 * time.nanosecond)!
	t300 := mc.monotonic_now()!
	mc.advance(100 * time.nanosecond)!
	t400 := mc.monotonic_now()!

	mut zf3 := MedianFilter3{}
	assert !zf3.is_valid() && zf3.window_size() == 0 && zf3.comparison_count() == 0
	r_good1 := make_median_reading(25.0, 2500, units.unit_celsius(), .good, 10, 1, t100,
		1500)!
	if _ := zf3.push(r_good1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zf3.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	// MedianFilter3 with .require_all_good
	mut f3 := new_median_filter3(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  1
		quality_policy:       .require_all_good
	})!
	assert f3.is_valid() && f3.window_size() == 3 && f3.comparison_count() == 3
	f3.push(r_good1)!
	if _ := f3.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_window_not_ready
		errors.destroy_error(err)
	}
	r_good2 := make_median_reading(90.0, 9000, units.unit_celsius(), .good, 10, 1, t200,
		1501)!
	r_good3 := make_median_reading(26.5, 2650, units.unit_celsius(), .good, 10, 1, t300,
		1502)!
	f3.push(r_good2)!
	f3.push(r_good3)!
	m3 := f3.median()!
	assert m3.value.value() == 26.5
	assert m3.raw_value == 2650
	assert m3.quality == .good
	assert m3.timestamp.nanos() == 300
	assert m3.observed_at.unix_seconds() == 1502
	assert m3.source_peripheral_id == 10
	assert m3.calibration_version == 1

	// Full-struct snapshot before EVERY rejected push verifies strict error atomicity
	// across all slots, head, count, last_ts, and last_obs.
	snap := f3
	r_stale := make_median_reading(99.0, 9900, units.unit_celsius(), .stale, 10, 1, t400,
		1503)!
	if _ := f3.push(r_stale) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	// Contradictory calibrated + .degraded_uncalibrated rejected atomically
	r_contra_cal := make_median_reading(99.0, 9900, units.unit_celsius(), .degraded_uncalibrated,
		10, 1, t400, 1503)!
	if _ := f3.push(r_contra_cal) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	// Unit mismatch (dimension AND scale/offset: Kelvin vs Celsius, Pascal vs Celsius) rejected atomically
	r_kelvin := make_median_reading(298.15, 9900, units.unit_kelvin(), .good, 10, 1, t400,
		1503)!
	if _ := f3.push(r_kelvin) {
		assert false
	} else {
		assert errors.code_of(err) == err_unit_mismatch
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	r_pascal := make_median_reading(99.0, 9900, units.unit_pascal(), .good, 10, 1, t400,
		1503)!
	if _ := f3.push(r_pascal) {
		assert false
	} else {
		assert errors.code_of(err) == err_unit_mismatch
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	// Peripheral and calibration version mismatch rejected atomically
	r_periph := make_median_reading(99.0, 9900, units.unit_celsius(), .good, 99, 1, t400,
		1503)!
	if _ := f3.push(r_periph) {
		assert false
	} else {
		assert errors.code_of(err) == err_provenance_mismatch
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	r_cal := make_median_reading(99.0, 9900, units.unit_celsius(), .good, 10, 2, t400,
		1503)!
	if _ := f3.push(r_cal) {
		assert false
	} else {
		assert errors.code_of(err) == err_provenance_mismatch
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	// Invalid, regressing, and cross-domain monotonic timestamps rejected atomically
	r_bad_ts := Reading{
		value:                r_good1.value
		raw_value:            9900
		quality:              .good
		timestamp:            clock.Instant{}
		observed_at:          r_good1.observed_at
		source_peripheral_id: 10
		calibration_version:  1
	}
	if _ := f3.push(r_bad_ts) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_timestamp
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	r_reg_ts := make_median_reading(99.0, 9900, units.unit_celsius(), .good, 10, 1, t200,
		1503)!
	if _ := f3.push(r_reg_ts) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_timestamp
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	r_cross_dom := make_median_reading(99.0, 9900, units.unit_celsius(), .good, 10, 1,
		clock.monotonic_now(), 1503)!
	if _ := f3.push(r_cross_dom) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_timestamp
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f3, snap)

	m3_after := f3.median()!
	assert m3_after.value.value() == 26.5 && m3_after.raw_value == 2650
		&& m3_after.timestamp.nanos() == 300 && m3_after.observed_at.unix_seconds() == 1502

	// MedianFilter5 with .propagate_worst_quality: even when median sample itself is .good,
	// presence of a single .degraded_expired_calibration or .stale or .saturated sample in
	// window prevents labeling aggregate .good.
	mut f5 := new_median_filter5(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  1
		quality_policy:       .propagate_worst_quality
	})!
	f5.push(make_median_reading(10.0, 1000, units.unit_celsius(), .good, 10, 1, t100,
		1000)!)!
	f5.push(make_median_reading(20.0, 2000, units.unit_celsius(), .good, 10, 1, t200,
		1001)!)!
	f5.push(make_median_reading(30.0, 3000, units.unit_celsius(), .good, 10, 1, t300,
		1002)!)!
	f5.push(make_median_reading(125.0, 50000, units.unit_celsius(), .saturated, 10, 1,
		t400, 1003)!)!
	f5.push(make_median_reading(15.0, 1500, units.unit_celsius(), .good, 10, 1, t400,
		1004)!)!
	m5 := f5.median()!
	assert m5.value.value() == 20.0
	assert m5.quality == .saturated

	// Push a .stale sample (evicting oldest .good): worst becomes .stale
	f5.push(make_median_reading(22.0, 2200, units.unit_celsius(), .stale, 10, 1, t400,
		1005)!)!
	assert f5.median()!.quality == .stale

	// Push an expired sample: worst becomes .degraded_expired_calibration (beats .stale!)
	f5.push(make_median_reading(24.0, 2400, units.unit_celsius(), .degraded_expired_calibration,
		10, 1, t400, 1006)!)!
	assert f5.median()!.quality == .degraded_expired_calibration

	// Raw uncalibrated filter (calibration_version == 0, unit_scalar)
	mut f_raw := new_median_filter3(MedianFilterConfig{
		unit:                 units.unit_scalar()
		source_peripheral_id: 10
		calibration_version:  0
		quality_policy:       .propagate_worst_quality
	})!
	raw_snap := f_raw
	// Contradictory .good and .degraded_expired_calibration with calibration_version == 0 rejected
	if _ := f_raw.push(make_median_reading(100.0, 100, units.unit_scalar(), .good, 10,
		0, t100, 1000)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f_raw, raw_snap)
	if _ := f_raw.push(make_median_reading(100.0, 100, units.unit_scalar(), .degraded_expired_calibration,
		10, 0, t100, 1000)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	assert_filter3_state_eq(f_raw, raw_snap)
	f_raw.push(make_median_reading(100.0, 100, units.unit_scalar(), .degraded_uncalibrated,
		10, 0, t100, 1000)!)!
	f_raw.push(make_median_reading(500.0, 500, units.unit_scalar(), .saturated, 10, 0, t200,
		1001)!)!
	f_raw.push(make_median_reading(200.0, 200, units.unit_scalar(), .stale, 10, 0, t300,
		1002)!)!
	m_raw := f_raw.median()!
	assert m_raw.value.value() == 200.0
	// Stale overrides saturated and degraded_uncalibrated (matching Driver.read)
	assert m_raw.quality == .stale
	// Pushing fresh .degraded_uncalibrated evicts .degraded_uncalibrated, then .saturated, then .stale -> back to .degraded_uncalibrated
	f_raw.push(make_median_reading(150.0, 150, units.unit_scalar(), .degraded_uncalibrated,
		10, 0, t300, 1003)!)!
	assert f_raw.median()!.quality == .stale
	f_raw.push(make_median_reading(160.0, 160, units.unit_scalar(), .degraded_uncalibrated,
		10, 0, t400, 1004)!)!
	assert f_raw.median()!.quality == .stale
	f_raw.push(make_median_reading(170.0, 170, units.unit_scalar(), .degraded_uncalibrated,
		10, 0, t400, 1005)!)!
	assert f_raw.median()!.quality == .degraded_uncalibrated

	// MedianFilter7 and MedianFilter9 smoke + spike rejection
	mut f7 := new_median_filter7(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 20
		calibration_version:  3
		quality_policy:       .require_all_good
	})!
	mut f9 := new_median_filter9(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 20
		calibration_version:  3
		quality_policy:       .require_all_good
	})!
	vals9 := [25.0, 999.0, 24.5, -500.0, 25.2, 25.1, 888.0, 24.9, 25.3]
	defer {
		unsafe { vals9.free() }
	}
	for i in 0 .. 9 {
		mc.advance(1 * time.nanosecond)!
		ti := mc.monotonic_now()!
		r := make_median_reading(vals9[i], i64(i * 100), units.unit_celsius(), .good,
			20, 3, ti, 2000 + i64(i))!
		if i < 7 {
			f7.push(r)!
		}
		f9.push(r)!
	}
	assert f7.is_ready() && f7.comparison_count() == 13
	assert f7.median()!.value.value() == 25.1
	assert f9.is_ready() && f9.comparison_count() == 19
	assert f9.median()!.value.value() == 25.1
	f7.reset()
	f9.reset()
	assert !f7.is_ready() && f7.len() == 0 && !f9.is_ready() && f9.len() == 0
}

fn test_driver_read_to_median_filter_end_to_end() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	pfns := [board.PinFunction.adc_in]
	defer {
		unsafe { pfns.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: pfns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	ppins := [u32(1)]
	defer {
		unsafe { ppins.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           10
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      ppins
			max_clock_hz: 1_000_000
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	caps := [
		board.Capability{
			kind:  .adc
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	mut b := board.new_board(board.BoardConfig{
		id:           'med-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})!
	defer {
		b.destroy()
	}
	mut h := hal.new_hal(&b, hal.HalConfig{
		max_pins:        4
		max_peripherals: 2
		max_generation:  8
	})!
	defer {
		h.destroy()
	}
	claim := h.claim_peripheral(10, .adc_unit)!
	dcaps := [board.CapabilityKind.adc]
	defer {
		unsafe { dcaps.free() }
	}
	mut info := new_device_info(DeviceInfoConfig{
		vendor_id:     1
		product_id:    2
		revision:      1
		serial:        'SN-MED'
		peripheral_id: 10
		unit:          units.unit_celsius()
		capabilities:  dcaps
	})!
	defer {
		info.destroy()
	}
	wall := clock.new_timestamp(1500, 0, 0, .utc_z, 0, .system_utc)!
	mut mc := clock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	mut st := MedianE2eState{
		raw_value: 2500
		quality:   .valid
		ts:        mc.monotonic_now()!
	}
	mut drv := new_driver(mut h, claim, DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .allow_expired_degraded
		read_fn:       median_e2e_read_cb
		user_data:     voidptr(&st)
	})!
	defer {
		drv.destroy()
	}
	cal := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   clock.new_timestamp(1000, 0, 0, .utc_z, 0, .system_utc)!
		valid_until: clock.new_timestamp(2000, 0, 0, .utc_z, 0, .system_utc)!
	})!
	drv.set_calibration(cal)!
	drv.open()!

	mut mf := new_median_filter3(MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  1
		quality_policy:       .propagate_worst_quality
	})!
	bg := bctx.background()
	raws := [i64(2480), 9999, 2520]
	defer {
		unsafe { raws.free() }
	}
	for rv in raws {
		mc.advance(100 * time.nanosecond)!
		st.ts = mc.monotonic_now()!
		st.raw_value = rv
		mf.push(drv.read(&bg, wall)!)!
	}
	med := mf.median()!
	assert math.abs(med.value.value() - 25.20) < 1e-9
	assert med.raw_value == 2520
	assert med.quality == .good
	assert med.timestamp.nanos() == 1300

	// Next reading with expired civil timestamp degrades aggregate quality
	mc.advance(100 * time.nanosecond)!
	st.ts = mc.monotonic_now()!
	st.raw_value = 2500
	expired_wall := clock.new_timestamp(2500, 0, 0, .utc_z, 0, .system_utc)!
	mf.push(drv.read(&bg, expired_wall)!)!
	med_exp := mf.median()!
	assert math.abs(med_exp.value.value() - 25.20) < 1e-9
	assert med_exp.quality == .degraded_expired_calibration
	assert med_exp.timestamp.nanos() == 1400
}
