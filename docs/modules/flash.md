# Module `embedded.flash`

**Import:** `import embedded.flash` · **V6 surface:** `embedded.flash` · **Layer:** 0 · **Error codes:** `80700..80799`

Non-volatile NOR flash geometry, erase-before-program enforcement, monotonic
wear accounting (`WearStats`), non-overlapping permission-checked `Partition`
table, CRC32C verification (`storage.pages.crc32c`), and deterministic fault
injection (`storage.pages.FaultSpec`). Explicitly declares non-atomic writes
(`atomic_write_guaranteed == false`).

## Runtime Dependencies

- Internal: none (Layer 0)
- External: `base.errors`, `codec`, `collections.bitset`, `memory`,
  `storage.pages`

## Error Codes (`80700..80799`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80701` | `invalid_input` | Invalid geometry, `.unset` policy, empty partitions, duplicate partition id/name, or `nor_bit_clear_only` with `erased_byte != 0xff` |
| `err_uninitialized` | `80702` | `invalid_input` | Operation on zero-value or destroyed `FlashDevice` |
| `err_closed` | `80703` | `closed` | Operation on closed `FlashDevice` |
| `err_unknown_partition` | `80704` | `not_found` | Partition ID not found |
| `err_partition_overlap` | `80705` | `conflict` | Two partitions overlap in sector range |
| `err_out_of_bounds` | `80706` | `invalid_input` | Sector/page/byte offset out of partition or device bounds, or wrong `data.len` |
| `err_permission_denied` | `80707` | `unsupported` | Write/erase on `.read_only` partition, erase or out-of-order write on `.append_only` partition |
| `err_alignment_mismatch` | `80708` | `invalid_input` | Geometry or length violates `write_align` / `page_size` power-of-two constraint |
| `err_not_erased` | `80709` | `conflict` | Target page not erased (`.strict_erased_only`) or attempts `0 -> 1` bit flip (`.nor_bit_clear_only`) |
| `err_worn_out` | `80710` | `limit_exceeded` | Sector erase count reached `max_erase_cycles` with `fail_on_worn_out: true` |
| `err_corrupt_page` | `80711` | `corrupt` | CRC32C verification mismatch (bit flip or torn write) |
| `err_io_failed` | `80712` | `unavailable` | Injected hardware read/write/sync/torn-write fault |
| `err_overflow` | `80713` | `invalid_input` | Checked geometry or address overflow |

## Public API

- `pub enum WearSource { unset, measured_exact, unknown }`
- `pub enum WearLimitPolicy { unset, fail_on_worn_out, warn_only }`
- `pub enum PartitionAccess { unset, read_only, read_write, append_only }`
- `pub enum ProgramPolicy { unset, strict_erased_only, nor_bit_clear_only }`
- `FlashGeometry{ page_size u32, sector_size u32, sector_count u32, write_align u32, erased_byte u8, max_erase_cycles u64 }`
- `PartitionSpec{ id u32, name string, start_sector u32, sector_count u32, access PartitionAccess, checksum codec.ChecksumPolicy }`
- `PartitionView` (non-owning; `atomic_write_guaranteed` always `false`)
- `WearStats{ source WearSource, total_erases u64, min_sector_erases u64, max_sector_erases u64, hottest_sector u32, max_rated_cycles u64, worn_out_sectors u32 }`
- `FlashInfo` (`atomic_write_guaranteed` always `false`)
- `FlashPage` (single owner; `data_view() []u8`, `destroy()` idempotent)
- `FlashDevice`: `new_flash_memory(cfg FlashConfig, partitions []PartitionSpec) !FlashDevice`,
  `info() FlashInfo`, `partition_at(index) ?PartitionView`,
  `find_partition(part_id) ?PartitionView`,
  `read_page(part_id, rel_page) !FlashPage`,
  `read_into(part_id, rel_page, mut dst []u8) !int`,
  `raw_page_bytes_into(part_id, rel_page, mut dst []u8) !int`,
  `program_page(part_id, rel_page, data []u8) !`,
  `program_aligned(part_id, rel_offset u64, data []u8) !`,
  `erase_sector(part_id, rel_sector) !`,
  `page_crc32c(part_id, rel_page) !u32`,
  `wear_stats() WearStats`, `sector_erases(abs_sector) !u64`,
  `inject_raw_bitflip(abs_byte_offset u64, xor_mask u8) !`,
  `set_fault(spec pages.FaultSpec) !`, `clear_fault()`, `sync() !`,
  `is_valid()`, `is_closed()`, `close() !`, `destroy()`

## Invariants & Boundaries

- `new_flash_memory` requires `durability == .memory_only`,
  `wear_source == .measured_exact`, and `wear_limit_policy != .unset` (checked
  u64/u32/int geometry bounds before allocation).
- Every byte starts initialized to `geometry.erased_byte`.
- Programming rejects dirty pages under `.strict_erased_only` and rejects any
  `0 -> 1` bit transition (checked across all bytes including the last byte)
  under `.nor_bit_clear_only` (`(cur & next) == next`) without modifying any
  byte on rejection. `program_aligned` enforces `write_align` on offset and
  length within a single page (`err_alignment_mismatch`).
- `.append_only` partitions permit programming pages strictly sequentially
  (`rel_page == next_append_page`) and forbid `erase_sector`.
- **CRC side-table disclosure:** per-page CRC32C metadata is stored in an
  in-memory out-of-band side table (modeling spare/ECC metadata); raw on-chip
  NOR without spare area must embed checksums in-band. `read_into` never
  mutates `dst` on `err_corrupt_page`.
- `set_fault` accepts `.io_read_error`, `.io_write_error`, `.io_sync_error`,
  `.torn_write`, and `.corrupt_byte` (rejecting `.disk_full` and `.unset`).
  Under `.torn_write`, `program_page` writes `[0..torn_bytes)`, leaves
  `[torn_bytes..page_size)` untouched, invalidates the page CRC entry, and
  returns `err_io_failed` (observable via `raw_page_bytes_into` vs `read_page`).
