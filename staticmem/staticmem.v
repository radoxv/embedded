// Module staticmem implements the V6 embedded.memory surface: fixed-capacity
// aligned StaticBuffer, zero-allocation BorrowedBuffer over caller storage,
// generational FixedPool[T], and permission/alignment-checked MemoryRegion.
// Named staticmem to avoid shadowing upstream radoxv/memory in V's module resolver.
// Layer 0: imports base.{errors,resources}, memory, memory.layout, collections.slots.
module staticmem

import base.errors
import base.resources
import collections.slots
import memory
import memory.layout

// Local stable error codes for module embedded.staticmem (80200..80299).
pub const err_invalid_config = 80201
pub const err_uninitialized = 80202
pub const err_out_of_bounds = 80203
pub const err_buffer_full = 80204
pub const err_permission_denied = 80205
pub const err_alignment_mismatch = 80206
pub const err_pool_exhausted = 80207
pub const err_stale_handle = 80208
pub const err_pool_mismatch = 80209
pub const err_overflow = 80210
pub const err_budget_exceeded = 80211
pub const err_invalid_handle = 80212

// RegionAccess declares explicit memory region permissions. Zero value .unset fails closed.
pub enum RegionAccess {
	unset
	read_only
	write_only
	read_write
	read_exec
}

// RegionKind classifies the target memory region domain. Zero value .unset fails closed.
pub enum RegionKind {
	unset
	sram
	flash_ro
	mmio
	dma_coherent
	backup_ram
}

// MemoryRegionConfig configures a validated MemoryRegion descriptor.
pub struct MemoryRegionConfig {
pub:
	base_addr  u64
	size_bytes u64
	align      u64
	access     RegionAccess
	kind       RegionKind
}

// MemoryRegion is a pure value descriptor enforcing bounds, permissions, and alignment.
// Zero value MemoryRegion{} is invalid (is_valid() == false). 0 heap allocations.
pub struct MemoryRegion {
	base   u64
	size   u64
	align  u64
	access RegionAccess
	kind   RegionKind
	valid  bool
}

// StaticBufferConfig configures an owned fixed-capacity aligned StaticBuffer.
pub struct StaticBufferConfig {
pub:
	capacity      int
	align         u64
	zero_on_clear bool
}

// StaticBuffer is a single-owner fixed-capacity aligned byte buffer backed by
// memory.AlignedBuffer[u8]. Allocates once at construction and never reallocates.
// Zero value StaticBuffer{} is invalid. Call destroy() idempotently under -gc none.
pub struct StaticBuffer {
mut:
	buf           memory.AlignedBuffer[u8]
	len_bytes     int
	cap_bytes     int
	align_bytes   u64
	zero_on_clear bool
	valid         bool
}

// BorrowedBuffer is a non-owning bounded byte cursor over caller-owned []u8 storage.
// Performs zero heap allocations at construction or use; has no destroy() method.
// Lifetime contract: caller must keep the backing slice exclusive and non-relocated
// for the entire lifetime of BorrowedBuffer; do not copy BorrowedBuffer to create
// aliasing mutable cursors over the same backing slice.
pub struct BorrowedBuffer {
mut:
	storage   []u8
	len_bytes int
	valid     bool
}

// FixedPoolConfig configures a fixed-capacity generational FixedPool[T].
// T must be a trivially copyable, non-owning value type (FixedPool does not run
// inner destructors on overwrite, release, or destroy).
// Permanent stale-handle invalidation holds strictly under WrapPolicy.retire_slot;
// WrapPolicy.wrap_nonzero permits generation reuse after max_generation releases.
pub struct FixedPoolConfig {
pub:
	capacity        int
	max_generation  u32
	wrap_policy     slots.WrapPolicy
	zero_on_release bool
}

// FixedPool[T] is a fixed-capacity generational slot pool backed by collections.slots.SlotMap[T].
// Exhaustion returns err_pool_exhausted without corrupting live slots.
// Single owner; call destroy() idempotently under -gc none.
pub struct FixedPool[T] {
mut:
	map_store slots.SlotMap[T]
	valid     bool
}

