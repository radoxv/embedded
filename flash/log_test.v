module flash

import base.errors
import codec
import storage.pages

fn expect_log_err(err IError, expected int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected
}

fn make_log_flash_cfg(policy ProgramPolicy, wear_limit WearLimitPolicy, page_sz u32, pps u32, sectors u32, max_cycles u64) FlashConfig {
	return FlashConfig{
		geometry:          FlashGeometry{
			page_size:        page_sz
			sector_size:      page_sz * pps
			sector_count:     sectors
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

fn test_flash_log_zero_value_and_invalid_configs_fail_closed() ! {
	mut zl := FlashLog{}
	assert !zl.is_valid()
	assert zl.len() == 0
	assert zl.capacity_records() == 0
	assert zl.max_payload_bytes() == 0
	assert zl.oldest_seq() == 0
	assert zl.latest_seq() == 0
	assert zl.rotation_count() == 0
	assert !zl.is_sync_uncertain()
	zl.destroy()
	zl.destroy()

	parts := [
		PartitionSpec{
			id:           1
			name:         'rw_multi'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'rw_single'
			start_sector: 2
			sector_count: 1
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           3
			name:         'ro'
			start_sector: 3
			sector_count: 2
			access:       .read_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           4
			name:         'app'
			start_sector: 5
			sector_count: 2
			access:       .append_only
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 4, 8, 50), parts)!
	defer {
		dev.destroy()
	}

	// Zero-value FlashLog rejects operations
	mut empty_buf := []u8{len: 8, cap: 8}
	defer {
		unsafe { empty_buf.free() }
	}
	if _ := zl.append(mut dev, empty_buf) {
		assert false
	} else {
		expect_log_err(err, err_uninitialized)
	}
	if _ := zl.read_latest_into(&dev, mut empty_buf) {
		assert false
	} else {
		expect_log_err(err, err_uninitialized)
	}

	// .unset sync_policy rejected
	if mut l := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .unset
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_invalid_config)
	}

	// Single-sector partition (< 2) rejected
	if mut l := open_flash_log(&dev, FlashLogConfig{
		partition_id: 2
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_invalid_config)
	}

	// read_only and append_only partitions rejected
	if mut l := open_flash_log(&dev, FlashLogConfig{
		partition_id: 3
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_permission_denied)
	}
	if mut l := open_flash_log(&dev, FlashLogConfig{
		partition_id: 4
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_permission_denied)
	}

	// Unknown partition rejected
	if mut l := open_flash_log(&dev, FlashLogConfig{
		partition_id: 99
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_unknown_partition)
	}

	// page_size < 32 rejected
	tiny_parts := [
		PartitionSpec{
			id:           1
			name:         'tiny'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { tiny_parts.free() }
	}
	mut tiny_dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		16, 4, 2, 10), tiny_parts)!
	defer {
		tiny_dev.destroy()
	}
	if mut l := open_flash_log(&tiny_dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_invalid_config)
	}

	// Non-0xff erased_byte rejected
	mut zero_erased_cfg := make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 4, 2, 10)
	zero_erased_cfg = FlashConfig{
		...zero_erased_cfg
		geometry: FlashGeometry{
			...zero_erased_cfg.geometry
			erased_byte: 0x00
		}
	}
	mut ze_dev := new_flash_memory(zero_erased_cfg, tiny_parts)!
	defer {
		ze_dev.destroy()
	}
	if mut l := open_flash_log(&ze_dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})
	{
		l.destroy()
		assert false
	} else {
		expect_log_err(err, err_invalid_config)
	}
}

