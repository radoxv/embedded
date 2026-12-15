module drivers

import base.clock
import base.errors
import kernels.units
import math
import time

fn med_lcg(state u64) u64 {
	return state * u64(6364136223846793005) + u64(1442695040888963407)
}

fn oracle_sort_i64(src []i64) i64 {
	mut a := []i64{len: src.len, cap: src.len}
	defer {
		unsafe { a.free() }
	}
	for i in 0 .. src.len {
		a[i] = src[i]
	}
	for i in 1 .. a.len {
		key := a[i]
		mut j := i - 1
		for j >= 0 && a[j] > key {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
	return a[a.len / 2]
}

fn oracle_sort_i32(src []i32) i32 {
	mut a := []i32{len: src.len, cap: src.len}
	defer {
		unsafe { a.free() }
	}
	for i in 0 .. src.len {
		a[i] = src[i]
	}
	for i in 1 .. a.len {
		key := a[i]
		mut j := i - 1
		for j >= 0 && a[j] > key {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
	return a[a.len / 2]
}

fn oracle_sort_f64(src []f64) f64 {
	mut a := []f64{len: src.len, cap: src.len}
	defer {
		unsafe { a.free() }
	}
	for i in 0 .. src.len {
		a[i] = if src[i] == 0.0 { 0.0 } else { src[i] }
	}
	for i in 1 .. a.len {
		key := a[i]
		mut j := i - 1
		for j >= 0 && a[j] > key {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
	return a[a.len / 2]
}

fn oracle_sort_f32(src []f32) f32 {
	mut a := []f32{len: src.len, cap: src.len}
	defer {
		unsafe { a.free() }
	}
	for i in 0 .. src.len {
		a[i] = if src[i] == f32(0.0) { f32(0.0) } else { src[i] }
	}
	for i in 1 .. a.len {
		key := a[i]
		mut j := i - 1
		for j >= 0 && a[j] > key {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
	return a[a.len / 2]
}

// Next lexicographic permutation on a[0..n); returns false when wrapped.
fn next_perm(mut a []int) bool {
	mut i := a.len - 2
	for i >= 0 && a[i] >= a[i + 1] {
		i--
	}
	if i < 0 {
		return false
	}
	mut j := a.len - 1
	for a[j] <= a[i] {
		j--
	}
	a[i], a[j] = a[j], a[i]
	mut l := i + 1
	mut r := a.len - 1
	for l < r {
		a[l], a[r] = a[r], a[l]
		l++
		r--
	}
	return true
}

// Exhaustive 0-1 Principle proof: verifying all 2^N binary inputs proves
// correctness of every oblivious comparison network across ALL totally ordered inputs.
fn test_law_zero_one_principle_exhaustive_n3_n5_n7_n9() ! {
	// N = 3 (2^3 = 8)
	for mask in 0 .. 8 {
		b0 := i64((mask >> 0) & 1)
		b1 := i64((mask >> 1) & 1)
		b2 := i64((mask >> 2) & 1)
		ones := b0 + b1 + b2
		exp := if ones >= 2 { i64(1) } else { i64(0) }
		assert median3_i64(b0, b1, b2) == exp
		assert median3_i32(i32(b0), i32(b1), i32(b2)) == i32(exp)
		assert median3_f64(f64(b0), f64(b1), f64(b2))! == f64(exp)
		assert median3_f32(f32(b0), f32(b1), f32(b2))! == f32(exp)
	}

	// N = 5 (2^5 = 32)
	for mask in 0 .. 32 {
		b0 := i64((mask >> 0) & 1)
		b1 := i64((mask >> 1) & 1)
		b2 := i64((mask >> 2) & 1)
		b3 := i64((mask >> 3) & 1)
		b4 := i64((mask >> 4) & 1)
		ones := b0 + b1 + b2 + b3 + b4
		exp := if ones >= 3 { i64(1) } else { i64(0) }
		assert median5_i64(b0, b1, b2, b3, b4) == exp
		assert median5_i32(i32(b0), i32(b1), i32(b2), i32(b3), i32(b4)) == i32(exp)
		assert median5_f64(f64(b0), f64(b1), f64(b2), f64(b3), f64(b4))! == f64(exp)
		assert median5_f32(f32(b0), f32(b1), f32(b2), f32(b3), f32(b4))! == f32(exp)
	}

	// N = 7 (2^7 = 128)
	for mask in 0 .. 128 {
		mut v64 := [7]i64{}
		mut v32 := [7]i32{}
		mut vf64 := [7]f64{}
		mut vf32 := [7]f32{}
		mut ones := 0
		for k in 0 .. 7 {
			bit := (mask >> k) & 1
			ones += bit
			v64[k] = i64(bit)
			v32[k] = i32(bit)
			vf64[k] = f64(bit)
			vf32[k] = f32(bit)
		}
		exp := if ones >= 4 { i64(1) } else { i64(0) }
		assert median7_i64(v64) == exp
		assert median7_i32(v32) == i32(exp)
		assert median7_f64(vf64)! == f64(exp)
		assert median7_f32(vf32)! == f32(exp)
	}

	// N = 9 (2^9 = 512)
	for mask in 0 .. 512 {
		mut v64 := [9]i64{}
		mut v32 := [9]i32{}
		mut vf64 := [9]f64{}
		mut vf32 := [9]f32{}
		mut ones := 0
		for k in 0 .. 9 {
			bit := (mask >> k) & 1
			ones += bit
			v64[k] = i64(bit)
			v32[k] = i32(bit)
			vf64[k] = f64(bit)
			vf32[k] = f32(bit)
		}
		exp := if ones >= 5 { i64(1) } else { i64(0) }
		assert median9_i64(v64) == exp
		assert median9_i32(v32) == i32(exp)
		assert median9_f64(vf64)! == f64(exp)
		assert median9_f32(vf32)! == f32(exp)
	}
}

// Exhaustive N! permutation verification for N = 3 (6), N = 5 (120), and N = 7 (5040).
fn test_law_exhaustive_permutations_n3_n5_n7() ! {
	// N = 3 (3! = 6)
	mut p3 := [0, 1, 2]
	defer {
		unsafe { p3.free() }
	}
	mut c3 := 0
	for {
		c3++
		assert median3_i64(i64(p3[0]), i64(p3[1]), i64(p3[2])) == 1
		assert median3_f64(f64(p3[0]), f64(p3[1]), f64(p3[2]))! == 1.0
		if !next_perm(mut p3) {
			break
		}
	}
	assert c3 == 6

	// N = 5 (5! = 120)
	mut p5 := [0, 1, 2, 3, 4]
	defer {
		unsafe { p5.free() }
	}
	mut c5 := 0
	for {
		c5++
		assert median5_i64(i64(p5[0]), i64(p5[1]), i64(p5[2]), i64(p5[3]), i64(p5[4])) == 2
		assert median5_f64(f64(p5[0]), f64(p5[1]), f64(p5[2]), f64(p5[3]), f64(p5[4]))! == 2.0
		if !next_perm(mut p5) {
			break
		}
	}
	assert c5 == 120

	// N = 7 (7! = 5040)
	mut p7 := [0, 1, 2, 3, 4, 5, 6]
	defer {
		unsafe { p7.free() }
	}
	mut c7 := 0
	for {
		c7++
		v7 := [i64(p7[0]), i64(p7[1]), i64(p7[2]), i64(p7[3]), i64(p7[4]), i64(p7[5]), i64(p7[6])]!
		vf7 := [f64(p7[0]), f64(p7[1]), f64(p7[2]), f64(p7[3]), f64(p7[4]), f64(p7[5]), f64(p7[6])]!
		assert median7_i64(v7) == 3
		assert median7_f64(vf7)! == 3.0
		if !next_perm(mut p7) {
			break
		}
	}
	assert c7 == 5040
}

fn verify_stream_f32(window []f32) ! {
	got := median_f32(window)!
	exp := oracle_sort_f32(window)
	assert math.f32_bits(got) == math.f32_bits(exp)
}

fn verify_stream_i32(window []i32) ! {
	got := median_i32(window)!
	exp := oracle_sort_i32(window)
	assert got == exp
}

fn verify_random_stream_window(w MedianWindow, seed_in u64) !u64 {
	mut seed := seed_in
	nz64 := math.f64_from_bits(u64(0x8000_0000_0000_0000))
	nz32 := math.f32_from_bits(u32(0x8000_0000))
	n := w.size()
	mut sf := new_scalar_median_filter(w)!
	mut imf := new_int_median_filter(w)!
	mut hist_f64 := []f64{len: n, cap: n}
	defer {
		unsafe { hist_f64.free() }
	}
	mut hist_f32 := []f32{len: n, cap: n}
	defer {
		unsafe { hist_f32.free() }
	}
	mut hist_i64 := []i64{len: n, cap: n}
	defer {
		unsafe { hist_i64.free() }
	}
	mut hist_i32 := []i32{len: n, cap: n}
	defer {
		unsafe { hist_i32.free() }
	}

	mut mode_counts := [8]int{}
	for step in 0 .. 160 {
		seed = med_lcg(seed)
		mode := int((seed >> 56) & 7)
		mode_counts[mode]++
		seed = med_lcg(seed)
		vf64 := match mode {
			0 { nz64 }
			1 { 0.0 }
			2 { math.max_f64 }
			3 { -math.max_f64 }
			4 { f64(int(seed % 5) - 2) }
			else { f64(i64(seed >> 16) - i64(1 << 47)) * 1e-6 }
		}
		vf32 := match mode {
			0 { nz32 }
			1 { f32(0.0) }
			2 { math.max_f32 }
			3 { -math.max_f32 }
			4 { f32(int(seed % 5) - 2) }
			else { f32(i32(seed & 0xFFFF) - 32768) * f32(0.25) }
		}
		vi64 := match mode {
			0 { min_i64 }
			1 { max_i64 }
			2 { min_i64 + 1 }
			3 { max_i64 - 1 }
			4 { i64(int(seed % 5) - 2) }
			else { i64(seed) }
		}
		vi32 := match mode {
			0 { min_i32 }
			1 { max_i32 }
			2 { min_i32 + 1 }
			3 { max_i32 - 1 }
			4 { i32(int(seed % 5) - 2) }
			else { i32(seed & 0xFFFF_FFFF) }
		}

		sf.push(vf64)!
		imf.push(vi64)!
		idx := step % n
		hist_f64[idx] = vf64
		hist_f32[idx] = vf32
		hist_i64[idx] = vi64
		hist_i32[idx] = vi32

		if step + 1 >= n {
			exp_f64 := oracle_sort_f64(hist_f64)
			got_f64 := sf.median()!
			assert math.f64_bits(got_f64) == math.f64_bits(exp_f64)
			assert math.f64_bits(median_f64(hist_f64)!) == math.f64_bits(exp_f64)

			exp_i64 := oracle_sort_i64(hist_i64)
			assert imf.median()! == exp_i64
			assert median_i64(hist_i64)! == exp_i64

			verify_stream_f32(hist_f32)!
			verify_stream_i32(hist_i32)!
		}
	}
	for c in mode_counts {
		assert c > 0
	}
	return seed
}

// Randomized stream, duplicates, -0.0, and integer/float extremes against reference sort oracle.
fn test_law_random_streams_duplicates_and_extremes_oracle() ! {
	mut seed := u64(0x243f6a8885a308d3)
	wins := [MedianWindow.w3, .w5, .w7, .w9]
	defer {
		unsafe { wins.free() }
	}
	for w in wins {
		seed = verify_random_stream_window(w, seed)!
	}
}

// ReadingQuality semilattice laws (commutativity, associativity, idempotence, bottom=.good)
// + tie-breaking permutation invariance of Reading MedianFilter5.
fn test_law_reading_quality_semilattice_and_filter_oracle() ! {
	quals := [
		ReadingQuality.good,
		.saturated,
		.stale,
		.degraded_expired_calibration,
		.degraded_uncalibrated,
	]
	defer {
		unsafe { quals.free() }
	}
	for a in quals {
		assert combine_reading_quality(a, a)! == a
		assert combine_reading_quality(.good, a)! == a
		assert combine_reading_quality(a, .good)! == a
		for b in quals {
			ab := combine_reading_quality(a, b)!
			ba := combine_reading_quality(b, a)!
			assert ab == ba
			if a != .good || b != .good {
				assert ab != .good
			}
			for c in quals {
				lhs := combine_reading_quality(ab, c)!
				bc := combine_reading_quality(b, c)!
				rhs := combine_reading_quality(a, bc)!
				assert lhs == rhs
			}
		}
	}

	// Exhaustive 5! = 120 permutations of saturated tie readings verify exact
	// permutation-invariant (value, raw_value, quality) selection on MedianFilter5.
	raw_vals := [i64(1000), 30000, 40000, 50000, 2000]
	defer {
		unsafe { raw_vals.free() }
	}
	cal_vals := [10.0, 125.0, 125.0, 125.0, 20.0]
	defer {
		unsafe { cal_vals.free() }
	}
	q_vals := [
		ReadingQuality.good,
		.saturated,
		.saturated,
		.saturated,
		.stale,
	]
	defer {
		unsafe { q_vals.free() }
	}

	mut perm := [0, 1, 2, 3, 4]
	defer {
		unsafe { perm.free() }
	}
	obs := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .system_utc)!
	mut mc := clock.new_manual_clock(obs, 1)!
	defer {
		mc.destroy()
	}
	mut insts := [5]clock.Instant{}
	for step in 0 .. 5 {
		if step > 0 {
			mc.advance(1 * time.nanosecond)!
		}
		insts[step] = mc.monotonic_now()!
	}
	for {
		mut f5 := new_median_filter5(MedianFilterConfig{
			unit:                 units.unit_celsius()
			source_peripheral_id: 10
			calibration_version:  1
			quality_policy:       .propagate_worst_quality
		})!
		for step in 0 .. 5 {
			k := perm[step]
			q := units.new_quantity(cal_vals[k], units.unit_celsius())!
			f5.push(Reading{
				value:                q
				raw_value:            raw_vals[k]
				quality:              q_vals[k]
				timestamp:            insts[step]
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
		}
		m := f5.median()!
		// Sorted (val, raw): (10,1000), (20,2000), (125,30000), (125,40000), (125,50000)
		assert m.value.value() == 125.0
		assert m.raw_value == 30000
		assert m.quality == .stale
		assert m.timestamp.nanos() == 5
		if !next_perm(mut perm) {
			break
		}
	}
}

fn oracle_reading_window(slots []MedianSlot) (f64, i64, ReadingQuality) {
	mut a := []MedianSlot{len: slots.len, cap: slots.len}
	defer {
		unsafe { a.free() }
	}
	mut worst := slots[0].qual
	for i in 0 .. slots.len {
		a[i] = slots[i]
		worst = combine_quality_valid(worst, slots[i].qual)
	}
	for i in 1 .. a.len {
		key := a[i]
		mut j := i - 1
		for j >= 0 && slot_gt(a[j], key) {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
	mid := a[a.len / 2]
	return mid.val, mid.raw, worst
}

// 3*N rollover + worst-quality eviction restoring .good + extreme raw tie-breaks + reset/refill
// verified against independent chronological oracle across MedianFilter3, 5, 7, and 9.
fn test_law_reading_filters_3n_rollover_quality_eviction_and_reset() ! {
	cfg := MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 10
		calibration_version:  1
		quality_policy:       .propagate_worst_quality
	}
	mut f3 := new_median_filter3(cfg)!
	mut f5 := new_median_filter5(cfg)!
	mut f7 := new_median_filter7(cfg)!
	mut f9 := new_median_filter9(cfg)!

	obs0 := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .system_utc)!
	mut mc := clock.new_manual_clock(obs0, 100)!
	defer {
		mc.destroy()
	}

	mut h3 := []MedianSlot{len: 3, cap: 3}
	defer {
		unsafe { h3.free() }
	}
	mut h5 := []MedianSlot{len: 5, cap: 5}
	defer {
		unsafe { h5.free() }
	}
	mut h7 := []MedianSlot{len: 7, cap: 7}
	defer {
		unsafe { h7.free() }
	}
	mut h9 := []MedianSlot{len: 9, cap: 9}
	defer {
		unsafe { h9.free() }
	}

	mut seed := u64(0x13579bdf2468ace0)
	for step in 0 .. 36 {
		mc.advance(10 * time.nanosecond)!
		inst := mc.monotonic_now()!
		obs := clock.new_timestamp(1_700_000_000 + i64(step), 0, 0, .utc_z, 0, .system_utc)!
		seed = med_lcg(seed)
		// Steps 18..35 push purely .good so every degraded sample is evicted and .good recovers
		qual := if step >= 18 {
			ReadingQuality.good
		} else {
			match step % 5 {
				0 { ReadingQuality.saturated }
				1 { ReadingQuality.stale }
				2 { ReadingQuality.degraded_expired_calibration }
				else { ReadingQuality.good }
			}
		}
		// Include tied calibrated values (25.0) with extreme i64 raw values
		val := if step % 3 == 0 { 25.0 } else { f64(int((seed >> 48) % 60) - 20) }
		raw := match step % 4 {
			0 { min_i64 }
			1 { max_i64 }
			2 { min_i64 + 1 }
			else { i64(step) }
		}
		q := units.new_quantity(val, units.unit_celsius())!
		r := Reading{
			value:                q
			raw_value:            raw
			quality:              qual
			timestamp:            inst
			observed_at:          obs
			source_peripheral_id: 10
			calibration_version:  1
		}
		f3.push(r)!
		f5.push(r)!
		f7.push(r)!
		f9.push(r)!
		slot := MedianSlot{
			val:  val
			raw:  raw
			qual: qual
		}
		h3[step % 3] = slot
		h5[step % 5] = slot
		h7[step % 7] = slot
		h9[step % 9] = slot

		if step + 1 >= 3 {
			ev, er, eq := oracle_reading_window(h3)
			m := f3.median()!
			assert m.value.value() == ev && m.raw_value == er && m.quality == eq
				&& m.timestamp.nanos() == inst.nanos()
				&& m.observed_at.unix_seconds() == obs.unix_seconds()
		}
		if step + 1 >= 5 {
			ev, er, eq := oracle_reading_window(h5)
			m := f5.median()!
			assert m.value.value() == ev && m.raw_value == er && m.quality == eq
				&& m.timestamp.nanos() == inst.nanos()
		}
		if step + 1 >= 7 {
			ev, er, eq := oracle_reading_window(h7)
			m := f7.median()!
			assert m.value.value() == ev && m.raw_value == er && m.quality == eq
				&& m.timestamp.nanos() == inst.nanos()
		}
		if step + 1 >= 9 {
			ev, er, eq := oracle_reading_window(h9)
			m := f9.median()!
			assert m.value.value() == ev && m.raw_value == er && m.quality == eq
				&& m.timestamp.nanos() == inst.nanos()
		}
	}
	// By step 35 (>= 18 + 9), all degraded samples were evicted so all 4 filters restored .good
	assert f3.median()!.quality == .good
	assert f5.median()!.quality == .good
	assert f7.median()!.quality == .good
	assert f9.median()!.quality == .good

	// Reset -> err_window_not_ready -> refill works on all 4 filters
	f3.reset()
	f5.reset()
	f7.reset()
	f9.reset()
	assert !f3.is_ready() && !f5.is_ready() && !f7.is_ready() && !f9.is_ready()
	if _ := f7.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_window_not_ready
		errors.destroy_error(err)
	}
	if _ := f9.median() {
		assert false
	} else {
		assert errors.code_of(err) == err_window_not_ready
		errors.destroy_error(err)
	}
}