// new_memory_region constructs a validated MemoryRegion checking size, alignment, and overflow.
pub fn new_memory_region(cfg MemoryRegionConfig) !MemoryRegion {
	if cfg.size_bytes == 0 || cfg.access == .unset || cfg.kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid memory region config')
	}
	if !memory.is_power_of_two(cfg.align) || cfg.base_addr % cfg.align != 0 {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'memory region alignment mismatch')
	}
	_ := memory.checked_add_u64(cfg.base_addr, cfg.size_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'memory region address overflow')
	}
	return MemoryRegion{
		base:   cfg.base_addr
		size:   cfg.size_bytes
		align:  cfg.align
		access: cfg.access
		kind:   cfg.kind
		valid:  true
	}
}

// is_valid reports whether r was validly constructed.
pub fn (r MemoryRegion) is_valid() bool {
	return r.valid
}

// base_addr returns the aligned base address of r.
pub fn (r MemoryRegion) base_addr() u64 {
	return r.base
}

// size_bytes returns the byte span of r.
pub fn (r MemoryRegion) size_bytes() u64 {
	return r.size
}

// end_addr returns the checked exclusive end address (base_addr + size_bytes).
pub fn (r MemoryRegion) end_addr() u64 {
	if !r.valid {
		return 0
	}
	return memory.checked_add_u64(r.base, r.size) or {
		errors.destroy_error(err)
		return 0
	}
}

// alignment returns the power-of-two alignment of r.
pub fn (r MemoryRegion) alignment() u64 {
	return r.align
}

// access returns the declared RegionAccess permission policy.
pub fn (r MemoryRegion) access() RegionAccess {
	return r.access
}

// kind returns the declared RegionKind classification.
pub fn (r MemoryRegion) kind() RegionKind {
	return r.kind
}

// allows_read reports whether r grants read permission.
pub fn (r MemoryRegion) allows_read() bool {
	return r.valid && (r.access == .read_only || r.access == .read_write || r.access == .read_exec)
}

// allows_write reports whether r grants write permission.
pub fn (r MemoryRegion) allows_write() bool {
	return r.valid && (r.access == .write_only || r.access == .read_write)
}

// allows_exec reports whether r grants execute permission.
pub fn (r MemoryRegion) allows_exec() bool {
	return r.valid && r.access == .read_exec
}

// contains_range reports whether [offset, offset + len) lies within [0, r.size_bytes()].
pub fn (r MemoryRegion) contains_range(offset u64, len u64) bool {
	return r.valid && offset <= r.size && len <= r.size - offset
}

// validate_access checks bounds, permissions, and power-of-two alignment for a memory access.
pub fn (r MemoryRegion) validate_access(offset u64, len u64, req_access RegionAccess, req_align u64) ! {
	if !r.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'memory region is uninitialized')
	}
	if req_access == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'access policy is unset')
	}
	allowed := match req_access {
		.unset { false }
		.read_only { r.allows_read() }
		.write_only { r.allows_write() }
		.read_write { r.allows_read() && r.allows_write() }
		.read_exec { r.allows_read() && r.allows_exec() }
	}
	if !allowed {
		return errors.new_literal(err_permission_denied, .unsupported, 'memory region permission denied')
	}
	if !memory.is_power_of_two(req_align) {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'invalid access alignment')
	}
	if offset > r.size || len > r.size - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'memory region access out of bounds')
	}
	addr := memory.checked_add_u64(r.base, offset) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'memory region address overflow')
	}
	if addr % req_align != 0 {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'access alignment mismatch')
	}
}

// overlaps reports whether r and other intersect as half-open address ranges.
pub fn (r MemoryRegion) overlaps(other MemoryRegion) bool {
	return r.valid && other.valid && r.base < other.end_addr() && other.base < r.end_addr()
}

