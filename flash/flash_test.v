module flash

import base.errors
import codec
import storage.pages

fn make_cfg(policy ProgramPolicy, wear_limit WearLimitPolicy, max_cycles u64) FlashConfig {
	return FlashConfig{
		geometry:          FlashGeometry{
			page_size:        64
			sector_size:      256
			sector_count:     4
			write_align:      4
			erased_byte:      0xff
			max_erase_cycles: max_cycles
		}
		program_policy:    policy
		durability:        pages.DurabilityMode.memory_only
		wear_source:       .measured_exact
		wear_limit_policy: wear_limit
	}
}

fn fill_bytes(n int, val u8) []u8 {
	return []u8{len: n, cap: n, init: val}
}

fn test_flash_init_info_partitions_and_destroy() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'cfg'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'ro'
			start_sector: 2
			sector_count: 1
			access:       .read_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           3
			name:         'log'
			start_sector: 3
			sector_count: 1
			access:       .append_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	assert fl.is_valid()
	assert !fl.is_closed()

	inf := fl.info()
	assert inf.total_bytes == 1024
	assert inf.pages_per_sector == 4
	assert inf.total_pages == 16
	assert inf.partition_count == 3
	assert !inf.atomic_write_guaranteed

	pv0 := fl.partition_at(0) or { return error('missing partition 0') }
	assert pv0.id == 1
	assert pv0.page_count == 8
	assert pv0.size_bytes == 512
	assert !pv0.atomic_write_guaranteed

	pv_missing := fl.partition_at(9)
	assert pv_missing == none

	pv2 := fl.find_partition(2) or { return error('missing partition 2') }
	assert pv2.name == 'ro'
	assert fl.find_partition(999) == none

	fl.close()!
	assert fl.is_closed()
	fl.destroy()
	fl.destroy() // idempotent
	assert !fl.is_valid()
}

fn test_flash_invalid_configs_and_overflow() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'p1'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}

	// Non-memory durability rejected
	mut bad_dur := make_cfg(.strict_erased_only, .fail_on_worn_out, 10)
	bad_dur = FlashConfig{
		...bad_dur
		durability: .fsync_full
	}
	if mut d := new_flash_memory(bad_dur, parts) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Non-measured_exact wear_source rejected
	mut bad_wear := make_cfg(.strict_erased_only, .fail_on_worn_out, 10)
	bad_wear = FlashConfig{
		...bad_wear
		wear_source: .unknown
	}
	if mut d := new_flash_memory(bad_wear, parts) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// .unset WearLimitPolicy rejected
	if mut d := new_flash_memory(make_cfg(.strict_erased_only, .unset, 10), parts) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// nor_bit_clear_only with erased_byte != 0xff rejected
	bad_erased := FlashConfig{
		geometry:          FlashGeometry{
			page_size:        64
			sector_size:      256
			sector_count:     2
			write_align:      4
			erased_byte:      0x00
			max_erase_cycles: 5
		}
		program_policy:    .nor_bit_clear_only
		durability:        pages.DurabilityMode.memory_only
		wear_source:       .measured_exact
		wear_limit_policy: .fail_on_worn_out
	}
	if mut d := new_flash_memory(bad_erased, parts) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Geometry overflow rejected
	overflow_cfg := FlashConfig{
		geometry:          FlashGeometry{
			page_size:        64
			sector_size:      0x8000_0000
			sector_count:     0xffff_ffff
			write_align:      4
			erased_byte:      0xff
			max_erase_cycles: 5
		}
		program_policy:    .strict_erased_only
		durability:        pages.DurabilityMode.memory_only
		wear_source:       .measured_exact
		wear_limit_policy: .fail_on_worn_out
	}
	if mut d := new_flash_memory(overflow_cfg, parts) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}

	// Overlapping partitions rejected
	overlap_parts := [
		PartitionSpec{
			id:           1
			name:         'a'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'b'
			start_sector: 1
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { overlap_parts.free() }
	}
	if mut d := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10),
		overlap_parts)
	{
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_partition_overlap
		errors.destroy_error(err)
	}
}

