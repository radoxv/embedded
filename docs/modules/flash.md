# Module `embedded.flash`

**Import:** `import embedded.flash` · **V6 surface:** `embedded.flash` · **Layer:** 0 · **Error codes:** `80700..80799`

Non-volatile NOR flash geometry, erase-before-program enforcement, monotonic
wear accounting (`WearStats`, per-partition `partition_wear_stats`),
non-overlapping permission-checked `Partition` table, CRC32C verification
(`storage.pages.crc32c` -> `kernels.bits.crc32c`), deterministic fault
injection (`storage.pages.FaultSpec`), and wear-leveled circular append-only
`FlashLog` with crash-safe torn-write recovery. Explicitly declares non-atomic
raw NOR writes (`atomic_write_guaranteed == false`).

## Runtime Dependencies

- Internal: none (Layer 0)
- External: `base.errors`, `codec`, `collections.bitset`, `memory`,
  `storage.pages`, `sync.stdatomic`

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
| `err_overflow` | `80713` | `invalid_input` | Checked geometry, address, wear counter, or log sequence number overflow |
| `err_record_too_large` | `80714` | `invalid_input` | `FlashLog` payload exceeds `max_payload_bytes()` (`page_size - 28`) |
| `err_record_not_found` | `80715` | `not_found` | Requested `FlashLog` logical index or sequence number not present in live log |
| `err_log_empty` | `80716` | `not_found` | `FlashLog.read_latest_into` invoked on empty log |
| `err_device_mismatch` | `80717` | `conflict` | Supplied `FlashDevice` geometry or partition layout does not match `FlashLog` |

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
  `wear_stats() WearStats`, `partition_wear_stats(part_id u32) !WearStats`,
  `sector_erases(abs_sector) !u64`,
  `inject_raw_bitflip(abs_byte_offset u64, xor_mask u8) !`,
  `set_fault(spec pages.FaultSpec) !`, `clear_fault()`, `sync() !`,
  `is_valid()`, `is_closed()`, `close() !`, `destroy()`
- `pub enum LogSyncPolicy { unset, no_sync, sync_on_append, sync_on_sector_rotate }`
- `FlashLogConfig{ partition_id u32, sync_policy LogSyncPolicy }`
- `LogRecordInfo{ seq u64, payload_len int, rel_sector u32, rel_page u32, crc32c u32 }`
- `RecoveryReport{ valid_records int, corrupt_pages u32, erased_pages u32, oldest_seq u64, latest_seq u64, write_sector u32, write_page u32, sector_needs_erase bool }`
- `FlashLog` (wear-leveled circular append-only record log over a `read_write`
  partition with `sector_count >= 2`, `page_size >= 32`, `erased_byte == 0xff`;
  zero heap allocations post-init on `append`, `read_*_into`, and `recover`;
  single owner):
  `open_flash_log(dev &FlashDevice, cfg FlashLogConfig) !FlashLog`,
  `append(mut dev FlashDevice, payload []u8) !u64`,
  `recover(dev &FlashDevice) !RecoveryReport`,
  `sync(mut dev FlashDevice) !`,
  `read_at_into(dev &FlashDevice, logical_index int, mut dst []u8) !LogRecordInfo`,
  `read_latest_into(dev &FlashDevice, mut dst []u8) !LogRecordInfo`,
  `read_by_seq_into(dev &FlashDevice, seq u64, mut dst []u8) !LogRecordInfo`,
  `wear_stats(dev &FlashDevice) !WearStats`, `max_payload_bytes() int`,
  `capacity_records() int`, `len() int`, `oldest_seq() u64`,
  `latest_seq() u64`, `rotation_count() u64`, `is_sync_uncertain() bool`,
  `is_valid() bool`, `destroy()`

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
- **Circular `FlashLog` framing & crash-safe recovery:** each record occupies
  one flash page with a 28-byte fixed in-band envelope (`magic`, `version`,
  monotonic `seq >= 1`, `payload_len`, zero padding, RFC 3720 CRC32C via
  `storage.pages.crc32c` / `kernels.bits.crc32c` bound to `partition_id`, and
  4-byte `commit_magic` ending in `0x43 != 0xff` at byte `page_size - 1`).
  Because each record lives on its own page and reads use zero-alloc
  `raw_page_bytes_into`, a `torn_write` on page `k` at any prefix
  `0..page_size - 1` (under `FlashDevice`'s prefix-tear simulator model) never
  invalidates previously committed records in pages `0..k - 1`; if a fault
  with `torn_bytes >= page_size` commits a complete CRC-valid frame before
  returning `err_io_failed`, `FlashLog` reconciles the committed record,
  advances `next_seq` (avoiding duplicate sequences on retry), and sets
  `is_sync_uncertain() == true`. Target pages are verified clean-erased before
  programming (even under `.nor_bit_clear_only`), cached latest records are
  verified intact before destructive sector erase, `FlashLog` binds to its
  originating `FlashDevice` instance ID, and `recover()` builds into shadow
  buffers so failed recovery leaves live state untouched. Circular sector
  rotation across `>= 2` sectors never erases the sector containing
  `latest_seq`, achieving `max_sector_erases - min_sector_erases <= 1` across
  uniform rotations on equal-start partitions. `.sync_on_sector_rotate` syncs
  on every sector completion and erase rotation (persisting pending sync across
  program failures), and `is_sync_uncertain()` remains `true` until cleared by
  a successful `sync()` or policy-driven sync. Real-hardware sub-byte bit-level
  flash tears outside `FlashDevice`'s prefix-tear simulator are not modelled.
