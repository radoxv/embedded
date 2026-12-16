// Module flash models non-volatile NOR flash geometry, erase-before-program
// rules, monotonic wear accounting, non-overlapping partitions, CRC32C page
// integrity, and deterministic storage.pages fault injection.
// Explicitly discloses non-atomic writes (atomic_write_guaranteed == false).
// Layer 0: imports base.errors, codec, collections.bitset, memory, storage.pages, sync.stdatomic.
module flash

import base.errors
import codec
import collections.bitset
import memory
import storage.pages
import sync.stdatomic

struct FlashInstanceCounter {
mut:
	next u64 = 1
}

const flash_instance_counter = FlashInstanceCounter{}

fn next_flash_instance_id() !u64 {
	ptr := unsafe { &u64(&flash_instance_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'flash device instance id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

// Local stable error codes for module embedded.flash (80700..80799).
pub const err_invalid_config = 80701
pub const err_uninitialized = 80702
pub const err_closed = 80703
pub const err_unknown_partition = 80704
pub const err_partition_overlap = 80705
pub const err_out_of_bounds = 80706
pub const err_permission_denied = 80707
pub const err_alignment_mismatch = 80708
pub const err_not_erased = 80709
pub const err_worn_out = 80710
pub const err_corrupt_page = 80711
pub const err_io_failed = 80712
pub const err_overflow = 80713

// WearSource declares erase-count provenance.
// In-memory FlashDevice supports .measured_exact; .unknown denotes unavailable stats.
// Zero value .unset fails closed.
pub enum WearSource {
	unset
	measured_exact
	unknown
}

// WearLimitPolicy governs erase behaviour once a sector reaches max_erase_cycles.
// Zero value .unset fails closed (no silent boolean default).
pub enum WearLimitPolicy {
	unset
	fail_on_worn_out
	warn_only
}

// PartitionAccess declares explicit read/write/append permissions for a flash partition.
// Zero value .unset fails closed.
pub enum PartitionAccess {
	unset
	read_only
	read_write
	append_only
}

// ProgramPolicy selects the NOR flash programming enforcement rule.
// Zero value .unset fails closed.
pub enum ProgramPolicy {
	unset
	strict_erased_only
	nor_bit_clear_only
}

// FlashGeometry defines physical page, sector, alignment, erased byte, and endurance limits.
pub struct FlashGeometry {
pub:
	page_size        u32
	sector_size      u32
	sector_count     u32
	write_align      u32
	erased_byte      u8
	max_erase_cycles u64
}

// PartitionSpec defines a logical partition over a contiguous sector range.
pub struct PartitionSpec {
pub:
	id           u32
	name         string
	start_sector u32
	sector_count u32
	access       PartitionAccess
	checksum     codec.ChecksumPolicy
}

// PartitionView is a non-owning read-only view of a validated partition (no destroy()).
pub struct PartitionView {
pub:
	id                      u32
	name                    string
	start_sector            u32
	sector_count            u32
	size_bytes              u64
	page_count              u32
	access                  PartitionAccess
	checksum                codec.ChecksumPolicy
	atomic_write_guaranteed bool
}

// WearStats reports explicit wear-source provenance and sector erase statistics.
pub struct WearStats {
pub:
	source            WearSource
	total_erases      u64
	min_sector_erases u64
	max_sector_erases u64
	hottest_sector    u32
	max_rated_cycles  u64
	worn_out_sectors  u32
}

// FlashInfo summarizes geometry, policy, and honest non-atomic write boundaries.
pub struct FlashInfo {
pub:
	geometry                FlashGeometry
	total_bytes             u64
	pages_per_sector        u32
	total_pages             u32
	partition_count         int
	durability              pages.DurabilityMode
	program_policy          ProgramPolicy
	wear_source             WearSource
	atomic_write_guaranteed bool
}

// FlashPage is an owned page read snapshot. Call destroy() idempotently under -gc none.
pub struct FlashPage {
pub:
	sector_index u32
	page_index   u32
	offset_bytes u64
	checksum     u32
	has_checksum bool
mut:
	data  []u8
	valid bool
}

// data_view returns a non-owning read-only view of page bytes while p lives.
pub fn (p &FlashPage) data_view() []u8 {
	return p.data
}

// is_valid reports whether p holds a validly read page buffer.
pub fn (p &FlashPage) is_valid() bool {
	return p.valid
}

// destroy releases owned page data idempotently under -gc none.
pub fn (mut p FlashPage) destroy() {
	if p.data.cap > 0 {
		unsafe { p.data.free() }
	}
	p = FlashPage{}
}

// FlashConfig explicitly configures an in-memory NOR FlashDevice (zero hidden defaults).
// Requires durability == .memory_only and wear_source == .measured_exact.
// Per-page CRC32C metadata is maintained in a simulated out-of-band side table
// (representing spare/ECC area); raw NOR without spare area must embed CRC in-band.
pub struct FlashConfig {
pub:
	geometry          FlashGeometry
	program_policy    ProgramPolicy
	durability        pages.DurabilityMode
	wear_source       WearSource
	wear_limit_policy WearLimitPolicy
}

struct PartitionRecord {
	id           u32
	name         string
	start_sector u32
	sector_count u32
	access       PartitionAccess
	checksum     codec.ChecksumPolicy
mut:
	next_append_page u32
}

// FlashDevice models a bounded NOR flash device with explicit partitions, wear counters,
// CRC32C verification, and fault injection. Single owner; call close()/destroy() idempotently.
pub struct FlashDevice {
mut:
	instance_id      u64
	cfg              FlashConfig
	pages_per_sector u32
	total_pages      u32
	total_bytes      u64
	data             []u8
	partitions       []PartitionRecord
	sector_erase_cnt []u64
	programmed_pages bitset.BitSet
	page_crcs        []u32
	page_crc_valid   bitset.BitSet
	has_fault        bool
	fault            pages.FaultSpec
	read_ops         u64
	write_ops        u64
	sync_ops         u64
	closed           bool
	valid            bool
}

fn bitset_test_safe(bs &bitset.BitSet, idx int) bool {
	return bs.test(idx) or {
		errors.destroy_error(err)
		return false
	}
}

fn clone_owned_name(s string) string {
	return s.clone()
}

// new_flash_memory constructs a validated in-memory NOR FlashDevice filled with erased_byte.
pub fn new_flash_memory(cfg FlashConfig, partitions []PartitionSpec) !FlashDevice {
	if cfg.program_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'program_policy must be set')
	}
	if cfg.durability != .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'durability must be .memory_only')
	}
	if cfg.wear_source != .measured_exact {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wear_source must be .measured_exact')
	}
	if cfg.wear_limit_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wear_limit_policy must be set')
	}
	if cfg.program_policy == .nor_bit_clear_only && cfg.geometry.erased_byte != 0xff {
		return errors.new_literal(err_invalid_config, .invalid_input, 'nor_bit_clear_only requires erased_byte == 0xff')
	}

	g := cfg.geometry
	if g.page_size < 16 || !memory.is_power_of_two(u64(g.page_size)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page_size must be a power of two >= 16')
	}
	if g.sector_size < g.page_size || !memory.is_power_of_two(u64(g.sector_size)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sector_size must be a power of two >= page_size')
	}
	if g.sector_count < 1 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sector_count must be >= 1')
	}
	if g.write_align < 1 || g.write_align > g.page_size || !memory.is_power_of_two(u64(g.write_align)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'write_align must be a power of two in 1..page_size')
	}
	if g.max_erase_cycles < 1 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_erase_cycles must be >= 1')
	}

	pages_per_sector := g.sector_size / g.page_size
	total_pages_u64 := memory.checked_mul_u64(u64(g.sector_count), u64(pages_per_sector)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'total_pages overflow')
	}
	if total_pages_u64 > u64(max_u32) || total_pages_u64 > u64(max_int / 8) {
		return errors.new_literal(err_overflow, .invalid_input, 'total_pages exceeds addressable bounds')
	}
	total_bytes := memory.checked_mul_u64(u64(g.sector_count), u64(g.sector_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'total_bytes overflow')
	}
	if total_bytes > u64(max_int - 64) {
		return errors.new_literal(err_overflow, .invalid_input, 'total_bytes exceeds addressable bounds')
	}

	if partitions.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'partitions must not be empty')
	}
	for i in 0 .. partitions.len {
		p := partitions[i]
		if p.name == '' || p.sector_count == 0 || p.access == .unset || p.checksum == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid partition specification')
		}
		end_sector := memory.checked_add_u64(u64(p.start_sector), u64(p.sector_count)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'partition sector range overflow')
		}
		if end_sector > u64(g.sector_count) {
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'partition exceeds flash sector count')
		}
	}
	for i in 0 .. partitions.len {
		a := partitions[i]
		a_end := u64(a.start_sector) + u64(a.sector_count)
		for j in (i + 1) .. partitions.len {
			b := partitions[j]
			if a.id == b.id || a.name == b.name {
				return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate partition id or name')
			}
			b_end := u64(b.start_sector) + u64(b.sector_count)
			if u64(a.start_sector) < b_end && u64(b.start_sector) < a_end {
				return errors.new_literal(err_partition_overlap, .conflict, 'overlapping partition sector ranges')
			}
		}
	}

	total_bytes_int := int(total_bytes)
	total_pages := u32(total_pages_u64)
	total_pages_int := int(total_pages)

	mut ok := false
	mut data := []u8{len: total_bytes_int, cap: total_bytes_int, init: g.erased_byte}
	mut part_records := []PartitionRecord{cap: partitions.len}
	mut sector_erase_cnt := []u64{len: int(g.sector_count), cap: int(g.sector_count), init: u64(0)}
	mut page_crcs := []u32{len: total_pages_int, cap: total_pages_int, init: u32(0)}
	mut programmed_pages := bitset.BitSet{}
	mut page_crc_valid := bitset.BitSet{}
	defer {
		if !ok {
			for k in 0 .. part_records.len {
				if part_records[k].name.len > 0 {
					unsafe { part_records[k].name.free() }
				}
			}
			if part_records.cap > 0 {
				unsafe { part_records.free() }
			}
			if data.cap > 0 {
				unsafe { data.free() }
			}
			if sector_erase_cnt.cap > 0 {
				unsafe { sector_erase_cnt.free() }
			}
			if page_crcs.cap > 0 {
				unsafe { page_crcs.free() }
			}
			programmed_pages.destroy()
			page_crc_valid.destroy()
		}
	}

	for i in 0 .. partitions.len {
		p := partitions[i]
		part_records << PartitionRecord{
			id:           p.id
			name:         clone_owned_name(p.name)
			start_sector: p.start_sector
			sector_count: p.sector_count
			access:       p.access
			checksum:     p.checksum
		}
	}
	programmed_pages = bitset.new_bit_set(total_pages_int) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bitset.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'flash page bitset overflow')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to initialize programmed_pages bitset')
	}
	page_crc_valid = bitset.new_bit_set(total_pages_int) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bitset.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'flash crc bitset overflow')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to initialize page_crc_valid bitset')
	}

	inst_id := next_flash_instance_id()!
	ok = true
	return FlashDevice{
		instance_id:      inst_id
		cfg:              cfg
		pages_per_sector: pages_per_sector
		total_pages:      total_pages
		total_bytes:      total_bytes
		data:             data
		partitions:       part_records
		sector_erase_cnt: sector_erase_cnt
		programmed_pages: programmed_pages
		page_crcs:        page_crcs
		page_crc_valid:   page_crc_valid
		valid:            true
	}
}