fn test_flash_strict_erased_and_program_aligned() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	p0 := fill_bytes(64, 0xaa)
	defer {
		unsafe { p0.free() }
	}
	p1 := fill_bytes(64, 0x55)
	defer {
		unsafe { p1.free() }
	}
	fl.program_page(1, 0, p0)!

	// Re-programming dirty page under strict_erased_only must fail and preserve page
	if _ := fl.program_page(1, 0, p1) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_erased
		errors.destroy_error(err)
	}
	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	_ = fl.read_into(1, 0, mut got)!
	assert got == p0

	// Aligned sub-page write on erased page 1
	sub := fill_bytes(8, 0x33)
	defer {
		unsafe { sub.free() }
	}
	fl.program_aligned(1, 64 + 8, sub)!
	mut pg1 := fl.read_page(1, 1)!
	defer {
		pg1.destroy()
	}
	view := pg1.data_view()
	for i in 0 .. 8 {
		assert view[8 + i] == 0x33
	}
	assert view[0] == 0xff

	// Misaligned offset rejected
	if _ := fl.program_aligned(1, 128 + 2, sub) {
		assert false
	} else {
		assert errors.code_of(err) == err_alignment_mismatch
		errors.destroy_error(err)
	}
}

fn test_flash_nor_bit_clear_last_byte_atomicity() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.nor_bit_clear_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	first := fill_bytes(64, 0xf0)
	defer {
		unsafe { first.free() }
	}
	fl.program_page(1, 0, first)!

	// 0xf0 -> 0xe0 clears bit 4 (1->0) and is allowed
	second := fill_bytes(64, 0xe0)
	defer {
		unsafe { second.free() }
	}
	fl.program_page(1, 0, second)!

	// Legal 1->0 bit-clear at byte 0 paired with illegal 0->1 at LAST byte must fail
	// atomically preserving the entire page (including byte 0).
	mut bad := fill_bytes(64, 0xe0)
	defer {
		unsafe { bad.free() }
	}
	bad[0] = 0xc0
	bad[63] = 0xe1
	if _ := fl.program_page(1, 0, bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_erased
		errors.destroy_error(err)
	}
	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	_ = fl.read_into(1, 0, mut got)!
	assert got == second
}

fn test_flash_permissions_and_wear_policies() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'ro'
			start_sector: 0
			sector_count: 1
			access:       .read_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'app'
			start_sector: 1
			sector_count: 1
			access:       .append_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           3
			name:         'rw'
			start_sector: 2
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}

	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 2), parts)!
	defer {
		fl.destroy()
	}
	buf := fill_bytes(64, 0x11)
	defer {
		unsafe { buf.free() }
	}

	if _ := fl.program_page(1, 0, buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_permission_denied
		errors.destroy_error(err)
	}
	if _ := fl.erase_sector(2, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_permission_denied
		errors.destroy_error(err)
	}
	if _ := fl.program_page(2, 1, buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_permission_denied
		errors.destroy_error(err)
	}
	fl.program_page(2, 0, buf)!
	fl.program_page(2, 1, buf)!

	fl.erase_sector(3, 0)!
	fl.erase_sector(3, 0)!
	assert fl.sector_erases(2)! == 2
	if _ := fl.erase_sector(3, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_worn_out
		errors.destroy_error(err)
	}
	ws := fl.wear_stats()
	assert ws.total_erases == 2
	assert ws.worn_out_sectors == 1

	// .warn_only allows erasing past max_erase_cycles
	mut fl_warn := new_flash_memory(make_cfg(.strict_erased_only, .warn_only, 1), parts)!
	defer {
		fl_warn.destroy()
	}
	fl_warn.erase_sector(3, 0)!
	fl_warn.erase_sector(3, 0)!
	assert fl_warn.wear_stats().total_erases == 2
	assert fl_warn.wear_stats().worn_out_sectors == 1
}

fn test_flash_crc_bitflip_and_fault_injection() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	// disk_full fault rejected
	if _ := fl.set_fault(pages.FaultSpec{
		kind:     .disk_full
		lifetime: .one_shot
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// torn_write verifies prefix & suffix and read_page fails err_corrupt_page
	pat := fill_bytes(64, 0x42)
	defer {
		unsafe { pat.free() }
	}
	fl.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 16
	})!
	if _ := fl.program_page(1, 0, pat) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	mut raw := fill_bytes(64, 0)
	defer {
		unsafe { raw.free() }
	}
	_ = fl.raw_page_bytes_into(1, 0, mut raw)!
	for i in 0 .. 16 {
		assert raw[i] == 0x42
	}
	for i in 16 .. 64 {
		assert raw[i] == 0xff
	}
	if mut bad := fl.read_page(1, 0) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}

	// Erase, program cleanly, inject raw bitflip, verify read_into does not mutate dst
	fl.erase_sector(1, 0)!
	fl.program_page(1, 0, pat)!
	fl.inject_raw_bitflip(5, 0x01)!
	mut dst := fill_bytes(64, 0x77)
	defer {
		unsafe { dst.free() }
	}
	if _ := fl.read_into(1, 0, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}
	for b in dst {
		assert b == 0x77
	}

	// io_sync_error
	fl.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := fl.sync() {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	fl.sync()!
}