// subregion derives a validated child MemoryRegion strictly contained within r.
pub fn (r MemoryRegion) subregion(offset u64, len u64, align u64) !MemoryRegion {
	if !r.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'memory region is uninitialized')
	}
	if len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'subregion length must be positive')
	}
	if !r.contains_range(offset, len) {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'subregion out of bounds')
	}
	if !memory.is_power_of_two(align) {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'invalid subregion alignment')
	}
	sub_base := memory.checked_add_u64(r.base, offset) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'subregion address overflow')
	}
	if sub_base % align != 0 {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'subregion alignment mismatch')
	}
	return MemoryRegion{
		base:   sub_base
		size:   len
		align:  align
		access: r.access
		kind:   r.kind
		valid:  true
	}
}

// validate_layout computes a memory.layout.Layout for fields and checks that it fits region.
pub fn validate_layout(fields []layout.FieldSpec, region MemoryRegion) !layout.Layout {
	if !region.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'memory region is uninitialized')
	}
	mut lay := layout.compute_layout(fields) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == layout.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'layout size overflow')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid layout fields')
	}
	if region.align < lay.alignment() {
		lay.destroy()
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'region alignment smaller than layout alignment')
	}
	if lay.size_bytes() > region.size {
		lay.destroy()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'layout exceeds region size')
	}
	return lay
}

fn translate_memory_alloc_err(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	return match code {
		memory.err_limit_exceeded, resources.err_limit_exceeded {
			errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget exceeded')
		}
		memory.err_overflow, resources.err_overflow {
			errors.new_literal(err_overflow, .invalid_input, 'allocation size overflow')
		}
		memory.err_invalid_alignment {
			errors.new_literal(err_alignment_mismatch, .invalid_input, 'invalid alignment')
		}
		else {
			errors.new_literal(err_invalid_config, .invalid_input, 'static buffer allocation failed')
		}
	}
}

// new_static_buffer allocates an aligned fixed-capacity StaticBuffer once.
pub fn new_static_buffer(cfg StaticBufferConfig) !StaticBuffer {
	if cfg.capacity <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'static buffer capacity must be positive')
	}
	if !memory.is_power_of_two(cfg.align) || cfg.align > memory.max_alignment {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'invalid static buffer alignment')
	}
	buf := memory.aligned[u8](cfg.capacity, cfg.align) or {
		return translate_memory_alloc_err(err)
	}
	return StaticBuffer{
		buf:           buf
		len_bytes:     0
		cap_bytes:     cfg.capacity
		align_bytes:   cfg.align
		zero_on_clear: cfg.zero_on_clear
		valid:         true
	}
}

// new_static_buffer_with_budget allocates a StaticBuffer reserving bytes from budget.
pub fn new_static_buffer_with_budget(cfg StaticBufferConfig, mut budget resources.Budget) !StaticBuffer {
	if cfg.capacity <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'static buffer capacity must be positive')
	}
	if !memory.is_power_of_two(cfg.align) || cfg.align > memory.max_alignment {
		return errors.new_literal(err_alignment_mismatch, .invalid_input, 'invalid static buffer alignment')
	}
	buf := memory.aligned_with_budget[u8](cfg.capacity, cfg.align, mut budget) or {
		return translate_memory_alloc_err(err)
	}
	return StaticBuffer{
		buf:           buf
		len_bytes:     0
		cap_bytes:     cfg.capacity
		align_bytes:   cfg.align
		zero_on_clear: cfg.zero_on_clear
		valid:         true
	}
}

// is_valid reports whether b is initialized and not destroyed.
pub fn (b &StaticBuffer) is_valid() bool {
	return b.valid
}

// len returns the current written byte length (0 if invalid).
pub fn (b &StaticBuffer) len() int {
	return if b.valid { b.len_bytes } else { 0 }
}

// cap returns the fixed capacity in bytes (0 if invalid).
pub fn (b &StaticBuffer) cap() int {
	return if b.valid { b.cap_bytes } else { 0 }
}