fn (f &FlashDevice) check_ready() ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized flash device')
	}
	if f.closed {
		return errors.new_literal(err_closed, .closed, 'flash device is closed')
	}
}

fn (f &FlashDevice) partition_index(part_id u32) !int {
	for i in 0 .. f.partitions.len {
		if f.partitions[i].id == part_id {
			return i
		}
	}
	return errors.new_literal(err_unknown_partition, .not_found, 'unknown partition id')
}

fn (f &FlashDevice) make_partition_view(rec PartitionRecord) PartitionView {
	return PartitionView{
		id:                      rec.id
		name:                    rec.name
		start_sector:            rec.start_sector
		sector_count:            rec.sector_count
		size_bytes:              u64(rec.sector_count) * u64(f.cfg.geometry.sector_size)
		page_count:              rec.sector_count * f.pages_per_sector
		access:                  rec.access
		checksum:                rec.checksum
		atomic_write_guaranteed: false
	}
}

// info returns geometry, policy, and non-atomic boundary metadata for f.
pub fn (f &FlashDevice) info() FlashInfo {
	if !f.valid {
		return FlashInfo{}
	}
	return FlashInfo{
		geometry:                f.cfg.geometry
		total_bytes:             f.total_bytes
		pages_per_sector:        f.pages_per_sector
		total_pages:             f.total_pages
		partition_count:         f.partitions.len
		durability:              f.cfg.durability
		program_policy:          f.cfg.program_policy
		wear_source:             f.cfg.wear_source
		atomic_write_guaranteed: false
	}
}

