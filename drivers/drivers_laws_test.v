module drivers

import base.clock
import kernels.units
import math

fn lcg_next(state u64) u64 {
	return state * u64(6364136223846793005) + u64(1442695040888963407)
}

fn oracle_apply(raw i64, scale f64, offset f64, min_v f64, max_v f64, now_sec i64, now_ns int, issued_sec i64, issued_ns int, until_sec i64, until_ns int) (f64, ReadingQuality) {
	mut val := f64(raw) * scale + offset
	expired := (now_sec < issued_sec || (now_sec == issued_sec && now_ns < issued_ns))
		|| (now_sec > until_sec || (now_sec == until_sec && now_ns > until_ns))
	mut sat := false
	if val < min_v {
		val = min_v
		sat = true
	} else if val > max_v {
		val = max_v
		sat = true
	}
	qual := if expired {
		ReadingQuality.degraded_expired_calibration
	} else if sat {
		ReadingQuality.saturated
	} else {
		ReadingQuality.good
	}
	return val, qual
}

fn test_law_calibration_affine_and_timestamp_oracle() ! {
	mut seed := u64(0x9e3779b97f4a7c15)
	issued_sec := i64(1_700_000_000)
	issued_ns := 500_000
	until_sec := i64(1_700_001_000)
	until_ns := 500_000
	issued := clock.new_timestamp(issued_sec, issued_ns, 0, .utc_z, 0, .system_utc)!
	until := clock.new_timestamp(until_sec, until_ns, 0, .utc_z, 0, .system_utc)!

	cal := new_calibration(CalibrationConfig{
		version:     7
		unit:        units.unit_celsius()
		scale:       0.025
		offset:      -10.5
		min_valid:   -20.0
		max_valid:   80.0
		issued_at:   issued
		valid_until: until
	})!

	for _ in 0 .. 128 {
		seed = lcg_next(seed)
		raw := i64(seed % 10_000) - 3_000
		seed = lcg_next(seed)
		t_choice := int(seed % 5)
		delta_ns := int(seed % 3) - 1
		now_sec, now_ns := match t_choice {
			0 { issued_sec, issued_ns - 1 }
			1 { issued_sec, issued_ns }
			2 { until_sec, until_ns }
			3 { until_sec, until_ns + 1 }
			else { issued_sec + 500, issued_ns + delta_ns }
		}
		now := clock.new_timestamp(now_sec, now_ns, 0, .utc_z, 0, .system_utc)!
		q, qual := cal.apply(raw, now)!
		exp_v, exp_q := oracle_apply(raw, 0.025, -10.5, -20.0, 80.0, now_sec, now_ns,
			issued_sec, issued_ns, until_sec, until_ns)
		assert qual == exp_q
		assert math.abs(q.value() - exp_v) < 1e-12
	}
}