// remaining returns available writable capacity in bytes (0 if invalid).
pub fn (b &StaticBuffer) remaining() int {
	return if b.valid { b.cap_bytes - b.len_bytes } else { 0 }
}

// alignment returns the power-of-two backing alignment in bytes (0 if invalid).
pub fn (b &StaticBuffer) alignment() u64 {
	return if b.valid { b.align_bytes } else { 0 }
}

// is_empty reports whether b has zero written bytes.
pub fn (b &StaticBuffer) is_empty() bool {
	return !b.valid || b.len_bytes == 0
}

// is_full reports whether b is valid and has zero remaining capacity.
pub fn (b &StaticBuffer) is_full() bool {
	return b.valid && b.len_bytes >= b.cap_bytes
}

// append atomically appends data to b, failing with err_buffer_full if data.len > remaining().
pub fn (mut b StaticBuffer) append(data []u8) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	if data.len == 0 {
		return 0
	}
	if data.len > b.cap_bytes - b.len_bytes {
		return errors.new_literal(err_buffer_full, .limit_exceeded, 'static buffer full')
	}
	for i in 0 .. data.len {
		b.buf.set(b.len_bytes + i, data[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'static buffer write out of bounds')
		}
	}
	b.len_bytes += data.len
	return data.len
}

// write_at writes data at offset <= len() without leaving uninitialized holes.
pub fn (mut b StaticBuffer) write_at(offset int, data []u8) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	if offset < 0 || offset > b.len_bytes || data.len > b.cap_bytes - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'write_at out of bounds')
	}
	if data.len == 0 {
		return 0
	}
	src_view := unsafe {
		memory.unsafe_view_from_ptr[u8](data.data, data.len, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid source slice')
		}
	}
	mut dst_view := b.buf.mut_view(offset, offset + data.len) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'write_at out of bounds')
	}
	written := dst_view.copy_from(src_view, .allow_overlap) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'write_at copy failed')
	}
	if offset + data.len > b.len_bytes {
		b.len_bytes = offset + data.len
	}
	return written
}

// read_at copies dst.len bytes starting at offset within [0, len()) into dst.
pub fn (b &StaticBuffer) read_at(offset int, mut dst []u8) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	if offset < 0 || offset > b.len_bytes || dst.len > b.len_bytes - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at out of bounds')
	}
	if dst.len == 0 {
		return 0
	}
	src_view := b.buf.view(offset, offset + dst.len) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at out of bounds')
	}
	mut dst_view := unsafe {
		memory.unsafe_mut_view_from_ptr[u8](dst.data, dst.len, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid destination slice')
		}
	}
	copied := src_view.copy_into(mut dst_view, .allow_overlap) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at copy failed')
	}
	return copied
}

// copy_into copies all len() bytes of b into dst according to memory.AliasPolicy.
pub fn (b &StaticBuffer) copy_into(mut dst []u8, policy memory.AliasPolicy) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	if policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'alias policy is unset')
	}
	if dst.len < b.len_bytes {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination slice too small')
	}
	if b.len_bytes == 0 {
		return 0
	}
	src_view := b.buf.view(0, b.len_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'view out of bounds')
	}
	mut dst_view := unsafe {
		memory.unsafe_mut_view_from_ptr[u8](dst.data, b.len_bytes, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid destination slice')
		}
	}
	copied := src_view.copy_into(mut dst_view, policy) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == memory.err_overlap_denied {
			return errors.new_literal(err_invalid_config, .invalid_input, 'overlapping copy denied by alias policy')
		}
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'copy failed')
	}
	return copied
}

// as_view returns a non-owning read-only memory.View[u8] over the written prefix [0..len()).
pub fn (b &StaticBuffer) as_view() !memory.View[u8] {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	return b.buf.view(0, b.len_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'view out of bounds')
	}
}

