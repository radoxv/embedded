module flash

import base.errors
import codec
import storage.pages

struct RefLogRecord {
	seq   u64
	tag   u8
	len_b int
}

fn make_law_flash_cfg(policy ProgramPolicy, page_sz u32, pps u32, sectors u32, max_cycles u64) FlashConfig {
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
		wear_limit_policy: .fail_on_worn_out
	}
}

fn fill_payload(mut buf []u8, seq_hint u64, plen int) {
	for i in 0 .. plen {
		buf[i] = u8(((seq_hint * u64(31) + u64(i * 13) + 7) & u64(0xff)))
	}
}

fn verify_surviving_records_match(mut fl FlashLog, dev &FlashDevice, ref_recs []RefLogRecord, ref_len int, mut dst []u8, mut expected []u8) ! {
	assert fl.len() == ref_len
	if ref_len == 0 {
		assert fl.oldest_seq() == 0 && fl.latest_seq() == 0
		return
	}
	assert fl.oldest_seq() == ref_recs[0].seq
	assert fl.latest_seq() == ref_recs[ref_len - 1].seq
	for i in 0 .. ref_len {
		r := ref_recs[i]
		inf_at := fl.read_at_into(dev, i, mut dst)!
		assert inf_at.seq == r.seq
		assert inf_at.payload_len == r.len_b
		fill_payload(mut expected, u64(r.tag), r.len_b)
		for b in 0 .. r.len_b {
			assert dst[b] == expected[b]
		}
		inf_seq := fl.read_by_seq_into(dev, r.seq, mut dst)!
		assert inf_seq.seq == r.seq && inf_seq.payload_len == r.len_b
	}
}

fn run_wear_leveling_500_rotations_law(sectors u32, pps u32, page_sz u32) ! {
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: sectors
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_law_flash_cfg(.strict_erased_only, page_sz, pps,
		sectors, 1000), parts)!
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

	max_pay := fl.max_payload_bytes()
	mut pay := []u8{len: max_pay, cap: max_pay}
	mut dst := []u8{len: max_pay, cap: max_pay}
	mut exp := []u8{len: max_pay, cap: max_pay}
	defer {
		unsafe { pay.free() }
		unsafe { dst.free() }
		unsafe { exp.free() }
	}

	total_slots := int(sectors * pps)
	// Reference ring of surviving records (drops oldest pps records whenever a sector wraps).
	mut ref_recs := []RefLogRecord{len: total_slots, cap: total_slots}
	mut ref_len := 0
	defer {
		unsafe { ref_recs.free() }
	}

	total_appends := total_slots + 500 * int(pps)
	for step in 0 .. total_appends {
		plen := (step * 7) % (max_pay + 1)
		tag := u8(step & 0xff)
		fill_payload(mut pay, u64(tag), plen)
		seq := fl.append(mut dev, pay[0..plen])!
		assert seq == u64(step + 1)

		// Mirror exact sector-rotation eviction rule of the reference model
		if ref_len == total_slots {
			for j in int(pps) .. ref_len {
				ref_recs[j - int(pps)] = ref_recs[j]
			}
			ref_len -= int(pps)
		}
		ref_recs[ref_len] = RefLogRecord{
			seq:   seq
			tag:   tag
			len_b: plen
		}
		ref_len++

		// Check wear leveling skew <= 1 across every rotation boundary!
		if (step % int(pps)) == 0 {
			ws := fl.wear_stats(&dev)!
			assert ws.max_sector_erases - ws.min_sector_erases <= 1
		}
	}

	ws_final := fl.wear_stats(&dev)!
	assert fl.rotation_count() == 500
	assert ws_final.total_erases == 500
	assert ws_final.max_sector_erases - ws_final.min_sector_erases <= 1

	// Reopen via fresh recover() and verify 100% surviving-record parity!
	mut reopened := open_flash_log(&dev, FlashLogConfig{
		partition_id: 1
		sync_policy:  .no_sync
	})!
	defer {
		reopened.destroy()
	}
	verify_surviving_records_match(mut reopened, &dev, ref_recs, ref_len, mut dst, mut exp)!
}