fn test_flash_program_aligned_corrupt_page_refused() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.nor_bit_clear_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	p0 := fill_bytes(64, 0xf0)
	defer {
		unsafe { p0.free() }
	}
	fl.program_page(1, 0, p0)!
	fl.inject_raw_bitflip(0, 0x01)!

	sub := fill_bytes(8, 0xe0)
	defer {
		unsafe { sub.free() }
	}
	if _ := fl.program_aligned(1, 32, sub) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}

	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	if _ := fl.read_into(1, 0, mut got) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}
}

fn test_flash_strict_erased_disjoint_and_overlapping_program_aligned() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	sub_a := fill_bytes(8, 0x11)
	defer {
		unsafe { sub_a.free() }
	}
	sub_b := fill_bytes(8, 0x22)
	defer {
		unsafe { sub_b.free() }
	}
	sub_c := fill_bytes(8, 0x33)
	defer {
		unsafe { sub_c.free() }
	}

	fl.program_aligned(1, 0, sub_a)!
	fl.program_aligned(1, 8, sub_b)!

	if _ := fl.program_aligned(1, 4, sub_c) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_erased
		errors.destroy_error(err)
	}

	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	_ = fl.read_into(1, 0, mut got)!
	for i in 0 .. 8 {
		assert got[i] == 0x11
	}
	for i in 8 .. 16 {
		assert got[i] == 0x22
	}
	for i in 16 .. 64 {
		assert got[i] == 0xff
	}
}

fn test_flash_append_only_torn_write_advances_page() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 1
			access:       .append_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	p0 := fill_bytes(64, 0xaa)
	defer {
		unsafe { p0.free() }
	}
	p1 := fill_bytes(64, 0x55)
	defer {
		unsafe { p1.free() }
	}

	fl.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 16
	})!
	if _ := fl.program_page(1, 0, p0) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}

	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	if _ := fl.read_into(1, 0, mut got) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}

	fl.program_page(1, 1, p1)!
	_ = fl.read_into(1, 1, mut got)!
	assert got == p1
}

fn test_flash_program_aligned_torn_write_prefix_suffix_and_crc_invalid() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 5), parts)!
	defer {
		fl.destroy()
	}
	sub := fill_bytes(16, 0x3c)
	defer {
		unsafe { sub.free() }
	}
	fl.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 8
	})!
	if _ := fl.program_aligned(1, 16, sub) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	mut raw := fill_bytes(64, 0)
	defer {
		unsafe { raw.free() }
	}
	_ = fl.raw_page_bytes_into(1, 0, mut raw)!
	for i in 0 .. 16 {
		assert raw[i] == 0xff
	}
	for i in 16 .. 24 {
		assert raw[i] == 0x3c
	}
	for i in 24 .. 64 {
		assert raw[i] == 0xff
	}
	mut dst := fill_bytes(64, 0x99)
	defer {
		unsafe { dst.free() }
	}
	if _ := fl.read_into(1, 0, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_page
		errors.destroy_error(err)
	}
	for b in dst {
		assert b == 0x99
	}
}

