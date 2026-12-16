module main

import base.errors
import codec
import drift_v
import embedded.flash
import storage.pages
import x.json2

fn make_flash_cfg(policy flash.ProgramPolicy, wear_limit flash.WearLimitPolicy, max_cycles u64) flash.FlashConfig {
	return flash.FlashConfig{
		geometry:          flash.FlashGeometry{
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

fn run_flash_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut items_out := []json2.Any{cap: 4}
	defer {
		unsafe { items_out.free() }
	}

	match op {
		'flash_strict_erased' {
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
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
			if _ := fl.program_page(1, 0, p1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut got := fill_bytes(64, 0)
			defer {
				unsafe { got.free() }
			}
			_ = fl.read_into(1, 0, mut got)!
			mut preserved := true
			for i in 0 .. 64 {
				if got[i] != 0xaa {
					preserved = false
					break
				}
			}
			bool_out = preserved
			sub := fill_bytes(4, 0x11)
			defer {
				unsafe { sub.free() }
			}
			if _ := fl.program_aligned(1, 64 + 2, sub) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'flash_nor_bit_clear' {
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.nor_bit_clear_only, .fail_on_worn_out,
				10), parts)!
			defer {
				fl.destroy()
			}
			p0 := fill_bytes(64, 0xf0)
			defer {
				unsafe { p0.free() }
			}
			fl.program_page(1, 0, p0)!
			mut got0 := fill_bytes(64, 0)
			defer {
				unsafe { got0.free() }
			}
			_ = fl.read_into(1, 0, mut got0)!
			bool_out = got0[0] == 0xf0 && got0[63] == 0xf0
			int_out = i64(got0[0])

			mut bad := fill_bytes(64, 0xf0)
			defer {
				unsafe { bad.free() }
			}
			bad[63] = 0xf1
			if _ := fl.program_page(1, 0, bad) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut got1 := fill_bytes(64, 0)
			defer {
				unsafe { got1.free() }
			}
			_ = fl.read_into(1, 0, mut got1)!
			mut intact := true
			for i in 0 .. 64 {
				if got1[i] != 0xf0 {
					intact = false
					break
				}
			}
			bool_sec = intact
		}
		'flash_partition_overlap' {
			parts := [
				flash.PartitionSpec{
					id:           1
					name:         'a'
					start_sector: 0
					sector_count: 2
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
				flash.PartitionSpec{
					id:           2
					name:         'b'
					start_sector: 1
					sector_count: 2
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
			]
			defer {
				unsafe { parts.free() }
			}
			if mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)
			{
				fl.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'flash_partition_perms' {
			parts := [
				flash.PartitionSpec{
					id:           1
					name:         'ro'
					start_sector: 0
					sector_count: 1
					access:       .read_only
					checksum:     codec.ChecksumPolicy.crc32c
				},
				flash.PartitionSpec{
					id:           2
					name:         'app'
					start_sector: 1
					sector_count: 1
					access:       .append_only
					checksum:     codec.ChecksumPolicy.crc32c
				},
			]
			defer {
				unsafe { parts.free() }
			}
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
			defer {
				fl.destroy()
			}
			buf := fill_bytes(64, 0x22)
			defer {
				unsafe { buf.free() }
			}
			if _ := fl.program_page(1, 0, buf) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if _ := fl.erase_sector(2, 0) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := fl.program_page(2, 1, buf) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'flash_wear_limit' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				lim), parts)!
			defer {
				fl.destroy()
			}
			for _ in 0 .. int(lim) {
				fl.erase_sector(1, 0)!
			}
			if _ := fl.erase_sector(1, 0) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			ws := fl.wear_stats()
			int_out = i64(ws.total_erases)
			int_sec = i64(ws.worn_out_sectors)
		}
		'flash_crc_bitflip' {
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
			defer {
				fl.destroy()
			}
			pat := fill_bytes(64, 0x33)
			defer {
				unsafe { pat.free() }
			}
			fl.program_page(1, 0, pat)!
			fl.inject_raw_bitflip(3, 0x01)!
			mut dst := fill_bytes(64, 0x99)
			defer {
				unsafe { dst.free() }
			}
			if _ := fl.read_into(1, 0, mut dst) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut untouched := true
			for b in dst {
				if b != 0x99 {
					untouched = false
					break
				}
			}
			bool_out = untouched
		}
		'flash_torn_write' {
			torn_b := int(ctx.when_int(case_id, 'int_arg')!)
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
			defer {
				fl.destroy()
			}
			bool_out = fl.info().atomic_write_guaranteed
			fl.set_fault(pages.FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: torn_b
			})!
			pat := fill_bytes(64, 0x5a)
			defer {
				unsafe { pat.free() }
			}
			if _ := fl.program_page(1, 0, pat) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut raw := fill_bytes(64, 0)
			defer {
				unsafe { raw.free() }
			}
			_ = fl.raw_page_bytes_into(1, 0, mut raw)!
			mut mod_cnt := 0
			mut ff_cnt := 0
			for i in 0 .. 64 {
				if i < torn_b && raw[i] == 0x5a {
					mod_cnt++
				} else if i >= torn_b && raw[i] == 0xff {
					ff_cnt++
				}
			}
			int_sec = i64(mod_cnt)
			int_ter = i64(ff_cnt)
			bool_sec = mod_cnt == torn_b && ff_cnt == (64 - torn_b)
			if mut bad := fl.read_page(1, 0) {
				bad.destroy()
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'flash_closed_zero_unset' {
			parts := [
				flash.PartitionSpec{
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
			mut fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
			defer {
				fl.destroy()
			}
			fl.close()!
			if _ := fl.sync() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut zero_fl := flash.FlashDevice{}
			defer {
				zero_fl.destroy()
			}
			if _ := zero_fl.sync() {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if mut bad_fl := flash.new_flash_memory(make_flash_cfg(.strict_erased_only,
				.unset, 10), parts)
			{
				bad_fl.destroy()
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'flash_log_wear_leveling' {
			rots := int(ctx.when_int(case_id, 'int_limit')!)
			parts := [
				flash.PartitionSpec{
					id:           1
					name:         'other'
					start_sector: 0
					sector_count: 2
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
				flash.PartitionSpec{
					id:           2
					name:         'log'
					start_sector: 2
					sector_count: 4
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
			]
			defer {
				unsafe { parts.free() }
			}
			cfg := flash.FlashConfig{
				geometry:          flash.FlashGeometry{
					page_size:        64
					sector_size:      256
					sector_count:     6
					write_align:      4
					erased_byte:      0xff
					max_erase_cycles: 100
				}
				program_policy:    .strict_erased_only
				durability:        pages.DurabilityMode.memory_only
				wear_source:       .measured_exact
				wear_limit_policy: .fail_on_worn_out
			}
			mut dev := flash.new_flash_memory(cfg, parts)!
			defer {
				dev.destroy()
			}
			dev.erase_sector(1, 0)!
			dev.erase_sector(1, 0)!
			dev.erase_sector(1, 1)!
			mut fl := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 2
				sync_policy:  .no_sync
			})!
			defer {
				fl.destroy()
			}
			mut pay := fill_bytes(16, 0)
			mut dst := fill_bytes(36, 0)
			defer {
				unsafe { pay.free() }
				unsafe { dst.free() }
			}
			total_writes := 16 + rots * 4
			for i in 0 .. total_writes {
				pay[0] = u8((i + 1) & 0xff)
				_ = fl.append(mut dev, pay)!
			}
			ws_log := fl.wear_stats(&dev)!
			ws_other := dev.partition_wear_stats(1)!
			int_out = i64(ws_log.max_sector_erases - ws_log.min_sector_erases)
			int_sec = i64(ws_log.total_erases)
			int_ter = i64(ws_other.total_erases)
			mut rec := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 2
				sync_policy:  .no_sync
			})!
			defer {
				rec.destroy()
			}
			mut all_match := rec.len() == 16
			for idx in 0 .. rec.len() {
				inf := rec.read_at_into(&dev, idx, mut dst)!
				exp_seq := u64(total_writes - 16 + idx + 1)
				if inf.seq != exp_seq || dst[0] != u8(exp_seq & 0xff) {
					all_match = false
					break
				}
			}
			bool_out = all_match
			items_out << json2.Any(i64(rec.oldest_seq()))
			items_out << json2.Any(i64(rec.latest_seq()))
		}
		'flash_log_torn_and_bitflip_recovery' {
			torn_b := int(ctx.when_int(case_id, 'int_arg')!)
			parts := [
				flash.PartitionSpec{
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
			mut dev := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				20), parts)!
			defer {
				dev.destroy()
			}
			mut fl := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 1
				sync_policy:  .no_sync
			})!
			defer {
				fl.destroy()
			}
			p1 := fill_bytes(16, 0x11)
			p2 := fill_bytes(16, 0x22)
			p3 := fill_bytes(16, 0x33)
			mut dst := fill_bytes(36, 0xaa)
			defer {
				unsafe { p1.free() }
				unsafe { p2.free() }
				unsafe { p3.free() }
				unsafe { dst.free() }
			}
			_ = fl.append(mut dev, p1)!
			_ = fl.append(mut dev, p2)!
			dev.set_fault(pages.FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: torn_b
			})!
			if _ := fl.append(mut dev, p3) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			rep1 := fl.recover(&dev)!
			int_ter = i64(rep1.latest_seq)
			bool_out = rep1.valid_records == 2 && rep1.corrupt_pages == 1
			// Corrupt page 1 (seq 2) via raw bitflip -> read rejects without mutating dst
			dev.inject_raw_bitflip(64 + 12, 0x01)!
			if _ := fl.read_by_seq_into(&dev, 2, mut dst) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			mut intact := true
			for b in dst {
				if b != 0xaa {
					intact = false
					break
				}
			}
			bool_sec = intact
			rep2 := fl.recover(&dev)!
			int_sec = i64(rep2.latest_seq)
		}
		'flash_log_min_sector_and_sync' {
			parts := [
				flash.PartitionSpec{
					id:           1
					name:         'tiny'
					start_sector: 0
					sector_count: 2
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
			]
			defer {
				unsafe { parts.free() }
			}
			cfg := flash.FlashConfig{
				geometry:          flash.FlashGeometry{
					page_size:        64
					sector_size:      64
					sector_count:     2
					write_align:      4
					erased_byte:      0xff
					max_erase_cycles: 50
				}
				program_policy:    .strict_erased_only
				durability:        pages.DurabilityMode.memory_only
				wear_source:       .measured_exact
				wear_limit_policy: .fail_on_worn_out
			}
			mut dev := flash.new_flash_memory(cfg, parts)!
			defer {
				dev.destroy()
			}
			mut fl := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 1
				sync_policy:  .sync_on_append
			})!
			defer {
				fl.destroy()
			}
			p1 := fill_bytes(8, 0x11)
			p2 := fill_bytes(8, 0x22)
			p3 := fill_bytes(8, 0x33)
			mut dst := fill_bytes(36, 0)
			defer {
				unsafe { p1.free() }
				unsafe { p2.free() }
				unsafe { p3.free() }
				unsafe { dst.free() }
			}
			dev.set_fault(pages.FaultSpec{
				kind:      .io_sync_error
				lifetime:  .one_shot
				after_ops: 1
			})!
			if _ := fl.append(mut dev, p1) {
			} else {
				errors.destroy_error(err)
			}
			was_uncertain := fl.is_sync_uncertain()
			fl.sync(mut dev)!
			bool_out = was_uncertain && !fl.is_sync_uncertain()
			_ = fl.append(mut dev, p2)!
			dev.set_fault(pages.FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: 16
			})!
			if _ := fl.append(mut dev, p3) {
			} else {
				errors.destroy_error(err)
			}
			rep := fl.recover(&dev)!
			int_out = i64(rep.write_sector)
			int_sec = i64(rep.latest_seq)
			s3 := fl.append(mut dev, p3)!
			int_ter = i64(s3)
			i2 := fl.read_by_seq_into(&dev, 2, mut dst)!
			b2 := dst[0]
			i3 := fl.read_latest_into(&dev, mut dst)!
			bool_sec = i2.seq == 2 && b2 == 0x22 && i3.seq == 3 && dst[0] == 0x33
		}
		'flash_log_fail_closed' {
			parts := [
				flash.PartitionSpec{
					id:           1
					name:         'rw'
					start_sector: 0
					sector_count: 2
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
				flash.PartitionSpec{
					id:           2
					name:         'one'
					start_sector: 2
					sector_count: 1
					access:       .read_write
					checksum:     codec.ChecksumPolicy.crc32c
				},
				flash.PartitionSpec{
					id:           3
					name:         'ro'
					start_sector: 3
					sector_count: 1
					access:       .read_only
					checksum:     codec.ChecksumPolicy.crc32c
				},
			]
			defer {
				unsafe { parts.free() }
			}
			mut dev := flash.new_flash_memory(make_flash_cfg(.strict_erased_only, .fail_on_worn_out,
				10), parts)!
			defer {
				dev.destroy()
			}
			mut zl := flash.FlashLog{}
			defer {
				zl.destroy()
			}
			small := fill_bytes(4, 0x01)
			too_big := fill_bytes(37, 0x02)
			defer {
				unsafe { small.free() }
				unsafe { too_big.free() }
			}
			if _ := zl.append(mut dev, small) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if mut l := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 1
				sync_policy:  .unset
			}) {
				l.destroy()
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if mut l := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 2
				sync_policy:  .no_sync
			}) {
				l.destroy()
			} else {
				bool_out = errors.code_of(err) == flash.err_invalid_config
				errors.destroy_error(err)
			}
			if mut l := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 3
				sync_policy:  .no_sync
			}) {
				l.destroy()
			} else {
				int_ter = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			mut fl := flash.open_flash_log(&dev, flash.FlashLogConfig{
				partition_id: 1
				sync_policy:  .no_sync
			})!
			defer {
				fl.destroy()
			}
			if _ := fl.append(mut dev, too_big) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['int_tertiary'] = json2.Any(int_ter)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_embedded_flash_contract() ! {
	cases := [
		'strict-erased-only-and-aligned-write-enforced',
		'nor-bit-clear-allows-one-to-zero-rejects-zero-to-one-at-last-byte',
		'overlapping-partitions-rejected',
		'partition-permissions-read-only-and-append-only',
		'wear-stats-monotonic-and-worn-out-rejected',
		'crc32c-raw-bitflip-detected-and-read-into-atomic',
		'torn-write-fault-verifies-prefix-suffix-and-corrupt-read',
		'flash-closed-zero-value-and-unset-fail-closed',
		'flash-log-wear-leveled-rotation-skew-and-partition-isolation',
		'flash-log-torn-write-and-bitflip-recovery-preserves-committed-records',
		'flash-log-min-two-sectors-preserves-latest-and-sync-uncertain',
		'flash-log-config-bounds-and-zero-value-fail-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-flash'
		test:     'tools.drift.tests.embedded_flash_drift_test#test_embedded_flash_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_flash_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