fn test_flash_log_append_read_bounds_and_partition_wear_isolation() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'other'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		PartitionSpec{
			id:           2
			name:         'log'
			start_sector: 2
			sector_count: 3
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 5, 100), parts)!
	defer {
		dev.destroy()
	}

	// Erase sibling partition 1 multiple times — must NOT affect partition 2 wear stats!
	dev.erase_sector(1, 0)!
	dev.erase_sector(1, 0)!
	dev.erase_sector(1, 1)!

	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 2
		sync_policy:  .no_sync
	})!
	defer {
		fl.destroy()
	}
	assert fl.max_payload_bytes() == 36
	assert fl.capacity_records() == 6
	assert fl.len() == 0

	mut dst := []u8{len: 36, cap: 36, init: u8(0xee)}
	defer {
		unsafe { dst.free() }
	}
	if _ := fl.read_latest_into(&dev, mut dst) {
		assert false
	} else {
		expect_log_err(err, err_log_empty)
	}
	if _ := fl.read_by_seq_into(&dev, 1, mut dst) {
		assert false
	} else {
		expect_log_err(err, err_record_not_found)
	}

	// Zero-length payload is valid
	empty := []u8{}
	s1 := fl.append(mut dev, empty)!
	assert s1 == 1
	inf1 := fl.read_latest_into(&dev, mut dst)!
	assert inf1.seq == 1 && inf1.payload_len == 0

	// Exact max_payload_bytes (36) succeeds; 37 fails atomically with err_record_too_large
	max_p := []u8{len: 36, cap: 36, init: u8(0x7a)}
	too_big := []u8{len: 37, cap: 37, init: u8(0x7b)}
	defer {
		unsafe { max_p.free() }
		unsafe { too_big.free() }
	}
	s2 := fl.append(mut dev, max_p)!
	assert s2 == 2
	if _ := fl.append(mut dev, too_big) {
		assert false
	} else {
		expect_log_err(err, err_record_too_large)
	}
	assert fl.len() == 2

	// Small destination buffer fails without mutating dst
	mut small_dst := []u8{len: 10, cap: 10, init: u8(0xcc)}
	defer {
		unsafe { small_dst.free() }
	}
	if _ := fl.read_by_seq_into(&dev, 2, mut small_dst) {
		assert false
	} else {
		expect_log_err(err, err_out_of_bounds)
	}
	for b in small_dst {
		assert b == 0xcc
	}

	// Partition wear isolation check: partition 2 still has 0 erases while partition 1 has 3
	ws_other := dev.partition_wear_stats(1)!
	ws_log := fl.wear_stats(&dev)!
	assert ws_other.total_erases == 3
	assert ws_other.max_sector_erases == 2
	assert ws_other.min_sector_erases == 1
	assert ws_log.total_erases == 0
	assert ws_log.max_sector_erases == 0
	assert ws_log.min_sector_erases == 0

	// Device mismatch rejected
	mut other_dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		128, 2, 5, 100), parts)!
	defer {
		other_dev.destroy()
	}
	if _ := fl.read_latest_into(&other_dev, mut dst) {
		assert false
	} else {
		expect_log_err(err, err_device_mismatch)
	}
}

fn test_flash_log_sync_policies_uncertain_state_and_worn_out_atomicity() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	// max_erase_cycles = 1: each sector can be erased once, then second erase fails with err_worn_out
	mut dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 2, 1), parts)!
	defer {
		dev.destroy()
	}
	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .sync_on_append
	})!
	defer {
		fl.destroy()
	}

	pay := []u8{len: 8, cap: 8, init: u8(0x19)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe { pay.free() }
		unsafe { dst.free() }
	}

	// Inject io_sync_error: program_page commits, sync fails -> is_sync_uncertain() == true
	dev.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	assert fl.is_sync_uncertain()
	assert fl.len() == 1
	assert fl.latest_seq() == 1

	// Explicit sync clears uncertainty
	fl.sync(mut dev)!
	assert !fl.is_sync_uncertain()

	// Fill remaining initial slots (seq 2..4), rotate sector 0 (seq 5..6) and sector 1 (seq 7..8)
	for _ in 0 .. 7 {
		_ = fl.append(mut dev, pay)!
	}
	assert fl.latest_seq() == 8
	assert fl.rotation_count() == 2

	// Next append needs to erase sector 0 (already at 1 == max_erase_cycles) -> fails atomically!
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		expect_log_err(err, err_worn_out)
	}
	// All live records remain intact and readable!
	assert fl.latest_seq() == 8
	assert fl.len() == 4
	inf := fl.read_latest_into(&dev, mut dst)!
	assert inf.seq == 8
	assert dst[0] == 0x19
}