// partition_at returns a non-owning PartitionView at 0-based index, or none if invalid/out of bounds.
pub fn (f &FlashDevice) partition_at(index int) ?PartitionView {
	if !f.valid || index < 0 || index >= f.partitions.len {
		return none
	}
	return f.make_partition_view(f.partitions[index])
}

// find_partition returns a non-owning PartitionView for part_id, or none if absent or invalid.
// Total lookup; does not distinguish closed/invalid from absent.
pub fn (f &FlashDevice) find_partition(part_id u32) ?PartitionView {
	if !f.valid {
		return none
	}
	for i in 0 .. f.partitions.len {
		if f.partitions[i].id == part_id {
			return f.make_partition_view(f.partitions[i])
		}
	}
	return none
}

// read_page reads and CRC-verifies rel_page within part_id, returning an owned FlashPage.
pub fn (mut f FlashDevice) read_page(part_id u32, rel_page u32) !FlashPage {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	page_sz := int(f.cfg.geometry.page_size)
	part_pages := p.sector_count * f.pages_per_sector
	if rel_page >= part_pages {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page out of partition bounds')
	}

	mut buf := []u8{len: page_sz, cap: page_sz}
	mut ok := false
	defer {
		if !ok && buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	_ = f.read_into(part_id, rel_page, mut buf)!
	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	is_prog := bitset_test_safe(&f.programmed_pages, abs_page)
	has_crc := p.checksum == .crc32c && is_prog
	crc := if has_crc { f.page_crcs[abs_page] } else { u32(0) }
	ok = true
	return FlashPage{
		sector_index: p.start_sector + (rel_page / f.pages_per_sector)
		page_index:   rel_page
		offset_bytes: u64(abs_page) * u64(page_sz)
		checksum:     crc
		has_checksum: has_crc
		data:         buf
		valid:        true
	}
}

// read_into reads and CRC-verifies rel_page within part_id into caller-supplied dst (0 alloc).
// On CRC failure, dst is not mutated.
pub fn (mut f FlashDevice) read_into(part_id u32, rel_page u32, mut dst []u8) !int {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	page_sz := int(f.cfg.geometry.page_size)
	part_pages := p.sector_count * f.pages_per_sector
	if rel_page >= part_pages {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page out of partition bounds')
	}
	if dst.len < page_sz {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination buffer smaller than page_size')
	}

	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	byte_off := int(u64(abs_page) * u64(page_sz))

	f.read_ops++
	if f.has_fault && f.fault.kind == .io_read_error && f.read_ops >= f.fault.after_ops {
		if f.fault.lifetime == .one_shot {
			f.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_read_error fault')
	}

	mut has_corrupt := false
	mut corrupt_off := 0
	mut corrupt_mask := u8(0)
	if f.has_fault && f.fault.kind == .corrupt_byte && f.read_ops >= f.fault.after_ops {
		flt := f.fault
		if flt.lifetime == .one_shot {
			f.clear_fault()
		}
		if flt.corrupt_offset >= 0 && flt.corrupt_offset < page_sz {
			has_corrupt = true
			corrupt_off = flt.corrupt_offset
			corrupt_mask = flt.corrupt_mask
		}
	}

	mut actual_crc := u32(0)
	if !has_corrupt {
		actual_crc = pages.crc32c(f.data[byte_off..byte_off + page_sz])
	} else {
		f.data[byte_off + corrupt_off] ^= corrupt_mask
		actual_crc = pages.crc32c(f.data[byte_off..byte_off + page_sz])
		f.data[byte_off + corrupt_off] ^= corrupt_mask
	}

	is_prog := bitset_test_safe(&f.programmed_pages, abs_page)
	if p.checksum == .crc32c && is_prog {
		crc_ok := bitset_test_safe(&f.page_crc_valid, abs_page)
		if !crc_ok || actual_crc != f.page_crcs[abs_page] {
			return errors.new_literal(err_corrupt_page, .corrupt, 'page crc32c mismatch')
		}
	}

	for i in 0 .. page_sz {
		dst[i] = f.data[byte_off + i]
	}
	if has_corrupt {
		dst[corrupt_off] ^= corrupt_mask
	}
	return page_sz
}

// raw_page_bytes_into copies the raw unverified bytes of rel_page into dst without CRC
// verification (diagnostic inspection for torn-write and corruption tests).
pub fn (f &FlashDevice) raw_page_bytes_into(part_id u32, rel_page u32, mut dst []u8) !int {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	page_sz := int(f.cfg.geometry.page_size)
	part_pages := p.sector_count * f.pages_per_sector
	if rel_page >= part_pages {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page out of partition bounds')
	}
	if dst.len < page_sz {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination buffer smaller than page_size')
	}
	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	byte_off := int(u64(abs_page) * u64(page_sz))
	for i in 0 .. page_sz {
		dst[i] = f.data[byte_off + i]
	}
	return page_sz
}

// program_page writes an exact page_size slice respecting permissions and NOR erase rules.
pub fn (mut f FlashDevice) program_page(part_id u32, rel_page u32, data []u8) ! {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	page_sz := int(f.cfg.geometry.page_size)
	part_pages := p.sector_count * f.pages_per_sector
	if rel_page >= part_pages {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page out of partition bounds')
	}
	if data.len != page_sz {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'data length must equal page_size')
	}
	if p.access == .read_only {
		return errors.new_literal(err_permission_denied, .unsupported, 'partition is read_only')
	}
	if p.access == .append_only && rel_page != p.next_append_page {
		return errors.new_literal(err_permission_denied, .unsupported, 'append_only partition requires sequential page write')
	}

	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	byte_off := int(u64(abs_page) * u64(page_sz))

	if f.cfg.program_policy == .strict_erased_only {
		if bitset_test_safe(&f.programmed_pages, abs_page) {
			return errors.new_literal(err_not_erased, .conflict, 'page already programmed under strict_erased_only')
		}
		for i in 0 .. page_sz {
			if f.data[byte_off + i] != f.cfg.geometry.erased_byte {
				return errors.new_literal(err_not_erased, .conflict, 'page not erased')
			}
		}
	} else if f.cfg.program_policy == .nor_bit_clear_only {
		for i in 0 .. page_sz {
			if (f.data[byte_off + i] & data[i]) != data[i] {
				return errors.new_literal(err_not_erased, .conflict, 'cannot transition 0 bit to 1 without erase')
			}
		}
	}

	f.write_ops++
	if f.has_fault && (f.fault.kind == .io_write_error || f.fault.kind == .torn_write)
		&& f.write_ops >= f.fault.after_ops {
		flt := f.fault
		if flt.lifetime == .one_shot {
			f.clear_fault()
		}
		if flt.kind == .io_write_error {
			return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
		}
		n := if flt.torn_bytes < page_sz { flt.torn_bytes } else { page_sz }
		for i in 0 .. n {
			f.data[byte_off + i] = data[i]
		}
		f.programmed_pages.set(abs_page)!
		f.page_crc_valid.clear_bit(abs_page)!
		if p.access == .append_only {
			f.partitions[pidx].next_append_page++
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected torn_write fault')
	}

	for i in 0 .. page_sz {
		f.data[byte_off + i] = data[i]
	}
	f.programmed_pages.set(abs_page)!
	f.page_crcs[abs_page] = pages.crc32c(data)
	f.page_crc_valid.set(abs_page)!
	if p.access == .append_only {
		f.partitions[pidx].next_append_page++
	}
}

// program_aligned writes a sub-page slice within one page aligned to geometry.write_align
// (rel_offset and data.len must be non-zero multiples of write_align within one page).
pub fn (mut f FlashDevice) program_aligned(part_id u32, rel_offset u64, data []u8) ! {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	if data.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'data must not be empty')
	}
	align := u64(f.cfg.geometry.write_align)
	if rel_offset % align != 0 || u64(data.len) % align != 0 {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'offset and length must align to write_align')
	}
	part_bytes := u64(p.sector_count) * u64(f.cfg.geometry.sector_size)
	end_off := memory.checked_add_u64(rel_offset, u64(data.len)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'offset overflow')
	}
	if end_off > part_bytes {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'write exceeds partition bounds')
	}
	page_sz := u64(f.cfg.geometry.page_size)
	rel_page := u32(rel_offset / page_sz)
	last_page := u32((end_off - 1) / page_sz)
	if rel_page != last_page {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'program_aligned must stay within a single page')
	}
	if p.access == .read_only || p.access == .append_only {
		return errors.new_literal(err_permission_denied, .unsupported, 'program_aligned requires read_write partition')
	}

	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	page_byte_off := int(u64(abs_page) * page_sz)
	in_page_off := int(rel_offset % page_sz)

	// Never let a partial aligned write whitewash an already-corrupt CRC page.
	is_prog := bitset_test_safe(&f.programmed_pages, abs_page)
	if p.checksum == .crc32c && is_prog {
		crc_ok := bitset_test_safe(&f.page_crc_valid, abs_page)
		cur_crc := pages.crc32c(f.data[page_byte_off..page_byte_off + int(page_sz)])
		if !crc_ok || cur_crc != f.page_crcs[abs_page] {
			return errors.new_literal(err_corrupt_page, .corrupt, 'cannot align-program over corrupt page')
		}
	}

	if f.cfg.program_policy == .strict_erased_only {
		for i in 0 .. data.len {
			if f.data[page_byte_off + in_page_off + i] != f.cfg.geometry.erased_byte {
				return errors.new_literal(err_not_erased, .conflict, 'target bytes not erased')
			}
		}
	} else if f.cfg.program_policy == .nor_bit_clear_only {
		for i in 0 .. data.len {
			if (f.data[page_byte_off + in_page_off + i] & data[i]) != data[i] {
				return errors.new_literal(err_not_erased, .conflict, 'cannot transition 0 bit to 1 without erase')
			}
		}
	}

	f.write_ops++
	if f.has_fault && (f.fault.kind == .io_write_error || f.fault.kind == .torn_write)
		&& f.write_ops >= f.fault.after_ops {
		flt := f.fault
		if flt.lifetime == .one_shot {
			f.clear_fault()
		}
		if flt.kind == .io_write_error {
			return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
		}
		n := if flt.torn_bytes < data.len { flt.torn_bytes } else { data.len }
		for i in 0 .. n {
			f.data[page_byte_off + in_page_off + i] = data[i]
		}
		f.programmed_pages.set(abs_page)!
		f.page_crc_valid.clear_bit(abs_page)!
		return errors.new_literal(err_io_failed, .unavailable, 'injected torn_write fault')
	}

	for i in 0 .. data.len {
		f.data[page_byte_off + in_page_off + i] = data[i]
	}
	f.programmed_pages.set(abs_page)!
	f.page_crcs[abs_page] = pages.crc32c(f.data[page_byte_off..page_byte_off + int(page_sz)])
	f.page_crc_valid.set(abs_page)!
}