// as_mut_view returns a non-owning mutable memory.MutView[u8] over the written prefix [0..len()).
pub fn (mut b StaticBuffer) as_mut_view() !memory.MutView[u8] {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'static buffer is uninitialized')
	}
	return b.buf.mut_view(0, b.len_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'mut_view out of bounds')
	}
}

// clear resets len() to 0, zeroizing backing storage when zero_on_clear is true.
pub fn (mut b StaticBuffer) clear() {
	if b.valid {
		if b.zero_on_clear {
			b.buf.zeroize() or { errors.destroy_error(err) }
		}
		b.len_bytes = 0
	}
}

// destroy releases backing storage idempotently under -gc none.
pub fn (mut b StaticBuffer) destroy() {
	if b.valid && b.zero_on_clear {
		b.buf.zeroize() or { errors.destroy_error(err) }
	}
	b.buf.destroy()
	b = StaticBuffer{}
}

// new_borrowed_buffer wraps caller-owned storage without heap allocation.
pub fn new_borrowed_buffer(mut storage []u8) !BorrowedBuffer {
	if storage.len <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'borrowed storage must be non-empty')
	}
	return BorrowedBuffer{
		storage:   storage
		len_bytes: 0
		valid:     true
	}
}

// is_valid reports whether b wraps a non-empty caller buffer.
pub fn (b &BorrowedBuffer) is_valid() bool {
	return b.valid
}

// len returns the current written byte length.
pub fn (b &BorrowedBuffer) len() int {
	return if b.valid { b.len_bytes } else { 0 }
}

// cap returns the fixed capacity of the borrowed backing slice.
pub fn (b &BorrowedBuffer) cap() int {
	return if b.valid { b.storage.len } else { 0 }
}

// remaining returns remaining writable capacity in bytes.
pub fn (b &BorrowedBuffer) remaining() int {
	return if b.valid { b.storage.len - b.len_bytes } else { 0 }
}

// append atomically appends data into the borrowed slice, failing with err_buffer_full when full.
pub fn (mut b BorrowedBuffer) append(data []u8) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'borrowed buffer is uninitialized')
	}
	if data.len == 0 {
		return 0
	}
	if data.len > b.storage.len - b.len_bytes {
		return errors.new_literal(err_buffer_full, .limit_exceeded, 'borrowed buffer full')
	}
	src_view := unsafe {
		memory.unsafe_view_from_ptr[u8](data.data, data.len, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid source slice')
		}
	}
	mut dst_view := unsafe {
		memory.unsafe_mut_view_from_ptr[u8](&u8(b.storage.data) + b.len_bytes, data.len,
			1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'borrowed buffer write out of bounds')
		}
	}
	written := src_view.copy_into(mut dst_view, .allow_overlap) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'borrowed buffer append failed')
	}
	b.len_bytes += written
	return written
}

// read_at copies dst.len bytes starting at offset within [0, len()) into dst.
pub fn (b &BorrowedBuffer) read_at(offset int, mut dst []u8) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'borrowed buffer is uninitialized')
	}
	if offset < 0 || offset > b.len_bytes || dst.len > b.len_bytes - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at out of bounds')
	}
	if dst.len == 0 {
		return 0
	}
	src_view := unsafe {
		memory.unsafe_view_from_ptr[u8](&u8(b.storage.data) + offset, dst.len, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at out of bounds')
		}
	}
	mut dst_view := unsafe {
		memory.unsafe_mut_view_from_ptr[u8](dst.data, dst.len, 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid destination slice')
		}
	}
	copied := src_view.copy_into(mut dst_view, .allow_overlap) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_at copy failed')
	}
	return copied
}

// clear resets len() to 0, optionally zeroizing the borrowed storage.
pub fn (mut b BorrowedBuffer) clear(zeroize bool) {
	if b.valid {
		if zeroize {
			memory.zeroize_bytes(mut b.storage)
		}
		b.len_bytes = 0
	}
}

