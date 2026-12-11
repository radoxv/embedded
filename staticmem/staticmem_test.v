module staticmem

import base.errors
import base.resources
import collections.slots
import memory.layout

fn test_memory_region_bounds_overflow_and_permissions() {
	// Invalid configs
	if _ := new_memory_region(MemoryRegionConfig{
		base_addr:  0x1000
		size_bytes: 0
		align:      16
		access:     .read_only
		kind:       .sram
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_memory_region(MemoryRegionConfig{
		base_addr:  0x1000
		size_bytes: 64
		align:      16
		access:     .unset
		kind:       .sram
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_memory_region(MemoryRegionConfig{
		base_addr:  0x1000
		size_bytes: 64
		align:      12
		access:     .read_only
		kind:       .sram
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_alignment_mismatch
		errors.destroy_error(err)
	}

	// max_u64 boundary: base = max_u64 - 15 (0x...FFF0), size = 15 fits (end = max_u64), size = 16 overflows.
	max_base := max_u64 - u64(15)
	if _ := new_memory_region(MemoryRegionConfig{
		base_addr:  max_base
		size_bytes: 16
		align:      16
		access:     .read_write
		kind:       .sram
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}

	top_r := new_memory_region(MemoryRegionConfig{
		base_addr:  max_base
		size_bytes: 15
		align:      16
		access:     .read_write
		kind:       .sram
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert top_r.is_valid()
	assert top_r.end_addr() == max_u64
	assert top_r.contains_range(15, 0)
	assert !top_r.contains_range(15, 1)
	assert !top_r.contains_range(max_u64, 1)

	// Permissions & alignment
	ro := new_memory_region(MemoryRegionConfig{
		base_addr:  0x2000
		size_bytes: 1024
		align:      64
		access:     .read_only
		kind:       .flash_ro
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ro.allows_read()
	assert !ro.allows_write()
	assert !ro.allows_exec()

	ro.validate_access(64, 16, .read_only, 16) or {
		errors.destroy_error(err)
		assert false
	}
	if _ := ro.validate_access(0, 16, .read_write, 16) {
		assert false
	} else {
		assert errors.code_of(err) == err_permission_denied
		errors.destroy_error(err)
	}
	if _ := ro.validate_access(4, 16, .read_only, 16) {
		assert false
	} else {
		assert errors.code_of(err) == err_alignment_mismatch
		errors.destroy_error(err)
	}
	if _ := ro.validate_access(1020, 16, .read_only, 4) {
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}

	// Touching vs overlapping
	adj := new_memory_region(MemoryRegionConfig{
		base_addr:  0x2000 + 1024
		size_bytes: 512
		align:      64
		access:     .read_write
		kind:       .sram
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert !ro.overlaps(adj)
	assert !adj.overlaps(ro)

	ovl := new_memory_region(MemoryRegionConfig{
		base_addr:  0x2000 + 512
		size_bytes: 512
		align:      64
		access:     .read_write
		kind:       .sram
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ro.overlaps(ovl)
	assert ovl.overlaps(ro)

	// Subregion
	sub := ro.subregion(128, 256, 32) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert sub.base_addr() == 0x2000 + 128
	assert sub.size_bytes() == 256
	assert sub.alignment() == 32
	assert sub.access() == .read_only
	assert sub.kind() == .flash_ro
}

fn test_memory_region_validate_layout() {
	reg := new_memory_region(MemoryRegionConfig{
		base_addr:  0x4000
		size_bytes: 16
		align:      8
		access:     .read_write
		kind:       .sram
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut ok_fields := [
		layout.FieldSpec{
			size:  4
			align: 4
		},
		layout.FieldSpec{
			size:  8
			align: 8
		},
	]
	defer {
		unsafe { ok_fields.free() }
	}
	mut lay := validate_layout(ok_fields, reg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert lay.size_bytes() == 16
	assert lay.alignment() == 8
	lay.destroy()

	// Misaligned layout (region align 8 < field align 16)
	mut align_fields := [
		layout.FieldSpec{
			size:  16
			align: 16
		},
	]
	defer {
		unsafe { align_fields.free() }
	}
	if mut bad_lay := validate_layout(align_fields, reg) {
		bad_lay.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_alignment_mismatch
		errors.destroy_error(err)
	}

	// Too-large layout
	mut big_fields := [
		layout.FieldSpec{
			size:  8
			align: 8
		},
		layout.FieldSpec{
			size:  16
			align: 8
		},
	]
	defer {
		unsafe { big_fields.free() }
	}
	if mut big_lay := validate_layout(big_fields, reg) {
		big_lay.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
}

fn test_static_buffer_budget_ops_and_destroy() {
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(128)
			hard: resources.finite_limit(128)
		}
		max_active_leases: 4
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		budget.destroy()
	}

	mut sb := new_static_buffer_with_budget(StaticBufferConfig{
		capacity:      32
		align:         16
		zero_on_clear: true
	}, mut budget) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		sb.destroy()
	}
	assert sb.is_valid()
	assert sb.cap() == 32
	assert sb.alignment() == 16
	assert sb.is_empty()

	// Budget exhaustion on second 128-byte buffer
	if mut sb2 := new_static_buffer_with_budget(StaticBufferConfig{
		capacity:      128
		align:         16
		zero_on_clear: false
	}, mut budget) {
		sb2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		errors.destroy_error(err)
	}

	mut d1 := [u8(`a`), `b`, `c`, `d`]
	defer {
		unsafe { d1.free() }
	}
	n1 := sb.append(d1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert n1 == 4
	assert sb.len() == 4
	assert sb.remaining() == 28

	// write_at overwrite and extend
	mut d2 := [u8(`X`), `Y`, `Z`]
	defer {
		unsafe { d2.free() }
	}
	n2 := sb.write_at(2, d2) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert n2 == 3
	assert sb.len() == 5

	mut out := []u8{len: 5, cap: 5}
	defer {
		unsafe { out.free() }
	}
	rn := sb.read_at(0, mut out) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert rn == 5
	assert out[0] == `a` && out[1] == `b` && out[2] == `X` && out[3] == `Y` && out[4] == `Z`

	// write_at past len() fails (no uninitialized holes)
	if _ := sb.write_at(6, d2) {
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}

	// copy_into with forbid_overlap on non-overlapping dst succeeds
	mut dst := []u8{len: 8, cap: 8}
	defer {
		unsafe { dst.free() }
	}
	cn := sb.copy_into(mut dst, .forbid_overlap) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert cn == 5

	// clear() resets len and zeroizes
	sb.clear()
	assert sb.is_empty()
	assert sb.len() == 0

	// Idempotent destroy
	sb.destroy()
	assert !sb.is_valid()
	sb.destroy()
	if _ := sb.append(d1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_borrowed_buffer_zero_alloc_and_zeroize() {
	mut empty := []u8{}
	defer {
		unsafe { empty.free() }
	}
	if _ := new_borrowed_buffer(mut empty) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut backing := []u8{len: 6, cap: 6}
	defer {
		unsafe { backing.free() }
	}
	mut bb := new_borrowed_buffer(mut backing) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert bb.is_valid()
	assert bb.cap() == 6
	assert bb.remaining() == 6

	mut msg := [u8(`h`), `i`, `!`]
	defer {
		unsafe { msg.free() }
	}
	_ = bb.append(msg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert bb.len() == 3

	mut too_big := [u8(1), 2, 3, 4]
	defer {
		unsafe { too_big.free() }
	}
	if _ := bb.append(too_big) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_full
		errors.destroy_error(err)
	}
	assert bb.len() == 3

	mut rbuf := []u8{len: 3, cap: 3}
	defer {
		unsafe { rbuf.free() }
	}
	_ = bb.read_at(0, mut rbuf) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert rbuf[0] == `h` && rbuf[1] == `i` && rbuf[2] == `!`

	bb.clear(true)
	assert bb.len() == 0
	for b in backing {
		assert b == 0
	}
}

fn test_fixed_pool_retirement_stale_and_cross_pool() {
	// Capacity=1, max_generation=1, .retire_slot
	mut p1 := new_fixed_pool[u64](FixedPoolConfig{
		capacity:        1
		max_generation:  1
		wrap_policy:     .retire_slot
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		p1.destroy()
	}

	h1 := p1.acquire(42) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert p1.len() == 1
	assert p1.available() == 0
	assert p1.retired() == 0
	assert p1.is_full()

	v := p1.release(h1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert v == 42
	assert p1.len() == 0
	assert p1.available() == 0
	assert p1.retired() == 1
	assert p1.is_full()

	// Next acquire fails with err_pool_exhausted
	if _ := p1.acquire(99) {
		assert false
	} else {
		assert errors.code_of(err) == err_pool_exhausted
		errors.destroy_error(err)
	}

	// Stale handle rejected
	if _ := p1.get(h1) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}

	// Cross-pool handle rejected
	mut p2 := new_fixed_pool[u64](FixedPoolConfig{
		capacity:        2
		max_generation:  4
		wrap_policy:     .retire_slot
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		p2.destroy()
	}
	h2 := p2.acquire(77) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := p1.get(h2) {
		assert false
	} else {
		assert errors.code_of(err) == err_pool_mismatch
		errors.destroy_error(err)
	}

	// Zero-value handle rejected
	if _ := p2.get(slots.Handle{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_handle
		errors.destroy_error(err)
	}

	// Idempotent destroy
	p1.destroy()
	assert !p1.is_valid()
	p1.destroy()
}
