# Module `embedded.rtos`

**Import:** `import embedded.rtos` · **V6 surface:** `embedded.rtos` · **Layer:** 1 · **Error codes:** `80500..80599`

RTOS interoperability primitives with explicit ISR-vs-task execution context
enforcement: bounded `InterruptEvent`, fixed-capacity thread-safe
`StaticQueue[T]`, lock-free atomic `EventFlag`, and generational `TaskRef` /
`TaskTable`.

## Runtime Dependencies

- Internal: none (Layer 1)
- External: `base.errors`, `base.clock`, `base.context`, `base.realtime`,
  `collections.queue`, `collections.slots`, `memory`, `sync`, `sync.stdatomic`,
  `time`

## Error Codes (`80500..80599`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80501` | `invalid_input` | Invalid capacity/policy/mask (including bit 63)/priority/stack/poll interval or `.unset` enum |
| `err_uninitialized` | `80502` | `invalid_input` | Operation on zero-value or destroyed object |
| `err_closed` | `80503` | `closed` | Push to closed queue, pop from closed+empty queue, or set/clear/wait on closed `EventFlag` |
| `err_overflow` | `80504` | `invalid_input` | `TaskTable` monotonic task ID wraparound or deadline addition overflow |
| `err_isr_not_allowed` | `80505` | `unsupported` | Blocking `push`/`pop`/`wait` invoked with caller-declared `ExecutionContext.isr` |
| `err_canceled` | `80506` | `canceled` | `base.context.Context` canceled during wait |
| `err_deadline_exceeded` | `80507` | `timeout` | `base.context.Context` deadline exceeded during wait |
| `err_stale_handle` | `80508` | `conflict` | Terminated, wrong-table, or invalid `TaskRef` handle |
| `err_invalid_state` | `80509` | `conflict` | Illegal task state transition (e.g. out of `.terminated`) |
| `err_invalid_context` | `80510` | `invalid_input` | Uninitialized `base.context.Context` |
| `err_limit_exceeded` | `80511` | `limit_exceeded` | `TaskTable` at `max_tasks` capacity |
| `err_clock_domain_mismatch` | `80512` | `invalid_input` | Clock domain mismatch in deadline helper |

## Public API

- `pub const event_flag_closed_bit = u64(1) << 63`
- `pub const event_flag_user_mask = event_flag_closed_bit - 1`
- `pub enum ExecutionContext { unset, task, isr }` (caller-declared cooperative guard; host OS cannot read MCU IPSR)
- `pub enum IrqStatus { uninitialized, ok, full, empty, closed }` (allocation-free status enum)
- `pub enum OverflowPolicy { unset, reject_new, drop_oldest }`
- `pub enum TaskState { unset, ready, running, blocked, suspended, terminated }`
- `pub enum WaitMode { unset, any_bits, all_bits }`
- `pub struct InterruptEvent { pub: irq_id u32, code u32, payload u64, timestamp clock.Instant, dropped_before u64 }` (value type, 0 alloc; bounded data only, never arbitrary ISR callbacks)
- `SpscIrqRing[T]` (genuinely lock-free, allocation-free post-init, strictly 1 producer / 1 consumer, power-of-two capacity >= 2, requires target 64-bit atomic load/store):
  `new_spsc_irq_ring[T](SpscIrqRingConfig) !SpscIrqRing[T]`,
  `try_push_irq(item T) IrqStatus`, `try_pop_irq() (T, IrqStatus)`,
  `close()`, `len()`, `cap()`, `is_closed()`, `is_valid()`, `destroy()`
- `StaticQueue[T]` (mutex-synchronized, task-level thread-safe — NOT bare-metal IRQ-reentrant without target IRQ masking):
  `new_static_queue[T](StaticQueueConfig) !StaticQueue[T]`,
  `try_push(item T) !bool`, `try_pop() !(T, bool)`,
  `push(ctx &bctx.Context, exec_ctx ExecutionContext, item T) !`,
  `pop(ctx &bctx.Context, exec_ctx ExecutionContext) !T`,
  `len()`, `cap()`, `rejected_count()`, `evicted_count()`, `is_closed()`,
  `is_valid()`, `close() !`, `destroy()`
- `EventFlag` (lock-free single-word 64-bit atomic CAS: user bits `0..62` + bit 63 closed sentinel):
  `new_event_flag(EventFlagConfig) !EventFlag`,
  `set(mask u64) !u64`, `clear(mask u64) !u64`, `peek() u64`,
  `try_wait(mask u64, mode WaitMode, clear_on_match bool) !(u64, bool)`,
  `wait(ctx &bctx.Context, exec_ctx ExecutionContext, mask u64, mode WaitMode, clear_on_match bool) !u64`,
  `close() !`, `is_closed()`, `is_valid()`, `destroy()`
- `TaskRef`: opaque generational handle (`is_valid()`, `task_id()`, `priority()`, `stack_bytes()`)
- `TaskTable`: `new_task_table(TaskTableConfig) !TaskTable`,
  `register(spec TaskSpec) !TaskRef`, `state(ref TaskRef) !TaskState`,
  `transition(ref TaskRef, next TaskState) !`, `terminate(ref TaskRef) !`,
  `active_count()`, `cap()`, `is_valid()`, `destroy()`

## Invariants & Concurrency

- `SpscIrqRing[T]` uses zero mutexes and performs zero allocations on
  `try_push_irq` / `try_pop_irq`, returning `IrqStatus` directly.
- `StaticQueue[T]` linearizes `try_push`, `try_pop`, `close()`, and all getters
  under one mutex, obeys `len == accepted_pushes - popped - evicted`, and
  drains queued items FIFO after `close()` before returning `err_closed`.
- `EventFlag` packs `bits[0..62]` and `event_flag_closed_bit` in a single `u64`
  word, eliminating two-word races between `set`/`try_wait` and `close()`.
- `TaskTable` always uses `slots.WrapPolicy.retire_slot` internally so
  terminated `TaskRef`s are permanently invalidated, and checks `next_id`
  overflow (`err_overflow`).
- Quiescence rule: stop producers/ISRs -> `close()` -> join all threads ->
  exclusive `destroy()`. Race-freedom is verified locally via `make tsan`
  (GitHub CI sets `run_tsan: false`).