fn test_flash_log_minimum_2_sector_1_page_never_erases_last_valid_sector() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'tiny_log'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	// S = 2 sectors, P = 1 page/sector (extreme edge case!)
	mut dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 1, 2, 100), parts)!
	defer {
		dev.destroy()
	}
	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .sync_on_sector_rotate
	})!
	defer {
		fl.destroy()
	}

	p1 := []u8{len: 8, cap: 8, init: u8(0x11)}
	p2 := []u8{len: 8, cap: 8, init: u8(0x22)}
	p3 := []u8{len: 8, cap: 8, init: u8(0x33)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe { p1.free() }
		unsafe { p2.free() }
		unsafe { p3.free() }
		unsafe { dst.free() }
	}

	assert fl.append(mut dev, p1)! == 1 // sector 0
	assert fl.append(mut dev, p2)! == 2 // sector 1 (latest!)

	// Inject torn write when rotating back into sector 0!
	// Erase of sector 0 runs first (write_ops=1), program_page runs second (write_ops=2 -> torn!).
	dev.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 20
	})!
	if _ := fl.append(mut dev, p3) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}

	// Sector 1 (seq=2) MUST still be intact!
	inf_before := fl.read_latest_into(&dev, mut dst)!
	assert inf_before.seq == 2 && dst[0] == 0x22

	// Both recover() and live retry MUST target sector 0 (NEVER sector 1!)
	rep := fl.recover(&dev)!
	assert rep.valid_records == 1
	assert rep.corrupt_pages == 1
	assert rep.latest_seq == 2
	assert rep.write_sector == 0
	assert rep.sector_needs_erase

	// Retry append succeeds, writes seq=3 to sector 0 while sector 1 (seq=2) stayed safe until commit!
	s3 := fl.append(mut dev, p3)!
	assert s3 == 3
	inf2 := fl.read_by_seq_into(&dev, 2, mut dst)!
	assert inf2.seq == 2 && dst[0] == 0x22
	inf3 := fl.read_latest_into(&dev, mut dst)!
	assert inf3.seq == 3 && dst[0] == 0x33
}

fn test_flash_log_duplicate_seq_rejected_and_nor_bit_clear_policy_supported() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.none_checksum
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_log_flash_cfg(.nor_bit_clear_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		dev.destroy()
	}
	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		fl.destroy()
	}
	pay := []u8{len: 12, cap: 12, init: u8(0x44)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe { pay.free() }
		unsafe { dst.free() }
	}
	assert fl.append(mut dev, pay)! == 1
	inf := fl.read_latest_into(&dev, mut dst)!
	assert inf.seq == 1 && dst[0] == 0x44

	// Forge a duplicate copy of page 0 onto page 1 directly on FlashDevice -> recover() rejects
	// duplicate seq ATOMICALLY without mutating live FlashLog index or cursors!
	mut raw := []u8{len: 64, cap: 64}
	defer {
		unsafe { raw.free() }
	}
	_ = dev.raw_page_bytes_into(1, 0, mut raw)!
	dev.program_page(1, 1, raw)!
	if _ := fl.recover(&dev) {
		assert false
	} else {
		expect_log_err(err, err_corrupt_page)
	}
	assert fl.len() == 1
	assert fl.oldest_seq() == 1
	assert fl.latest_seq() == 1
	inf_after := fl.read_latest_into(&dev, mut dst)!
	assert inf_after.seq == 1 && dst[0] == 0x44
}

