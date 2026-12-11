module flash

import base.errors
import codec
import storage.pages

struct Prng {
mut:
	state u64
}

fn (mut r Prng) next_u32() u32 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return u32(r.state >> 32)
}

fn test_flash_laws_against_raw_nor_simulator() ! {
	page_sz := u32(32)
	sector_sz := u32(128)
	sector_cnt := u32(4)
	pages_per_sec := sector_sz / page_sz
	total_bytes := int(sector_sz * sector_cnt)
	max_cycles := u64(5)

	parts := [
		PartitionSpec{
			id:           1
			name:         'sim'
			start_sector: 0
			sector_count: sector_cnt
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	cfg := FlashConfig{
		geometry:          FlashGeometry{
			page_size:        page_sz
			sector_size:      sector_sz
			sector_count:     sector_cnt
			write_align:      4
			erased_byte:      0xff
			max_erase_cycles: max_cycles
		}
		program_policy:    .nor_bit_clear_only
		durability:        pages.DurabilityMode.memory_only
		wear_source:       .measured_exact
		wear_limit_policy: .fail_on_worn_out
	}

	mut fl := new_flash_memory(cfg, parts)!
	defer {
		fl.destroy()
	}

	mut sim_bytes := []u8{len: total_bytes, cap: total_bytes, init: u8(0xff)}
	defer {
		unsafe { sim_bytes.free() }
	}
	mut sim_erases := []u64{len: int(sector_cnt), cap: int(sector_cnt), init: u64(0)}
	defer {
		unsafe { sim_erases.free() }
	}
	mut rng := Prng{
		state: u64(0x9e3779b97f4a7c15)
	}
	mut page_buf := []u8{len: int(page_sz), cap: int(page_sz)}
	defer {
		unsafe { page_buf.free() }
	}
	mut got_buf := []u8{len: int(page_sz), cap: int(page_sz)}
	defer {
		unsafe { got_buf.free() }
	}
	mut sub_buf := []u8{len: 4, cap: 4}
	defer {
		unsafe { sub_buf.free() }
	}

	for _ in 0 .. 120 {
		op := rng.next_u32() % 4
		if op == 0 {
			// erase random sector
			sec := rng.next_u32() % sector_cnt
			if sim_erases[sec] >= max_cycles {
				if _ := fl.erase_sector(1, sec) {
					assert false
				} else {
					assert errors.code_of(err) == err_worn_out
					errors.destroy_error(err)
				}
			} else {
				fl.erase_sector(1, sec)!
				sec_off := int(sec * sector_sz)
				for i in 0 .. int(sector_sz) {
					sim_bytes[sec_off + i] = 0xff
				}
				sim_erases[sec]++
			}
		} else if op == 1 {
			// program_page (either valid bit-clear or random bytes)
			rel_page := rng.next_u32() % (sector_cnt * pages_per_sec)
			off := int(rel_page * page_sz)
			mode := rng.next_u32() % 2
			for i in 0 .. int(page_sz) {
				b := u8(rng.next_u32() & 0xff)
				page_buf[i] = if mode == 0 { sim_bytes[off + i] & b } else { b }
			}
			mut can_program := true
			for i in 0 .. int(page_sz) {
				if (sim_bytes[off + i] & page_buf[i]) != page_buf[i] {
					can_program = false
					break
				}
			}
			if can_program {
				fl.program_page(1, rel_page, page_buf)!
				for i in 0 .. int(page_sz) {
					sim_bytes[off + i] = page_buf[i]
				}
			} else {
				if _ := fl.program_page(1, rel_page, page_buf) {
					assert false
				} else {
					assert errors.code_of(err) == err_not_erased
					errors.destroy_error(err)
				}
			}
		} else if op == 2 {
			// program_aligned 4-byte chunk
			rel_page := rng.next_u32() % (sector_cnt * pages_per_sec)
			in_page := (rng.next_u32() % (page_sz / 4)) * 4
			rel_off := u64(rel_page * page_sz + in_page)
			for i in 0 .. 4 {
				sub_buf[i] = sim_bytes[int(rel_off) + i] & u8(rng.next_u32() & 0xff)
			}
			fl.program_aligned(1, rel_off, sub_buf)!
			for i in 0 .. 4 {
				sim_bytes[int(rel_off) + i] = sub_buf[i]
			}
		} else {
			// read_into and compare byte-for-byte with simulator
			rel_page := rng.next_u32() % (sector_cnt * pages_per_sec)
			_ = fl.read_into(1, rel_page, mut got_buf)!
			off := int(rel_page * page_sz)
			for i in 0 .. int(page_sz) {
				assert got_buf[i] == sim_bytes[off + i]
			}
		}
	}

	mut expected_total := u64(0)
	for s in 0 .. int(sector_cnt) {
		assert fl.sector_erases(u32(s))! == sim_erases[s]
		expected_total += sim_erases[s]
	}
	assert fl.wear_stats().total_erases == expected_total
}