// erase_sector erases rel_sector in part_id, resetting bytes to erased_byte and updating wear.
pub fn (mut f FlashDevice) erase_sector(part_id u32, rel_sector u32) ! {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	if rel_sector >= p.sector_count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'sector out of partition bounds')
	}
	if p.access != .read_write {
		return errors.new_literal(err_permission_denied, .unsupported, 'erase_sector requires read_write partition')
	}
	abs_sector := p.start_sector + rel_sector
	if f.cfg.wear_limit_policy == .fail_on_worn_out
		&& f.sector_erase_cnt[abs_sector] >= f.cfg.geometry.max_erase_cycles {
		return errors.new_literal(err_worn_out, .limit_exceeded, 'sector erase limit reached')
	}
	if f.sector_erase_cnt[abs_sector] == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'sector erase counter overflow')
	}

	f.write_ops++
	if f.has_fault && f.fault.kind == .io_write_error && f.write_ops >= f.fault.after_ops {
		if f.fault.lifetime == .one_shot {
			f.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
	}

	sector_sz := int(f.cfg.geometry.sector_size)
	sector_off := int(u64(abs_sector) * u64(sector_sz))
	for i in 0 .. sector_sz {
		f.data[sector_off + i] = f.cfg.geometry.erased_byte
	}
	first_page := int(abs_sector * f.pages_per_sector)
	for i in 0 .. int(f.pages_per_sector) {
		abs_page := first_page + i
		f.programmed_pages.clear_bit(abs_page)!
		f.page_crc_valid.clear_bit(abs_page)!
		f.page_crcs[abs_page] = 0
	}
	f.sector_erase_cnt[abs_sector]++
}