fn test_flash_log_defensive_invariants_foreign_device_corrupt_latest_nor_dirty_and_rotate_sync() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}

	// 1) Same-layout foreign FlashDevice rejected with err_device_mismatch (Adv #4)
	cfg_same := make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out, 64, 1, 2, 50)
	mut dev_a := new_flash_memory(cfg_same, parts)!
	mut dev_b := new_flash_memory(cfg_same, parts)!
	defer {
		dev_a.destroy()
		dev_b.destroy()
	}
	mut log_a := open_flash_log(&dev_a, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	mut log_b := open_flash_log(&dev_b, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		log_a.destroy()
		log_b.destroy()
	}
	p_a := []u8{len: 8, cap: 8, init: u8(0x11)}
	p_b := []u8{len: 8, cap: 8, init: u8(0x22)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe {
			p_a.free()
			p_b.free()
			dst.free()
		}
	}
	_ = log_a.append(mut dev_a, p_a)!
	_ = log_a.append(mut dev_a, p_a)!
	_ = log_b.append(mut dev_b, p_b)!
	if _ := log_a.append(mut dev_b, p_a) {
		assert false
	} else {
		expect_log_err(err, err_device_mismatch)
	}
	// dev_b's sole committed record remains intact!
	inf_b := log_b.read_latest_into(&dev_b, mut dst)!
	assert inf_b.seq == 1 && dst[0] == 0x22

	// 2) Corrupt cached latest record prevents destructive rotation of last valid older sector (Adv #2)
	// dev_a currently holds seq=1 in sector 0 and seq=2 in sector 1; corrupt sector 1 (offset 64+10).
	dev_a.inject_raw_bitflip(64 + 10, u8(0x01))!
	if _ := log_a.append(mut dev_a, p_a) {
		assert false
	} else {
		expect_log_err(err, err_corrupt_page)
	}
	// Sector 0 (seq=1) was NOT erased and recovers intact!
	rep_a := log_a.recover(&dev_a)!
	assert rep_a.valid_records == 1 && rep_a.latest_seq == 1 && rep_a.corrupt_pages == 1
	inf_a := log_a.read_latest_into(&dev_a, mut dst)!
	assert inf_a.seq == 1 && dst[0] == 0x11

	// 3) Pre-dirtied target page under .nor_bit_clear_only rejected before program_page (Adv #3)
	mut nor_dev := new_flash_memory(make_log_flash_cfg(.nor_bit_clear_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		nor_dev.destroy()
	}
	mut nor_log := open_flash_log(&nor_dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		nor_log.destroy()
	}
	dirty_tail := [u8(0xff), 0xff, 0xff, 0x43]
	defer {
		unsafe { dirty_tail.free() }
	}
	nor_dev.program_aligned(1, 60, dirty_tail)!
	if _ := nor_log.append(mut nor_dev, p_a) {
		assert false
	} else {
		expect_log_err(err, err_not_erased)
	}

	// 4) .sync_on_sector_rotate syncs on fresh sector completion AND persists across failed program (Rev M1 / Adv #6)
	parts3 := [
		PartitionSpec{
			id:           1
			name:         'rot'
			start_sector: 0
			sector_count: 3
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts3.free() }
	}
	mut rot_dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 3, 50), parts3)!
	defer {
		rot_dev.destroy()
	}
	mut rot_log := open_flash_log(&rot_dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .sync_on_sector_rotate
	})!
	defer {
		rot_log.destroy()
	}
	rot_dev.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	// Page 0 of sector 0 does not complete the sector -> no sync fired yet
	assert rot_log.append(mut rot_dev, p_a)! == 1
	// Page 1 of sector 0 completes sector 0 -> sync fires and triggers injected io_sync_error!
	if _ := rot_log.append(mut rot_dev, p_a) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	assert rot_log.is_sync_uncertain()
	rot_log.sync(mut rot_dev)!
	assert !rot_log.is_sync_uncertain()
	// Fill sectors 1 and 2 (records 3..6)
	for _ in 0 .. 4 {
		_ = rot_log.append(mut rot_dev, p_a)!
	}
	// Wrap into sector 0: erase succeeds (op 1), program fails cleanly (io_write_error after_ops: 2)
	rot_dev.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := rot_log.append(mut rot_dev, p_a) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	// Retry must STILL honor pending rotation sync -> triggers io_sync_error!
	rot_dev.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := rot_log.append(mut rot_dev, p_a) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	assert rot_log.is_sync_uncertain()
	rot_log.sync(mut rot_dev)!
	assert !rot_log.is_sync_uncertain()
}

