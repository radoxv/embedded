module main

import base.clock
import base.context as bctx
import base.errors
import drift_v
import embedded.rtos
import time
import x.json2

fn task_state_label(st rtos.TaskState) string {
	return match st {
		.unset { 'unset' }
		.ready { 'ready' }
		.running { 'running' }
		.blocked { 'blocked' }
		.suspended { 'suspended' }
		.terminated { 'terminated' }
	}
}

fn irq_status_label(st rtos.IrqStatus) string {
	return match st {
		.uninitialized { 'uninitialized' }
		.ok { 'ok' }
		.full { 'full' }
		.empty { 'empty' }
		.closed { 'closed' }
	}
}

fn run_rtos_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
	mut items_out := []json2.Any{cap: 4}
	defer {
		unsafe { items_out.free() }
	}

	match op {
		'rtos_spsc_irq_ring' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut ring := rtos.new_spsc_irq_ring[u64](rtos.SpscIrqRingConfig{
				capacity: limit
			})!
			defer {
				ring.destroy()
			}
			assert ring.try_push_irq(10) == .ok
			assert ring.try_push_irq(20) == .ok
			st_full := ring.try_push_irq(30)
			ring.close()
			v1, s1 := ring.try_pop_irq()
			assert s1 == .ok
			v2, s2 := ring.try_pop_irq()
			assert s2 == .ok
			_, st_closed := ring.try_pop_irq()
			items_out << json2.Any(i64(v1))
			items_out << json2.Any(i64(v2))
			text_out = '${irq_status_label(st_full)}|${irq_status_label(st_closed)}'
		}
		'rtos_queue_overflow_counters' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut qr := rtos.new_static_queue[u64](rtos.StaticQueueConfig{
				capacity:         limit
				overflow_policy:  .reject_new
				poll_interval_ns: 10_000
			})!
			defer {
				qr.destroy()
			}
			assert qr.try_push(10)!
			assert qr.try_push(20)!
			assert !qr.try_push(30)!
			int_out = i64(qr.rejected_count())

			mut qd := rtos.new_static_queue[u64](rtos.StaticQueueConfig{
				capacity:         limit
				overflow_policy:  .drop_oldest
				poll_interval_ns: 10_000
			})!
			defer {
				qd.destroy()
			}
			assert qd.try_push(10)!
			assert qd.try_push(20)!
			assert qd.try_push(30)!
			int_sec = i64(qd.evicted_count())
			p1, ok1 := qd.try_pop()!
			assert ok1
			p2, ok2 := qd.try_pop()!
			assert ok2
			items_out << json2.Any(i64(p1))
			items_out << json2.Any(i64(p2))
		}
		'rtos_queue_closed_drain' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut q := rtos.new_static_queue[u64](rtos.StaticQueueConfig{
				capacity:         limit
				overflow_policy:  .reject_new
				poll_interval_ns: 10_000
			})!
			defer {
				q.destroy()
			}
			assert q.try_push(1)!
			assert q.try_push(2)!
			q.close()!
			if _ := q.try_push(3) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			v1, ok1 := q.try_pop()!
			assert ok1
			v2, ok2 := q.try_pop()!
			assert ok2
			items_out << json2.Any(i64(v1))
			items_out << json2.Any(i64(v2))
			if _, _ := q.try_pop() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rtos_isr_blocking_rejected' {
			mut q := rtos.new_static_queue[u64](rtos.StaticQueueConfig{
				capacity:         2
				overflow_policy:  .reject_new
				poll_interval_ns: 10_000
			})!
			defer {
				q.destroy()
			}
			mut f := rtos.new_event_flag(rtos.EventFlagConfig{
				initial_bits:     0
				poll_interval_ns: 10_000
			})!
			defer {
				f.destroy()
			}
			mut bg := bctx.background()
			defer {
				bg.destroy()
			}
			if _ := q.push(&bg, .isr, 1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if _ := q.pop(&bg, .isr) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := f.wait(&bg, .isr, 1, .any_bits, false) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'rtos_event_flag_match' {
			mut f := rtos.new_event_flag(rtos.EventFlagConfig{
				initial_bits:     0
				poll_interval_ns: 10_000
			})!
			defer {
				f.destroy()
			}
			int_out = i64(f.set(0b11)!)
			_, m1 := f.try_wait(0b11, .all_bits, true)!
			bool_out = m1
			int_sec = i64(f.peek())
			_, m2 := f.try_wait(0b11, .all_bits, true)!
			bool_sec = m2
			if _ := f.set(rtos.event_flag_closed_bit) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rtos_event_flag_timeout' {
			wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
			mut mc := clock.new_manual_clock(wall, 1000)!
			defer {
				mc.destroy()
			}
			src := mc.monotonic_source()!
			mut bg := bctx.background_with_clock(src)!
			defer {
				bg.destroy()
			}
			mut dl_ctx, mut cancel := bctx.with_deadline_bounded(mut bg, 1100, 4, 4)!
			defer {
				cancel.close()
				dl_ctx.destroy()
			}
			mc.advance(time.Duration(200))!
			mut f := rtos.new_event_flag(rtos.EventFlagConfig{
				initial_bits:     0
				poll_interval_ns: 10_000
			})!
			defer {
				f.destroy()
			}
			if _ := f.wait(&dl_ctx, .task, 1, .any_bits, false) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rtos_task_table_lifecycle' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut tt := rtos.new_task_table(rtos.TaskTableConfig{
				max_tasks:       limit
				min_priority:    1
				max_priority:    10
				min_stack_bytes: 256
				max_generation:  4
			})!
			defer {
				tt.destroy()
			}
			r1 := tt.register(rtos.TaskSpec{
				name:        'worker'
				priority:    3
				stack_bytes: 512
			})!
			tt.transition(r1, .running)!
			st := tt.state(r1)!
			text_out = task_state_label(st)
			tt.terminate(r1)!
			int_out = i64(tt.active_count())
			if _ := tt.state(r1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rtos_zero_unset' {
			mut zq := rtos.StaticQueue[u64]{}
			defer {
				zq.destroy()
			}
			if _ := zq.try_push(1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if mut bad_q := rtos.new_static_queue[u64](rtos.StaticQueueConfig{
				capacity:         2
				overflow_policy:  .unset
				poll_interval_ns: 10_000
			}) {
				bad_q.destroy()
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
	obs_map['items'] = json2.Any(items_out)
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

fn test_embedded_rtos_contract() ! {
	cases := [
		'spsc-irq-ring-lockfree-fifo-full-and-closed-drain',
		'static-queue-drop-oldest-and-reject-new-split-counters',
		'static-queue-closed-drains-fifo-then-errors',
		'isr-context-rejects-blocking-push-pop-wait',
		'event-flag-single-word-atomic-match-clear-and-bit63-rejected',
		'event-flag-wait-deadline-exceeded',
		'task-table-permanent-retire-and-stale-ref-rejected',
		'rtos-zero-value-and-unset-fail-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-rtos'
		test:     'tools.drift.tests.embedded_rtos_drift_test#test_embedded_rtos_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_rtos_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
