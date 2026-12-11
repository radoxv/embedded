# Module `embedded.staticmem`

**Import:** `import embedded.staticmem` · **V6 surface:** `embedded.memory` · **Layer:** 0 · **Error codes:** `80200..80299`

Explicit static-policy bounded byte buffers (`StaticBuffer`, `BorrowedBuffer`),
generational fixed-capacity pools (`FixedPool[T]`), and permission- and
alignment-checked `MemoryRegion` descriptors built over `radoxv/memory` and
`collections.slots`. Named `staticmem` to avoid shadowing upstream
`radoxv/memory` in V's module resolver.

## Runtime Dependencies

- Internal: none (Layer 0)
- External: `base.errors`, `base.resources`, `memory`, `memory.layout`,
  `collections.slots`

## Error Codes (`80200..80299`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80201` | `invalid_input` | Non-positive capacity/size, `.unset` enum, invalid alignment or wrap policy |
| `err_uninitialized` | `80202` | `invalid_input` | Operation on zero-value or destroyed object |
| `err_out_of_bounds` | `80203` | `invalid_input` | Offset/length outside buffer or region bounds |
| `err_buffer_full` | `80204` | `limit_exceeded` | Append exceeds fixed capacity (atomic: 0 bytes written) |
| `err_permission_denied` | `80205` | `unsupported` | Requested access incompatible with `MemoryRegion` permissions |
| `err_alignment_mismatch` | `80206` | `invalid_input` | Base address, offset, or layout alignment violates power-of-two constraint |
| `err_pool_exhausted` | `80207` | `limit_exceeded` | `FixedPool[T]` has 0 free slots (atomic: live slots untouched) |
| `err_stale_handle` | `80208` | `conflict` | Handle was already released or generation retired |
| `err_pool_mismatch` | `80209` | `conflict` | Handle belongs to a different `FixedPool` instance |
| `err_overflow` | `80210` | `invalid_input` | Checked address/size arithmetic overflow |
| `err_budget_exceeded` | `80211` | `limit_exceeded` | `resources.Budget` denied allocation |
| `err_invalid_handle` | `80212` | `invalid_input` | Zero-value or out-of-range `slots.Handle` |

## Public API

- `pub enum RegionAccess { unset, read_only, write_only, read_write, read_exec }`
- `pub enum RegionKind { unset, sram, flash_ro, mmio, dma_coherent, backup_ram }`
- `MemoryRegion`: `new_memory_region(MemoryRegionConfig) !MemoryRegion`,
  `is_valid()`, `base_addr()`, `size_bytes()`, `end_addr()`, `alignment()`,
  `access()`, `kind()`, `allows_read()`, `allows_write()`, `allows_exec()`,
  `contains_range(offset, len) bool`,
  `validate_access(offset, len, req_access, req_align) !`,
  `overlaps(other MemoryRegion) bool`,
  `subregion(offset, len, align) !MemoryRegion`,
  `validate_layout(fields []layout.FieldSpec, region MemoryRegion) !layout.Layout`
- `StaticBuffer`: `new_static_buffer(StaticBufferConfig) !StaticBuffer`,
  `new_static_buffer_with_budget(StaticBufferConfig, mut resources.Budget) !StaticBuffer`,
  `is_valid()`, `len()`, `cap()`, `remaining()`, `alignment()`, `is_empty()`,
  `is_full()`, `append(data) !int`, `write_at(offset, data) !int`,
  `read_at(offset, mut dst) !int`, `copy_into(mut dst, policy memory.AliasPolicy) !int`,
  `as_view() !memory.View[u8]`, `as_mut_view() !memory.MutView[u8]`,
  `clear()`, `destroy()`
- `BorrowedBuffer` (non-owning, 0 heap allocations, no `destroy()`):
  `new_borrowed_buffer(mut storage []u8) !BorrowedBuffer`,
  `is_valid()`, `len()`, `cap()`, `remaining()`, `append(data) !int`,
  `read_at(offset, mut dst) !int`, `clear(zeroize bool)`
- `FixedPool[T]`: `new_fixed_pool[T](FixedPoolConfig) !FixedPool[T]`,
  `acquire(initial T) !slots.Handle`, `get(h) !T`, `set(h, val) !`,
  `release(h) !T`, `contains(h) bool`, `len()`, `cap()`, `available()`
  (`free_count()`), `retired()` (`retired_count()`), `is_full()`, `is_valid()`,
  `destroy()`

## Invariants & Boundaries

- `StaticBuffer` allocates its aligned backing buffer once at construction (and
  holds its `resources.Budget` lease inside `memory.AlignedBuffer` when created
  with `new_static_buffer_with_budget`) and never reallocates on
  write/append/clear. Zero-heap guarantees on a target MCU still require
  binary/FFI verification; use `BorrowedBuffer` over exclusive, non-relocated
  caller-owned storage when no heap allocation is permitted even at setup.
- `FixedPool[T]` enforces `len() + available() + retired() == cap()` and treats
  `T` as a trivially copyable non-owning value type. Permanent stale-handle
  invalidation holds strictly under `WrapPolicy.retire_slot`;
  `WrapPolicy.wrap_nonzero` allows generation reuse after `max_generation`.
- `MemoryRegion` never performs raw MMIO pointer dereferences; it enforces
  checked bounds, permissions, and power-of-two alignment mathematically.