// page_crc32c computes the RFC 3720 CRC32C digest of rel_page within part_id via storage.pages.
pub fn (f &FlashDevice) page_crc32c(part_id u32, rel_page u32) !u32 {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	part_pages := p.sector_count * f.pages_per_sector
	if rel_page >= part_pages {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page out of partition bounds')
	}
	page_sz := int(f.cfg.geometry.page_size)
	abs_page := int(p.start_sector * f.pages_per_sector + rel_page)
	byte_off := int(u64(abs_page) * u64(page_sz))
	return pages.crc32c(f.data[byte_off..byte_off + page_sz])
}

// wear_stats returns current erase wear statistics with explicit WearSource provenance.
pub fn (f &FlashDevice) wear_stats() WearStats {
	if !f.valid || f.sector_erase_cnt.len == 0 {
		return WearStats{}
	}
	mut total := u64(0)
	mut min_e := f.sector_erase_cnt[0]
	mut max_e := f.sector_erase_cnt[0]
	mut hottest := u32(0)
	mut worn := u32(0)
	for i in 0 .. f.sector_erase_cnt.len {
		c := f.sector_erase_cnt[i]
		total = if total > max_u64 - c { max_u64 } else { total + c }
		if c < min_e {
			min_e = c
		}
		if c > max_e {
			max_e = c
			hottest = u32(i)
		}
		if c >= f.cfg.geometry.max_erase_cycles {
			worn++
		}
	}
	return WearStats{
		source:            f.cfg.wear_source
		total_erases:      total
		min_sector_erases: min_e
		max_sector_erases: max_e
		hottest_sector:    hottest
		max_rated_cycles:  f.cfg.geometry.max_erase_cycles
		worn_out_sectors:  worn
	}
}