fn test_flash_log_max_u64_seq_overflow_and_unequal_wear_partial_recovery() ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		dev.destroy()
	}
	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		fl.destroy()
	}

	pay := []u8{len: 12, cap: 12, init: u8(0x61)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe {
			pay.free()
			dst.free()
		}
	}

	// 1. Fill to sector boundary, advance next_seq to max_u64 - 1, commit max_u64 - 1,
	//    then verify subsequent append fails atomically with err_overflow without erasing sector 0.
	_ = fl.append(mut dev, pay)! // (0,0) seq 1
	_ = fl.append(mut dev, pay)! // (0,1) seq 2
	_ = fl.append(mut dev, pay)! // (1,0) seq 3
	fl.next_seq = max_u64 - 1
	s_last := fl.append(mut dev, pay)! // (1,1) seq max_u64 - 1; cursor wraps with sector_needs_erase=true
	assert s_last == max_u64 - 1
	assert fl.sector_needs_erase
	erases_before := fl.wear_stats(&dev)!.total_erases
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		expect_log_err(err, err_overflow)
	}
	assert fl.wear_stats(&dev)!.total_erases == erases_before
	assert fl.len() == 4
	assert fl.latest_seq() == max_u64 - 1

	// Reopening/recovering a log whose latest valid record is max_u64 - 1 succeeds read-only
	// and continues to reject appends with err_overflow (zero wraparound to 0).
	rep := fl.recover(&dev)!
	assert rep.valid_records == 4
	assert rep.latest_seq == max_u64 - 1
	inf_last := fl.read_latest_into(&dev, mut dst)!
	assert inf_last.seq == max_u64 - 1 && dst[0] == 0x61
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		expect_log_err(err, err_overflow)
	}

	// 2. Dirty torn_write at next_seq == max_u64 - 1 burns max_u64 - 1 and next append fails err_overflow.
	mut dev2 := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		dev2.destroy()
	}
	mut fl2 := open_flash_log(&dev2, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		fl2.destroy()
	}
	fl2.next_seq = max_u64 - 1
	dev2.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 20
	})!
	if _ := fl2.append(mut dev2, pay) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	if _ := fl2.append(mut dev2, pay) {
		assert false
	} else {
		expect_log_err(err, err_overflow)
	}

	// 3. Forged valid record with seq == max_u64 on flash causes recover() to fail atomically with err_overflow.
	mut dev3 := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		dev3.destroy()
	}
	mut fl3 := open_flash_log(&dev3, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		fl3.destroy()
	}
	assert fl3.append(mut dev3, pay)! == 1
	mut forged := []u8{len: 64, cap: 64}
	defer {
		unsafe { forged.free() }
	}
	_ = encode_page_record(mut forged, 64, fl3.part_id_buf, max_u64, pay)
	dev3.program_page(1, 1, forged)!
	if _ := fl3.recover(&dev3) {
		assert false
	} else {
		expect_log_err(err, err_overflow)
	}
	// Live state untouched on failed recover()!
	assert fl3.len() == 1
	assert fl3.oldest_seq() == 1
	assert fl3.latest_seq() == 1
	assert fl3.next_seq == 2
	assert fl3.write_sector == 0
	assert fl3.write_page == 1
	assert fl3.rotation_count() == 0
	assert !fl3.is_sync_uncertain()
	inf3 := fl3.read_latest_into(&dev3, mut dst)!
	assert inf3.seq == 1 && dst[0] == 0x61

	// 4. valid_count == 0 with multiple partially-corrupt sectors and unequal wear:
	//    recover() must prefer the least-worn partial sector (sector 1, 0 erases over sector 0, 5 erases).
	mut dev4 := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 2, 50), parts)!
	defer {
		dev4.destroy()
	}
	for _ in 0 .. 5 {
		dev4.erase_sector(1, 0)!
	}
	// Dirtied page 0 in both sector 0 (rel_page 0) and sector 1 (rel_page 2), leaving page 1 erased in each.
	dirty_page := []u8{len: 64, cap: 64, init: u8(0x33)}
	defer {
		unsafe { dirty_page.free() }
	}
	dev4.program_page(1, 0, dirty_page)!
	dev4.program_page(1, 2, dirty_page)!
	mut fl4 := open_flash_log(&dev4, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		fl4.destroy()
	}
	rep4 := fl4.recover(&dev4)!
	assert rep4.valid_records == 0
	assert rep4.corrupt_pages == 2
	assert rep4.write_sector == 1
	assert rep4.write_page == 1
	assert !rep4.sector_needs_erase

	// 5. Dirty final-page tear crossing a sector boundary under .sync_on_sector_rotate
	//    must preserve pending_rotate_sync so the next append into the fresh sector syncs.
	parts3 := [
		PartitionSpec{
			id:           1
			name:         'rot3'
			start_sector: 0
			sector_count: 3
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts3.free() }
	}
	mut dev5 := new_flash_memory(make_log_flash_cfg(.strict_erased_only, .fail_on_worn_out,
		64, 2, 3, 50), parts3)!
	defer {
		dev5.destroy()
	}
	mut fl5 := open_flash_log(&dev5, FlashLogConfig{
		partition_id: 1
		sync_policy:  .sync_on_sector_rotate
	})!
	defer {
		fl5.destroy()
	}
	// Commit sector 0 page 0, then tear sector 0 page 1 (dirty boundary advance to sector 1 page 0).
	assert fl5.append(mut dev5, pay)! == 1
	dev5.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 20
	})!
	if _ := fl5.append(mut dev5, pay) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	assert fl5.write_sector == 1 && fl5.write_page == 0 && !fl5.sector_needs_erase
	// Next append writes (1, 0) into already-erased sector 1 and MUST honor pending_rotate_sync.
	dev5.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := fl5.append(mut dev5, pay) {
		assert false
	} else {
		expect_log_err(err, err_io_failed)
	}
	assert fl5.is_sync_uncertain()
	fl5.sync(mut dev5)!
	assert !fl5.is_sync_uncertain()
}
