module main

import base.errors
import collections.slots
import drift_v
import embedded.staticmem
import x.json2

fn bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	return b.bytestr()
}

fn run_staticmem_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''

	match op {
		'static_buf_basic' {
			cap_b := int(ctx.when_int(case_id, 'int_limit')!)
			align_b := u64(ctx.when_int(case_id, 'int_arg')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			mut sb := staticmem.new_static_buffer(staticmem.StaticBufferConfig{
				capacity:      cap_b
				align:         align_b
				zero_on_clear: true
			})!
			defer {
				sb.destroy()
			}
			tb := bytes_from_text(txt)
			defer {
				unsafe { tb.free() }
			}
			int_out = i64(sb.append(tb)!)
			mut rbuf := []u8{len: int(int_out), cap: int(int_out)}
			defer {
				unsafe { rbuf.free() }
			}
			_ = sb.read_at(0, mut rbuf)!
			text_out = text_from_bytes(rbuf)
			v := sb.as_view()!
			addr := v.address()!
			bool_out = addr % align_b == 0
			sb.clear()
			int_sec = i64(sb.len())
		}
		'static_buf_full' {
			cap_b := int(ctx.when_int(case_id, 'int_limit')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			extra := ctx.when_str(case_id, 'text_extra')!
			mut sb := staticmem.new_static_buffer(staticmem.StaticBufferConfig{
				capacity:      cap_b
				align:         8
				zero_on_clear: true
			})!
			defer {
				sb.destroy()
			}
			tb := bytes_from_text(txt)
			defer {
				unsafe { tb.free() }
			}
			eb := bytes_from_text(extra)
			defer {
				unsafe { eb.free() }
			}
			_ = sb.append(tb)!
			if _ := sb.append(eb) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(sb.len())
			mut rbuf := []u8{len: sb.len(), cap: sb.len()}
			defer {
				unsafe { rbuf.free() }
			}
			_ = sb.read_at(0, mut rbuf)!
			text_out = text_from_bytes(rbuf)
		}
		'borrowed_buf_bounds' {
			cap_b := int(ctx.when_int(case_id, 'int_limit')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			extra := ctx.when_str(case_id, 'text_extra')!
			mut backing := []u8{len: cap_b, cap: cap_b}
			defer {
				unsafe { backing.free() }
			}
			mut bb := staticmem.new_borrowed_buffer(mut backing)!
			tb := bytes_from_text(txt)
			defer {
				unsafe { tb.free() }
			}
			eb := bytes_from_text(extra)
			defer {
				unsafe { eb.free() }
			}
			_ = bb.append(tb)!
			if _ := bb.append(eb) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(bb.len())
			mut rbuf := []u8{len: bb.len(), cap: bb.len()}
			defer {
				unsafe { rbuf.free() }
			}
			_ = bb.read_at(0, mut rbuf)!
			text_out = text_from_bytes(rbuf)
		}
		'region_perm_align' {
			base_a := u64(ctx.when_int(case_id, 'int_input')!)
			size_b := u64(ctx.when_int(case_id, 'int_limit')!)
			reg := staticmem.new_memory_region(staticmem.MemoryRegionConfig{
				base_addr:  base_a
				size_bytes: size_b
				align:      64
				access:     .read_only
				kind:       .flash_ro
			})!
			if _ := reg.validate_access(0, 16, .read_write, 16) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if _ := reg.validate_access(4, 16, .read_only, 16) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'region_overlap_subregion' {
			base_a := u64(ctx.when_int(case_id, 'int_input')!)
			size_b := u64(ctx.when_int(case_id, 'int_limit')!)
			reg := staticmem.new_memory_region(staticmem.MemoryRegionConfig{
				base_addr:  base_a
				size_bytes: size_b
				align:      64
				access:     .read_write
				kind:       .sram
			})!
			sub := reg.subregion(128, size_b / 2, 32)!
			int_out = i64(sub.size_bytes())

			ovl := staticmem.new_memory_region(staticmem.MemoryRegionConfig{
				base_addr:  base_a + size_b / 2
				size_bytes: size_b
				align:      64
				access:     .read_write
				kind:       .sram
			})!
			bool_out = reg.overlaps(ovl)

			adj := staticmem.new_memory_region(staticmem.MemoryRegionConfig{
				base_addr:  base_a + size_b
				size_bytes: size_b
				align:      64
				access:     .read_write
				kind:       .sram
			})!
			bool_sec = reg.overlaps(adj)
		}
		'pool_exhaustion' {
			cap_n := int(ctx.when_int(case_id, 'int_limit')!)
			mut pool := staticmem.new_fixed_pool[u64](staticmem.FixedPoolConfig{
				capacity:        cap_n
				max_generation:  1
				wrap_policy:     .retire_slot
				zero_on_release: true
			})!
			defer {
				pool.destroy()
			}
			h1 := pool.acquire(10)!
			_ = pool.release(h1)!
			if _ := pool.acquire(20) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(pool.len())
			int_sec = i64(pool.available())
			int_ter = i64(pool.retired())
			bool_out = pool.is_full()
		}
		'pool_stale_cross' {
			cap_n := int(ctx.when_int(case_id, 'int_limit')!)
			mut p1 := staticmem.new_fixed_pool[u64](staticmem.FixedPoolConfig{
				capacity:        cap_n
				max_generation:  4
				wrap_policy:     .retire_slot
				zero_on_release: true
			})!
			defer {
				p1.destroy()
			}
			mut p2 := staticmem.new_fixed_pool[u64](staticmem.FixedPoolConfig{
				capacity:        cap_n
				max_generation:  4
				wrap_policy:     .retire_slot
				zero_on_release: true
			})!
			defer {
				p2.destroy()
			}
			h1 := p1.acquire(11)!
			_ = p1.release(h1)!
			if _ := p1.get(h1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			h2 := p2.acquire(22)!
			if _ := p1.get(h2) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			_ = slots.Handle{}
		}
		'staticmem_zero_unset' {
			mut zbuf := staticmem.StaticBuffer{}
			defer {
				zbuf.destroy()
			}
			mut d := [u8(1)]
			defer {
				unsafe { d.free() }
			}
			if _ := zbuf.append(d) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if _ := staticmem.new_memory_region(staticmem.MemoryRegionConfig{
				base_addr:  0x1000
				size_bytes: 64
				align:      16
				access:     .unset
				kind:       .sram
			}) {
			} else {
				int_out = i64(errors.code_of(err))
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
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_embedded_staticmem_contract() ! {
	cases := [
		'static-buffer-aligned-append-read-and-clear',
		'static-buffer-full-rejects-atomically',
		'borrowed-buffer-bounds-enforced-zero-alloc',
		'memory-region-permission-and-alignment-enforced',
		'memory-region-overlap-and-subregion-checked',
		'fixed-pool-exhaustion-and-capacity-one-retirement',
		'fixed-pool-stale-and-cross-pool-handles-rejected',
		'staticmem-zero-value-and-unset-fail-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-staticmem'
		test:     'tools.drift.tests.embedded_staticmem_drift_test#test_embedded_staticmem_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_staticmem_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