// sector_erases returns the exact erase counter for absolute sector index abs_sector.
pub fn (f &FlashDevice) sector_erases(abs_sector u32) !u64 {
	f.check_ready()!
	if abs_sector >= f.cfg.geometry.sector_count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'sector out of device bounds')
	}
	return f.sector_erase_cnt[abs_sector]
}

// inject_raw_bitflip flips bits at abs_byte_offset with xor_mask for corruption testing.
pub fn (mut f FlashDevice) inject_raw_bitflip(abs_byte_offset u64, xor_mask u8) ! {
	f.check_ready()!
	if abs_byte_offset >= f.total_bytes {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'byte offset out of device bounds')
	}
	f.data[int(abs_byte_offset)] ^= xor_mask
}

// set_fault installs a validated storage.pages.FaultSpec for deterministic fault testing.
pub fn (mut f FlashDevice) set_fault(spec pages.FaultSpec) ! {
	f.check_ready()!
	if spec.kind == .unset || spec.kind == .disk_full {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unsupported fault kind for flash')
	}
	spec.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fault spec')
	}
	f.has_fault = true
	f.fault = spec
	f.read_ops = 0
	f.write_ops = 0
	f.sync_ops = 0
}

// clear_fault disables any active fault injection specification.
pub fn (mut f FlashDevice) clear_fault() {
	f.has_fault = false
	f.fault = pages.FaultSpec{}
	f.read_ops = 0
	f.write_ops = 0
	f.sync_ops = 0
}