fn translate_slots_err(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	return match code {
		slots.err_exhausted {
			errors.new_literal(err_pool_exhausted, .limit_exceeded, 'fixed pool exhausted')
		}
		slots.err_invalid_handle {
			errors.new_literal(err_invalid_handle, .invalid_input, 'invalid pool handle')
		}
		slots.err_store_mismatch {
			errors.new_literal(err_pool_mismatch, .conflict, 'handle belongs to different pool')
		}
		slots.err_stale_handle {
			errors.new_literal(err_stale_handle, .conflict, 'stale pool handle')
		}
		slots.err_uninitialized {
			errors.new_literal(err_uninitialized, .invalid_input, 'fixed pool is uninitialized')
		}
		slots.err_overflow {
			errors.new_literal(err_overflow, .invalid_input, 'fixed pool overflow')
		}
		else {
			errors.new_literal(err_invalid_config, .invalid_input, 'fixed pool error')
		}
	}
}

// new_fixed_pool constructs a fixed-capacity generational FixedPool[T].
pub fn new_fixed_pool[T](cfg FixedPoolConfig) !FixedPool[T] {
	if cfg.capacity <= 0 || cfg.max_generation == 0 || cfg.wrap_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fixed pool config')
	}
	m := slots.new_slot_map[T](slots.SlotMapConfig{
		capacity:       cfg.capacity
		max_generation: cfg.max_generation
		wrap_policy:    cfg.wrap_policy
		zero_on_remove: cfg.zero_on_release
	}) or { return translate_slots_err(err) }
	return FixedPool[T]{
		map_store: m
		valid:     true
	}
}

// acquire checks out a slot initialized with initial, returning a generational slots.Handle.
pub fn (mut p FixedPool[T]) acquire(initial T) !slots.Handle {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'fixed pool is uninitialized')
	}
	return p.map_store.insert(initial) or { return translate_slots_err(err) }
}

// get returns the value stored at live handle h.
pub fn (p &FixedPool[T]) get(h slots.Handle) !T {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'fixed pool is uninitialized')
	}
	return p.map_store.get_checked(h) or { return translate_slots_err(err) }
}

// set overwrites the value stored at live handle h.
pub fn (mut p FixedPool[T]) set(h slots.Handle, val T) ! {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'fixed pool is uninitialized')
	}
	p.map_store.replace(h, val) or { return translate_slots_err(err) }
}

// release returns the value at live handle h and immediately invalidates h.
pub fn (mut p FixedPool[T]) release(h slots.Handle) !T {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'fixed pool is uninitialized')
	}
	return p.map_store.remove(h) or { return translate_slots_err(err) }
}

// contains reports whether h is currently live in p.
pub fn (p &FixedPool[T]) contains(h slots.Handle) bool {
	return p.valid && p.map_store.contains(h)
}

// len returns the number of currently occupied slots.
pub fn (p &FixedPool[T]) len() int {
	return if p.valid { p.map_store.len() } else { 0 }
}

// cap returns the fixed slot capacity of p.
pub fn (p &FixedPool[T]) cap() int {
	return if p.valid { p.map_store.cap() } else { 0 }
}

// available returns the exact number of currently free (non-retired) slots.
// Conservation law: len() + available() + retired() == cap().
pub fn (p &FixedPool[T]) available() int {
	return if p.valid { p.map_store.free_count() } else { 0 }
}

// retired returns the number of permanently retired slots (under WrapPolicy.retire_slot).
pub fn (p &FixedPool[T]) retired() int {
	return if p.valid { p.map_store.retired_count() } else { 0 }
}

// is_full reports whether p has zero free slots (all slots are live or retired).
pub fn (p &FixedPool[T]) is_full() bool {
	return p.valid && p.available() == 0
}

// is_valid reports whether p is initialized and not destroyed.
pub fn (p &FixedPool[T]) is_valid() bool {
	return p.valid
}

// destroy releases pool backing storage idempotently under -gc none.
pub fn (mut p FixedPool[T]) destroy() {
	p.map_store.destroy()
	p = FixedPool[T]{}
}