fn test_flash_corrupt_byte_fault_offsets_lifetimes_and_dst_atomicity() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'crc_rw'
			start_sector: 0
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'nocrc_rw'
			start_sector: 1
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.none_checksum
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl.destroy()
	}

	page_sz := 64
	mut pat := []u8{len: page_sz}
	for i in 0 .. page_sz {
		pat[i] = u8((i * 7 + 0x13) & 0xff)
	}
	defer {
		unsafe { pat.free() }
	}
	fl.program_page(1, 0, pat)!
	fl.program_page(2, 0, pat)!

	mut dst := fill_bytes(page_sz, 0x6c)
	defer {
		unsafe { dst.free() }
	}
	mut raw := fill_bytes(page_sz, 0)
	defer {
		unsafe { raw.free() }
	}

	// 1. One-shot corrupt_byte across first (0), mid (page_sz/2), and last (page_sz-1) offsets:
	//    returns err_corrupt_page, leaves dst untouched, does not mutate underlying flash data,
	//    and clears automatically so the subsequent read succeeds cleanly.
	offsets := [0, page_sz / 2, page_sz - 1]
	defer {
		unsafe { offsets.free() }
	}
	for off in offsets {
		for i in 0 .. page_sz {
			dst[i] = 0x6c
		}
		fl.set_fault(pages.FaultSpec{
			kind:           .corrupt_byte
			lifetime:       .one_shot
			after_ops:      1
			corrupt_offset: off
			corrupt_mask:   0x81
		})!
		if _ := fl.read_into(1, 0, mut dst) {
			assert false, 'one-shot corrupt_byte must fail CRC verification'
		} else {
			assert errors.code_of(err) == err_corrupt_page
			errors.destroy_error(err)
		}
		for b in dst {
			assert b == 0x6c
		}
		// Underlying flash bytes remain intact; second read succeeds without fault.
		_ = fl.raw_page_bytes_into(1, 0, mut raw)!
		assert raw == pat
		n := fl.read_into(1, 0, mut dst)!
		assert n == page_sz
		assert dst == pat
	}

	// 2. Sticky (persistent) corrupt_byte with after_ops=2: first read succeeds, subsequent
	//    reads repeatedly fail with err_corrupt_page preserving dst until clear_fault().
	mut fl2 := new_flash_memory(make_cfg(.strict_erased_only, .fail_on_worn_out, 10), parts)!
	defer {
		fl2.destroy()
	}
	fl2.program_page(1, 0, pat)!
	fl2.program_page(2, 0, pat)!
	fl2.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      2
		corrupt_offset: page_sz / 2
		corrupt_mask:   0x55
	})!
	// 1st read (< after_ops): succeeds.
	assert fl2.read_into(1, 0, mut dst)! == page_sz
	assert dst == pat
	// 2nd and 3rd reads (>= after_ops): repeatedly fail err_corrupt_page, dst untouched.
	for _ in 0 .. 3 {
		for i in 0 .. page_sz {
			dst[i] = 0xa5
		}
		if _ := fl2.read_into(1, 0, mut dst) {
			assert false, 'persistent corrupt_byte must keep failing until cleared'
		} else {
			assert errors.code_of(err) == err_corrupt_page
			errors.destroy_error(err)
		}
		for b in dst {
			assert b == 0xa5
		}
		_ = fl2.raw_page_bytes_into(1, 0, mut raw)!
		assert raw == pat
	}
	// After clear_fault(), read_into succeeds with exact programmed data.
	fl2.clear_fault()
	assert fl2.read_into(1, 0, mut dst)! == page_sz
	assert dst == pat

	// 3. Unchecked partition (ChecksumPolicy.none_checksum): corrupt_byte flips only
	//    dst[corrupt_off] while leaving stored flash bytes untouched.
	for off in offsets {
		fl2.set_fault(pages.FaultSpec{
			kind:           .corrupt_byte
			lifetime:       .one_shot
			after_ops:      1
			corrupt_offset: off
			corrupt_mask:   0xff
		})!
		assert fl2.read_into(2, 0, mut dst)! == page_sz
		for i in 0 .. page_sz {
			expected := if i == off { pat[i] ^ u8(0xff) } else { pat[i] }
			assert dst[i] == expected
		}
		_ = fl2.raw_page_bytes_into(2, 0, mut raw)!
		assert raw == pat
	}
}

fn test_flash_wear_counter_overflow_atomic_and_total_saturation() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'rw'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := new_flash_memory(make_cfg(.strict_erased_only, .warn_only, 10), parts)!
	defer {
		fl.destroy()
	}

	pat := fill_bytes(64, 0x5a)
	defer {
		unsafe { pat.free() }
	}
	fl.program_page(1, 0, pat)!

	// At max_u64 under .warn_only, erase_sector must fail closed atomically with err_overflow
	// without wrapping sector_erase_cnt to 0 or erasing page data.
	fl.sector_erase_cnt[0] = max_u64
	if _ := fl.erase_sector(1, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	assert fl.sector_erases(0)! == max_u64
	mut got := fill_bytes(64, 0)
	defer {
		unsafe { got.free() }
	}
	_ = fl.read_into(1, 0, mut got)!
	assert got == pat

	// Summing wear across multiple high-wear sectors must saturate at max_u64 (never wrap).
	fl.sector_erase_cnt[0] = max_u64 / 2 + 10
	fl.sector_erase_cnt[1] = max_u64 / 2 + 10
	ws_dev := fl.wear_stats()
	assert ws_dev.total_erases == max_u64
	assert ws_dev.max_sector_erases == max_u64 / 2 + 10
	ws_part := fl.partition_wear_stats(1)!
	assert ws_part.total_erases == max_u64
	assert ws_part.max_sector_erases == max_u64 / 2 + 10
}
