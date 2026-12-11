module staticmem

import base.errors
import collections.slots
import memory

struct LawRng {
mut:
	state u64
}

fn (mut r LawRng) next_u64() u64 {
	r.state ^= r.state << 13
	r.state ^= r.state >> 7
	r.state ^= r.state << 17
	return r.state
}

fn (mut r LawRng) next_int(bound int) int {
	return int(r.next_u64() % u64(bound))
}

fn test_law_static_and_borrowed_buffer_reference_oracle() {
	mut rng := LawRng{
		state: 0x9E3779B97F4A7C15
	}
	cap := 64
	mut sb := new_static_buffer(StaticBufferConfig{
		capacity:      cap
		align:         16
		zero_on_clear: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		sb.destroy()
	}

	mut backing := []u8{len: cap, cap: cap}
	defer {
		unsafe { backing.free() }
	}
	mut bb := new_borrowed_buffer(mut backing) or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut oracle := []u8{cap: cap}
	defer {
		unsafe { oracle.free() }
	}
	mut bb_oracle := []u8{cap: cap}
	defer {
		unsafe { bb_oracle.free() }
	}

	mut chunk := []u8{len: 20, cap: 20}
	defer {
		unsafe { chunk.free() }
	}
	mut read_buf := []u8{len: cap, cap: cap}
	defer {
		unsafe { read_buf.free() }
	}

	for _ in 0 .. 200 {
		op := rng.next_int(5)
		match op {
			0 {
				// append
				n := rng.next_int(16) + 1
				for i in 0 .. n {
					chunk[i] = u8(rng.next_u64() & 0xff)
				}
				sub := unsafe { chunk[..n] }
				if oracle.len + n <= cap {
					wn := sb.append(sub) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert wn == n
					for b in sub {
						oracle << b
					}
				} else {
					if _ := sb.append(sub) {
						assert false
					} else {
						assert errors.code_of(err) == err_buffer_full
						errors.destroy_error(err)
					}
				}
				if bb_oracle.len + n <= cap {
					wn := bb.append(sub) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert wn == n
					for b in sub {
						bb_oracle << b
					}
				} else {
					if _ := bb.append(sub) {
						assert false
					} else {
						assert errors.code_of(err) == err_buffer_full
						errors.destroy_error(err)
					}
				}
			}
			1 {
				// write_at on StaticBuffer
				n := rng.next_int(12) + 1
				for i in 0 .. n {
					chunk[i] = u8(rng.next_u64() & 0xff)
				}
				sub := unsafe { chunk[..n] }
				off := if oracle.len == 0 { 0 } else { rng.next_int(oracle.len + 2) }
				if off <= oracle.len && off + n <= cap {
					wn := sb.write_at(off, sub) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert wn == n
					if off + n > oracle.len {
						for _ in oracle.len .. off + n {
							oracle << 0
						}
					}
					for i in 0 .. n {
						oracle[off + i] = sub[i]
					}
				} else {
					if _ := sb.write_at(off, sub) {
						assert false
					} else {
						assert errors.code_of(err) == err_out_of_bounds
						errors.destroy_error(err)
					}
				}
			}
			2 {
				// read_at & copy_into
				assert sb.len() == oracle.len
				if oracle.len > 0 {
					mut dst := unsafe { read_buf[..oracle.len] }
					cn := sb.copy_into(mut dst, .forbid_overlap) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert cn == oracle.len
					for i in 0 .. oracle.len {
						assert dst[i] == oracle[i]
					}
				}
				assert bb.len() == bb_oracle.len
				if bb_oracle.len > 0 {
					mut dst := unsafe { read_buf[..bb_oracle.len] }
					rn := bb.read_at(0, mut dst) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert rn == bb_oracle.len
					for i in 0 .. bb_oracle.len {
						assert dst[i] == bb_oracle[i]
					}
				}
			}
			3 {
				// clear occasionally
				if rng.next_int(6) == 0 {
					sb.clear()
					oracle.clear()
					bb.clear(true)
					bb_oracle.clear()
				}
			}
			else {}
		}
		assert sb.len() + sb.remaining() == sb.cap()
		assert bb.len() + bb.remaining() == bb.cap()
	}
}

struct OracleSlot {
mut:
	live    bool
	retired bool
	gen     u32
	val     u64
	handle  slots.Handle
}

fn run_fixed_pool_law(mut pool FixedPool[u64], cap int, max_gen u32) {
	mut rng := LawRng{
		state: 0xD1B54A32D192ED03
	}
	mut model := []OracleSlot{len: cap, cap: cap}
	defer {
		unsafe { model.free() }
	}
	mut retired_handles := []slots.Handle{cap: cap * int(max_gen) + 4}
	defer {
		unsafe { retired_handles.free() }
	}

	for step in 0 .. 150 {
		assert pool.len() + pool.available() + pool.retired() == pool.cap()

		op := rng.next_int(4)
		match op {
			0 {
				// acquire
				v := rng.next_u64()
				mut live_count := 0
				mut retired_count := 0
				for s in model {
					if s.live {
						live_count++
					} else if s.retired {
						retired_count++
					}
				}
				if live_count + retired_count < cap {
					h := pool.acquire(v) or {
						errors.destroy_error(err)
						assert false
						return
					}
					idx := int(h.index())
					assert !model[idx].live
					assert !model[idx].retired
					model[idx].live = true
					model[idx].gen = h.generation()
					model[idx].val = v
					model[idx].handle = h
				} else {
					if _ := pool.acquire(v) {
						assert false
					} else {
						assert errors.code_of(err) == err_pool_exhausted
						errors.destroy_error(err)
					}
				}
			}
			1 {
				// get & set
				idx := rng.next_int(cap)
				if model[idx].live {
					got := pool.get(model[idx].handle) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert got == model[idx].val
					nv := rng.next_u64() ^ u64(step)
					pool.set(model[idx].handle, nv) or {
						errors.destroy_error(err)
						assert false
						return
					}
					model[idx].val = nv
				}
			}
			2 {
				// release
				idx := rng.next_int(cap)
				if model[idx].live {
					h := model[idx].handle
					got := pool.release(h) or {
						errors.destroy_error(err)
						assert false
						return
					}
					assert got == model[idx].val
					model[idx].live = false
					if model[idx].gen >= max_gen {
						model[idx].retired = true
					}
					if retired_handles.len < retired_handles.cap {
						retired_handles << h
					}
				}
			}
			else {
				// verify all retired/released handles stay invalid
				for h in retired_handles {
					assert !pool.contains(h)
					if _ := pool.get(h) {
						assert false
					} else {
						assert errors.code_of(err) == err_stale_handle
						errors.destroy_error(err)
					}
				}
			}
		}
		assert pool.len() + pool.available() + pool.retired() == pool.cap()
	}
}

fn test_law_fixed_pool_conservation_and_oracle() {
	cap := 6
	max_gen := u32(3)
	mut pool := new_fixed_pool[u64](FixedPoolConfig{
		capacity:        cap
		max_generation:  max_gen
		wrap_policy:     .retire_slot
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		pool.destroy()
	}
	run_fixed_pool_law(mut pool, cap, max_gen)
}

fn test_law_memory_region_overlap_symmetry_and_intervals() {
	mut rng := LawRng{
		state: 0xA24BAED4963EE407
	}
	for _ in 0 .. 200 {
		b1 := (rng.next_u64() % 256) * 16
		s1 := (rng.next_u64() % 64 + 1) * 16
		b2 := (rng.next_u64() % 256) * 16
		s2 := (rng.next_u64() % 64 + 1) * 16

		r1 := new_memory_region(MemoryRegionConfig{
			base_addr:  b1
			size_bytes: s1
			align:      16
			access:     .read_write
			kind:       .sram
		}) or {
			errors.destroy_error(err)
			assert false
			return
		}
		r2 := new_memory_region(MemoryRegionConfig{
			base_addr:  b2
			size_bytes: s2
			align:      16
			access:     .read_only
			kind:       .flash_ro
		}) or {
			errors.destroy_error(err)
			assert false
			return
		}

		expected := b1 < b2 + s2 && b2 < b1 + s1
		assert r1.overlaps(r2) == expected
		assert r2.overlaps(r1) == expected
		assert r1.overlaps(r1)
	}
	_ = memory.is_power_of_two(16)
}