// sync executes an explicit sync boundary check (honoring io_sync_error faults).
pub fn (mut f FlashDevice) sync() ! {
	f.check_ready()!
	f.sync_ops++
	if f.has_fault && f.fault.kind == .io_sync_error && f.sync_ops >= f.fault.after_ops {
		if f.fault.lifetime == .one_shot {
			f.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_sync_error fault')
	}
}

// is_valid reports whether f is initialized and not destroyed.
pub fn (f &FlashDevice) is_valid() bool {
	return f.valid
}

// is_closed reports whether f has been closed.
pub fn (f &FlashDevice) is_closed() bool {
	return f.closed
}

// close transitions f to closed idempotently.
pub fn (mut f FlashDevice) close() ! {
	if !f.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized flash device')
	}
	f.closed = true
}

// destroy releases all flash buffers and metadata idempotently under -gc none.
pub fn (mut f FlashDevice) destroy() {
	for i in 0 .. f.partitions.len {
		if f.partitions[i].name.len > 0 {
			unsafe { f.partitions[i].name.free() }
		}
	}
	if f.partitions.cap > 0 {
		unsafe { f.partitions.free() }
	}
	if f.data.cap > 0 {
		unsafe { f.data.free() }
	}
	if f.sector_erase_cnt.cap > 0 {
		unsafe { f.sector_erase_cnt.free() }
	}
	if f.page_crcs.cap > 0 {
		unsafe { f.page_crcs.free() }
	}
	f.programmed_pages.destroy()
	f.page_crc_valid.destroy()
	f = FlashDevice{}
}