fn test_law_flash_log_wear_leveling_500_rotations_skew_at_most_one() ! {
	run_wear_leveling_500_rotations_law(4, 4, 64)!
	run_wear_leveling_500_rotations_law(16, 4, 64)!
	run_wear_leveling_500_rotations_law(32, 2, 64)!
}

fn run_torn_write_all_offsets_law(policy ProgramPolicy) ! {
	page_sz := u32(64)
	pps := u32(4)
	sectors := u32(4)
	parts := [
		PartitionSpec{
			id:           3
			name:         'log'
			start_sector: 0
			sector_count: sectors
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_law_flash_cfg(policy, page_sz, pps, sectors, 5000),
		parts)!
	defer {
		dev.destroy()
	}
	mut fl := open_flash_log(&dev, FlashLogConfig{
		partition_id: 3
		sync_policy:  .no_sync
	})!
	defer {
		fl.destroy()
	}

	mut pay := []u8{len: 24, cap: 24}
	mut torn_pay := []u8{len: 24, cap: 24, init: u8(0xa5)}
	mut next_pay := []u8{len: 24, cap: 24, init: u8(0x5c)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe {
			pay.free()
			torn_pay.free()
			next_pay.free()
			dst.free()
		}
	}

	// Simulate torn write at EVERY byte offset 0..=page_sz (including full-page torn_bytes == page_sz!)
	// across multiple sector wraps, plus a subsequent live append and fresh reopen!
	for torn_b in 0 .. int(page_sz) + 1 {
		fill_payload(mut pay, u64(torn_b + 1), 24)
		good_seq := fl.append(mut dev, pay)!

		// Snapshot live records before torn write
		before_latest := fl.latest_seq()
		assert before_latest == good_seq

		dev.set_fault(pages.FaultSpec{
			kind:       .torn_write
			lifetime:   .one_shot
			after_ops:  1
			torn_bytes: torn_b
		})!
		if _ := fl.append(mut dev, torn_pay) {
			assert false
		} else {
			code := errors.code_of(err)
			errors.destroy_error(err)
			assert code == err_io_failed
		}

		// Follow immediately with a live append (proving burned seq prevents duplicate seq even when torn_b == page_sz!)
		next_pay[0] = u8(torn_b & 0xff)
		after_seq := fl.append(mut dev, next_pay)!
		assert after_seq > good_seq

		// Reopen from scratch (simulates full MCU reset + power-loss recovery!)
		mut rec := open_flash_log(&dev, FlashLogConfig{
			partition_id: 3
			sync_policy:  .no_sync
		})!
		assert rec.latest_seq() == after_seq
		inf_after := rec.read_latest_into(&dev, mut dst)!
		assert inf_after.seq == after_seq && inf_after.payload_len == 24 && dst[0] == next_pay[0]
		inf_good := rec.read_by_seq_into(&dev, good_seq, mut dst)!
		assert inf_good.seq == good_seq && inf_good.payload_len == 24
		for b in 0 .. 24 {
			assert dst[b] == pay[b]
		}
		if torn_b < int(page_sz) {
			// Torn prefix 0..page_sz-1 MUST NOT commit torn_pay:
			// either good_seq+1 was burned (dirty page -> not found) or reused cleanly by next_pay (0-byte NOR).
			if after_seq == good_seq + 1 {
				assert inf_after.seq == good_seq + 1 && dst[0] != 0xa5
			} else if _ := rec.read_by_seq_into(&dev, good_seq + 1, mut dst) {
				rec.destroy()
				assert false
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				assert code == err_record_not_found
			}
		} else {
			// Full-page torn_bytes == page_sz wrote a valid frame at good_seq + 1 without duplicate seq!
			inf_full := rec.read_by_seq_into(&dev, good_seq + 1, mut dst)!
			assert inf_full.seq == good_seq + 1 && dst[0] == 0xa5
		}
		fl.destroy()
		fl = rec
	}
}

fn test_law_flash_log_torn_write_every_byte_offset_strict_and_nor() ! {
	run_torn_write_all_offsets_law(.strict_erased_only)!
	run_torn_write_all_offsets_law(.nor_bit_clear_only)!
}

fn test_law_flash_log_bitflip_and_partial_nor_bitclear_every_byte_offset() ! {
	page_sz := u32(64)
	parts := [
		PartitionSpec{
			id:           5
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
	pay1 := []u8{len: 20, cap: 20, init: u8(0x5a)}
	pay2 := []u8{len: 20, cap: 20, init: u8(0x3c)}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe { pay1.free() }
		unsafe { pay2.free() }
		unsafe { dst.free() }
	}

	// Flip 1 bit at EVERY byte offset 0..63 of page 1 (record seq=2), keeping page 0 (seq=1) intact!
	for off in 0 .. int(page_sz) {
		mut dev := new_flash_memory(make_law_flash_cfg(.strict_erased_only, page_sz, 2,
			2, 10), parts)!
		mut fl := open_flash_log(&dev, FlashLogConfig{
			partition_id: 5
			sync_policy:  .no_sync
		})!
		s1 := fl.append(mut dev, pay1)!
		s2 := fl.append(mut dev, pay2)!
		assert s1 == 1 && s2 == 2

		// Corrupt exact byte `off` in page 1 (abs offset = page_sz + off)
		dev.inject_raw_bitflip(u64(page_sz) + u64(off), u8(0x01))!

		// Fill dst with sentinel and verify read_by_seq_into rejects with err_corrupt_page without mutating dst
		for i in 0 .. dst.len {
			dst[i] = 0xdd
		}
		if _ := fl.read_by_seq_into(&dev, 2, mut dst) {
			fl.destroy()
			dev.destroy()
			assert false
		} else {
			code := errors.code_of(err)
			errors.destroy_error(err)
			assert code == err_corrupt_page
		}
		for b in dst {
			assert b == 0xdd
		}

		// Recovery must discard corrupted record seq=2 and preserve intact seq=1!
		rep := fl.recover(&dev)!
		assert rep.valid_records == 1
		assert rep.corrupt_pages == 1
		assert rep.latest_seq == 1
		inf1 := fl.read_latest_into(&dev, mut dst)!
		assert inf1.seq == 1 && inf1.payload_len == 20 && dst[0] == 0x5a

		fl.destroy()
		dev.destroy()
	}

	// Genuine NOR 1->0 partial bit-clear under .nor_bit_clear_only: clearing any subset
	// of 1 bits via legal NOR bit-clear in a committed page is rejected by in-band CRC32C/commit_magic.
	mut nor_dev := new_flash_memory(make_law_flash_cfg(.nor_bit_clear_only, page_sz,
		2, 2, 10), parts)!
	defer {
		nor_dev.destroy()
	}
	mut nor_fl := open_flash_log(&nor_dev, FlashLogConfig{
		partition_id: 5
		sync_policy:  .no_sync
	})!
	defer {
		nor_fl.destroy()
	}
	_ = nor_fl.append(mut nor_dev, pay1)!
	_ = nor_fl.append(mut nor_dev, pay2)!
	mut raw_page := []u8{len: int(page_sz), cap: int(page_sz)}
	defer {
		unsafe { raw_page.free() }
	}
	_ = nor_dev.raw_page_bytes_into(5, 1, mut raw_page)!
	// Clear lowest set 1-bit in payload byte 0x3c -> 0x38 (legal NOR 1->0 transition) and program_aligned
	b0 := raw_page[20]
	assert b0 != 0
	cleared_b0 := b0 & (b0 - 1)
	assert cleared_b0 != b0 && (b0 & cleared_b0) == cleared_b0
	cleared := [cleared_b0, raw_page[21], raw_page[22], raw_page[23]]
	defer {
		unsafe { cleared.free() }
	}
	nor_dev.program_aligned(5, u64(page_sz) + 20, cleared)!
	if _ := nor_fl.read_by_seq_into(&nor_dev, 2, mut dst) {
		assert false
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert code == err_corrupt_page
	}
	rep_nor := nor_fl.recover(&nor_dev)!
	assert rep_nor.valid_records == 1 && rep_nor.latest_seq == 1 && rep_nor.corrupt_pages == 1
}

fn test_law_flash_log_operation_prefix_crash_oracle() ! {
	// Verify every persistent operation prefix:
	// (a) fail before erase (io_write_error on erase) -> all prior records untouched
	// (b) fail after erase before program (io_write_error after_ops: 2) -> newest sector intact, erased sector clean
	// (c) fail mid-program after erase (torn_write) -> newest sector intact, torn page skipped
	// (d) fail post-program pre-sync (io_sync_error) -> sync_uncertain disclosed, recover sees committed record
	parts := [
		PartitionSpec{
			id:           1
			name:         'log'
			start_sector: 0
			sector_count: 3
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut dev := new_flash_memory(make_law_flash_cfg(.strict_erased_only, 64, 2, 3, 100),
		parts)!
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

	mut pay := []u8{len: 16, cap: 16}
	mut dst := []u8{len: 36, cap: 36}
	defer {
		unsafe { pay.free() }
		unsafe { dst.free() }
	}

	// Fill all 6 pages across 3 sectors (seq 1..6)
	for i in 1 .. 7 {
		fill_payload(mut pay, u64(i), 16)
		assert fl.append(mut dev, pay)! == u64(i)
	}

	// Prefix (a): io_write_error on erase_sector (after_ops: 1) -> zero state mutation, all 6 records survive!
	dev.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	fill_payload(mut pay, 7, 16)
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert code == err_io_failed
	}
	rep_a := fl.recover(&dev)!
	assert rep_a.valid_records == 6 && rep_a.oldest_seq == 1 && rep_a.latest_seq == 6

	// Prefix (b): erase succeeds (op 1), program_page fails cleanly with io_write_error (after_ops: 2)
	dev.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert code == err_io_failed
	}
	rep_b := fl.recover(&dev)!
	// Sector 0 erased (seq 1..2 dropped), Sectors 1..2 (seq 3..6) intact, cursor at (0, 0) clean!
	assert rep_b.valid_records == 4 && rep_b.oldest_seq == 3 && rep_b.latest_seq == 6
	assert rep_b.write_sector == 0 && rep_b.write_page == 0 && !rep_b.sector_needs_erase

	// Prefix (c): torn_write on program_page at (0, 0) -> cursor advances to (0, 1), seq 3..6 intact
	dev.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 31
	})!
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert code == err_io_failed
	}
	rep_c := fl.recover(&dev)!
	assert rep_c.valid_records == 4 && rep_c.corrupt_pages == 1 && rep_c.latest_seq == 6
	assert rep_c.write_sector == 0 && rep_c.write_page == 1 && !rep_c.sector_needs_erase

	// Prefix (d): program_page at (0, 1) succeeds, then sync() fails -> sync_uncertain stays true
	// across read-only recover() and clears only after explicit sync(mut dev)!
	dev.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := fl.append(mut dev, pay) {
		assert false
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert code == err_io_failed
	}
	assert fl.is_sync_uncertain()
	rep_d := fl.recover(&dev)!
	assert fl.is_sync_uncertain()
	assert rep_d.valid_records == 5 && rep_d.latest_seq == 7
	fl.sync(mut dev)!
	assert !fl.is_sync_uncertain()
	inf7 := fl.read_latest_into(&dev, mut dst)!
	assert inf7.seq == 7 && inf7.payload_len == 16
}
