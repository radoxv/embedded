// Wear-leveled circular append-only FlashLog over NOR FlashDevice partitions (AD-69).
//
// Architectural invariants:
// - One self-framed record per flash page so a torn_write on page k never corrupts or
//   invalidates out-of-band CRC metadata of already-committed records in pages 0..k-1.
// - In-band record layout (28-byte fixed overhead, requires page_size >= 32, erased_byte == 0xff):
//     [0..4)             magic        = 0x464C4F47 ("FLOG" LE)
//     [4..8)             version      = 0x00000001 (LE)
//     [8..16)            seq          = monotonic u64 >= 1 (LE)
//     [16..20)           payload_len  = u32 <= page_size - 28 (LE)
//     [20..20+len)       payload      = raw user bytes
//     [20+len..psz-8)    padding      = 0x00 bytes
//     [psz-8..psz-4)     crc32c       = RFC 3720 CRC32C (storage.pages.crc32c -> kernels.bits.crc32c)
//                                       over page[0..psz-8] || commit_magic || part_id_le
//     [psz-4..psz)       commit_magic = 0x434F4D54 ("COMT" LE, byte[psz-1] = 0x43 != 0xff)
// - Because byte[psz-1] != 0xff, ANY torn_write prefix 1..psz-1 fails commit_magic deterministically.
// - Zero-allocation hot paths after open_flash_log: append, read_*_into (via raw_page_bytes_into),
//   and recover() all reuse pre-allocated page and index buffers.
// - Explicit circular sector-erase rotation across >= 2 sectors: never erases the sector
//   containing the latest committed record, achieving erase skew <= 1 across uniform rotations.
module flash

import base.errors
import storage.pages

// Local stable error codes for circular FlashLog operations (80700..80799).
pub const err_record_too_large = 80714
pub const err_record_not_found = 80715
pub const err_log_empty = 80716
pub const err_device_mismatch = 80717

const log_header_bytes = 20
const log_trailer_bytes = 8
const log_overhead_bytes = log_header_bytes + log_trailer_bytes
const log_magic = u32(0x464c4f47)
const log_version = u32(0x00000001)
const log_commit_magic = u32(0x434f4d54)

// LogSyncPolicy controls when FlashLog invokes FlashDevice.sync().
// Zero value .unset fails closed.
pub enum LogSyncPolicy {
	unset
	no_sync
	sync_on_append
	sync_on_sector_rotate
}

// FlashLogConfig explicitly configures a circular FlashLog over one read_write partition.
pub struct FlashLogConfig {
pub:
	partition_id u32
	sync_policy  LogSyncPolicy
}

// LogRecordInfo describes a decoded or appended log record without heap allocation.
pub struct LogRecordInfo {
pub:
	seq         u64
	payload_len int
	rel_sector  u32
	rel_page    u32
	crc32c      u32
}

// RecoveryReport summarizes the outcome of scanning all partition pages via raw_page_bytes_into.
pub struct RecoveryReport {
pub:
	valid_records      int
	corrupt_pages      u32
	erased_pages       u32
	oldest_seq         u64
	latest_seq         u64
	write_sector       u32
	write_page         u32
	sector_needs_erase bool
}

struct DecodedHeader {
	seq         u64
	payload_len int
	crc32c      u32
	status      u8 // 0 = erased, 1 = valid, 2 = corrupt
}

// FlashLog manages a wear-leveled circular append-only record log over a read_write
// FlashDevice partition. Single owner; call destroy() idempotently under -gc none.
pub struct FlashLog {
mut:
	device_id           u64
	part_id             u32
	start_sector        u32
	sector_count        u32
	pages_per_sector    u32
	page_size           int
	total_pages         int
	sync_policy         LogSyncPolicy
	part_id_buf         []u8
	scratch_page        []u8
	slot_seq            []u64
	slot_len            []u32
	ordered_pages       []u32
	live_head           int
	live_count          int
	next_seq            u64
	write_sector        u32
	write_page          u32
	sector_needs_erase  bool
	latest_sector       u32
	has_latest          bool
	sync_uncertain      bool
	pending_rotate_sync bool
	rotations           u64
	// Pre-allocated recovery scratch & shadow buffers (0 heap allocs and error-atomic recover()).
	rec_slot_seq      []u64
	rec_slot_len      []u32
	rec_ordered_pages []u32
	sec_valid_cnt     []u32
	sec_corrupt_cnt   []u32
	sec_erased_cnt    []u32
	sec_last_non_eras []int
	valid             bool
}

// partition_wear_stats returns erase wear statistics scoped strictly to part_id's sectors.
pub fn (f &FlashDevice) partition_wear_stats(part_id u32) !WearStats {
	f.check_ready()!
	pidx := f.partition_index(part_id)!
	p := f.partitions[pidx]
	first := int(p.start_sector)
	cnt := int(p.sector_count)
	mut total := u64(0)
	mut min_e := f.sector_erase_cnt[first]
	mut max_e := f.sector_erase_cnt[first]
	mut hottest := p.start_sector
	mut worn := u32(0)
	for i in 0 .. cnt {
		abs_sec := first + i
		c := f.sector_erase_cnt[abs_sec]
		total = if total > max_u64 - c { max_u64 } else { total + c }
		if c < min_e {
			min_e = c
		}
		if c > max_e {
			max_e = c
			hottest = u32(abs_sec)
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

@[inline]
fn put_u32_le(mut buf []u8, off int, v u32) {
	buf[off] = u8(v & 0xff)
	buf[off + 1] = u8((v >> 8) & 0xff)
	buf[off + 2] = u8((v >> 16) & 0xff)
	buf[off + 3] = u8((v >> 24) & 0xff)
}

@[inline]
fn get_u32_le(buf []u8, off int) u32 {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

@[inline]
fn put_u64_le(mut buf []u8, off int, v u64) {
	put_u32_le(mut buf, off, u32(v & u64(0xffffffff)))
	put_u32_le(mut buf, off + 4, u32((v >> 32) & u64(0xffffffff)))
}

@[inline]
fn get_u64_le(buf []u8, off int) u64 {
	lo := u64(get_u32_le(buf, off))
	hi := u64(get_u32_le(buf, off + 4))
	return lo | (hi << 32)
}

fn compute_record_crc32c(page []u8, page_size int, part_id_buf []u8) u32 {
	// Include [0..page_size-8), commit_magic [page_size-4..page_size), and part_id LE.
	mut st := pages.crc32c_init()
	st = pages.crc32c_update(st, page[0..page_size - log_trailer_bytes])
	st = pages.crc32c_update(st, page[page_size - 4..page_size])
	st = pages.crc32c_update(st, part_id_buf)
	return pages.crc32c_finalize(st)
}

fn is_page_erased(page []u8, page_size int) bool {
	for i in 0 .. page_size {
		if page[i] != 0xff {
			return false
		}
	}
	return true
}

fn decode_page_record(page []u8, page_size int, part_id_buf []u8) DecodedHeader {
	if is_page_erased(page, page_size) {
		return DecodedHeader{
			status: 0
		}
	}
	// Commit trailer sits at the very end of the page; any torn write 1..page_size-1
	// leaves byte[page_size-1] == 0xff != 0x43 and fails deterministically here.
	if get_u32_le(page, page_size - 4) != log_commit_magic {
		return DecodedHeader{
			status: 2
		}
	}
	if get_u32_le(page, 0) != log_magic || get_u32_le(page, 4) != log_version {
		return DecodedHeader{
			status: 2
		}
	}
	seq := get_u64_le(page, 8)
	if seq == 0 {
		return DecodedHeader{
			status: 2
		}
	}
	max_payload := page_size - log_overhead_bytes
	plen_u32 := get_u32_le(page, 16)
	if plen_u32 > u32(max_payload) {
		return DecodedHeader{
			status: 2
		}
	}
	plen := int(plen_u32)
	// Verify zero padding region so crafted payloads cannot smuggle unverified bytes.
	for i in (log_header_bytes + plen) .. (page_size - log_trailer_bytes) {
		if page[i] != 0 {
			return DecodedHeader{
				status: 2
			}
		}
	}
	stored_crc := get_u32_le(page, page_size - log_trailer_bytes)
	actual_crc := compute_record_crc32c(page, page_size, part_id_buf)
	if stored_crc != actual_crc {
		return DecodedHeader{
			status: 2
		}
	}
	return DecodedHeader{
		seq:         seq
		payload_len: plen
		crc32c:      stored_crc
		status:      1
	}
}

fn encode_page_record(mut page []u8, page_size int, part_id_buf []u8, seq u64, payload []u8) u32 {
	put_u32_le(mut page, 0, log_magic)
	put_u32_le(mut page, 4, log_version)
	put_u64_le(mut page, 8, seq)
	put_u32_le(mut page, 16, u32(payload.len))
	for i in 0 .. payload.len {
		page[log_header_bytes + i] = payload[i]
	}
	pad_start := log_header_bytes + payload.len
	pad_end := page_size - log_trailer_bytes
	for i in pad_start .. pad_end {
		page[i] = 0
	}
	put_u32_le(mut page, page_size - 4, log_commit_magic)
	crc := compute_record_crc32c(page, page_size, part_id_buf)
	put_u32_le(mut page, page_size - log_trailer_bytes, crc)
	return crc
}

// open_flash_log validates dev and partition cfg, allocates fixed working buffers once,
// and runs initial recovery over the partition's existing flash contents.
pub fn open_flash_log(dev &FlashDevice, cfg FlashLogConfig) !FlashLog {
	if cfg.sync_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sync_policy must be set')
	}
	if dev == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'nil flash device')
	}
	dev.check_ready()!
	inf := dev.info()
	if inf.geometry.erased_byte != 0xff {
		return errors.new_literal(err_invalid_config, .invalid_input, 'flash log requires NOR erased_byte == 0xff')
	}
	if inf.geometry.page_size < 32 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'flash log requires page_size >= 32')
	}
	pv := dev.find_partition(cfg.partition_id) or {
		return errors.new_literal(err_unknown_partition, .not_found, 'unknown partition id')
	}
	if pv.access != .read_write {
		return errors.new_literal(err_permission_denied, .unsupported, 'flash log requires read_write partition')
	}
	if pv.sector_count < 2 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'flash log requires at least 2 sectors for crash-safe rotation')
	}

	page_sz := int(inf.geometry.page_size)
	total_pages := int(pv.page_count)
	sec_cnt := int(pv.sector_count)

	mut ok := false
	mut part_id_buf := []u8{len: 4, cap: 4}
	put_u32_le(mut part_id_buf, 0, cfg.partition_id)
	mut scratch_page := []u8{len: page_sz, cap: page_sz}
	mut slot_seq := []u64{len: total_pages, cap: total_pages}
	mut slot_len := []u32{len: total_pages, cap: total_pages}
	mut ordered_pages := []u32{len: total_pages, cap: total_pages}
	mut rec_slot_seq := []u64{len: total_pages, cap: total_pages}
	mut rec_slot_len := []u32{len: total_pages, cap: total_pages}
	mut rec_ordered_pages := []u32{len: total_pages, cap: total_pages}
	mut sec_valid_cnt := []u32{len: sec_cnt, cap: sec_cnt}
	mut sec_corrupt_cnt := []u32{len: sec_cnt, cap: sec_cnt}
	mut sec_erased_cnt := []u32{len: sec_cnt, cap: sec_cnt}
	mut sec_last_non_eras := []int{len: sec_cnt, cap: sec_cnt, init: -1}
	defer {
		if !ok {
			if part_id_buf.cap > 0 {
				unsafe { part_id_buf.free() }
			}
			if scratch_page.cap > 0 {
				unsafe { scratch_page.free() }
			}
			if slot_seq.cap > 0 {
				unsafe { slot_seq.free() }
			}
			if slot_len.cap > 0 {
				unsafe { slot_len.free() }
			}
			if ordered_pages.cap > 0 {
				unsafe { ordered_pages.free() }
			}
			if rec_slot_seq.cap > 0 {
				unsafe { rec_slot_seq.free() }
			}
			if rec_slot_len.cap > 0 {
				unsafe { rec_slot_len.free() }
			}
			if rec_ordered_pages.cap > 0 {
				unsafe { rec_ordered_pages.free() }
			}
			if sec_valid_cnt.cap > 0 {
				unsafe { sec_valid_cnt.free() }
			}
			if sec_corrupt_cnt.cap > 0 {
				unsafe { sec_corrupt_cnt.free() }
			}
			if sec_erased_cnt.cap > 0 {
				unsafe { sec_erased_cnt.free() }
			}
			if sec_last_non_eras.cap > 0 {
				unsafe { sec_last_non_eras.free() }
			}
		}
	}

	mut fl := FlashLog{
		device_id:         dev.instance_id
		part_id:           cfg.partition_id
		start_sector:      pv.start_sector
		sector_count:      pv.sector_count
		pages_per_sector:  inf.pages_per_sector
		page_size:         page_sz
		total_pages:       total_pages
		sync_policy:       cfg.sync_policy
		part_id_buf:       part_id_buf
		scratch_page:      scratch_page
		slot_seq:          slot_seq
		slot_len:          slot_len
		ordered_pages:     ordered_pages
		next_seq:          1
		rec_slot_seq:      rec_slot_seq
		rec_slot_len:      rec_slot_len
		rec_ordered_pages: rec_ordered_pages
		sec_valid_cnt:     sec_valid_cnt
		sec_corrupt_cnt:   sec_corrupt_cnt
		sec_erased_cnt:    sec_erased_cnt
		sec_last_non_eras: sec_last_non_eras
		valid:             true
	}
	_ = fl.recover(dev)!
	ok = true
	return fl
}

fn (l &FlashLog) check_device(dev &FlashDevice) ! {
	if !l.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized flash log')
	}
	if dev == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'nil flash device')
	}
	dev.check_ready()!
	if dev.instance_id == 0 || dev.instance_id != l.device_id {
		return errors.new_literal(err_device_mismatch, .conflict, 'flash device instance mismatch')
	}
	inf := dev.info()
	if int(inf.geometry.page_size) != l.page_size || inf.pages_per_sector != l.pages_per_sector
		|| inf.geometry.erased_byte != 0xff {
		return errors.new_literal(err_device_mismatch, .conflict, 'flash device geometry mismatch')
	}
	pv := dev.find_partition(l.part_id) or {
		return errors.new_literal(err_device_mismatch, .conflict, 'flash log partition missing on device')
	}
	if pv.start_sector != l.start_sector || pv.sector_count != l.sector_count
		|| pv.access != .read_write {
		return errors.new_literal(err_device_mismatch, .conflict, 'flash log partition layout mismatch')
	}
}

fn sift_down_by_seq(mut pages_arr []u32, seqs []u64, start int, end int) {
	mut root := start
	for {
		child := root * 2 + 1
		if child > end {
			break
		}
		mut swap_idx := root
		if seqs[int(pages_arr[swap_idx])] < seqs[int(pages_arr[child])] {
			swap_idx = child
		}
		if child + 1 <= end && seqs[int(pages_arr[swap_idx])] < seqs[int(pages_arr[child + 1])] {
			swap_idx = child + 1
		}
		if swap_idx == root {
			return
		}
		tmp := pages_arr[root]
		pages_arr[root] = pages_arr[swap_idx]
		pages_arr[swap_idx] = tmp
		root = swap_idx
	}
}

fn sort_pages_by_seq_inplace(mut pages_arr []u32, count int, seqs []u64) {
	if count <= 1 {
		return
	}
	mut start := (count - 2) / 2
	for {
		sift_down_by_seq(mut pages_arr, seqs, start, count - 1)
		if start == 0 {
			break
		}
		start--
	}
	mut end := count - 1
	for end > 0 {
		tmp := pages_arr[end]
		pages_arr[end] = pages_arr[0]
		pages_arr[0] = tmp
		end--
		sift_down_by_seq(mut pages_arr, seqs, 0, end)
	}
}

// recover scans every page in the log partition via raw_page_bytes_into (0 alloc),
// discards torn/corrupt pages, rebuilds the monotonic live record index atomically
// (leaving live state untouched on error), and positions the wear-leveled write cursor
// without ever targeting the sector holding latest_seq. Does not clear is_sync_uncertain()
// because recovery only reads flash without executing FlashDevice.sync().
pub fn (mut l FlashLog) recover(dev &FlashDevice) !RecoveryReport {
	l.check_device(dev)!

	sec_cnt := int(l.sector_count)
	pps := int(l.pages_per_sector)
	for s in 0 .. sec_cnt {
		l.sec_valid_cnt[s] = 0
		l.sec_corrupt_cnt[s] = 0
		l.sec_erased_cnt[s] = 0
		l.sec_last_non_eras[s] = -1
	}
	for p in 0 .. l.total_pages {
		l.rec_slot_seq[p] = 0
		l.rec_slot_len[p] = 0
	}

	mut valid_count := 0
	mut corrupt_pages := u32(0)
	mut erased_pages := u32(0)
	mut max_seq := u64(0)
	mut max_s := u32(0)

	for s in 0 .. sec_cnt {
		for p in 0 .. pps {
			rel_page := u32(s * pps + p)
			abs_page := int((l.start_sector + u32(s)) * l.pages_per_sector + u32(p))
			_ = dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page)!
			dec := decode_page_record(l.scratch_page, l.page_size, l.part_id_buf)
			if dec.status == 0 {
				is_prog := bitset_test_safe(&dev.programmed_pages, abs_page)
				if is_prog && dev.cfg.program_policy == .strict_erased_only {
					// A 0-byte torn_write left 0xff bytes while marking the page programmed;
					// treat as dirty so strict_erased_only never retries programming in place.
					l.sec_corrupt_cnt[s]++
					l.sec_last_non_eras[s] = p
					corrupt_pages++
				} else {
					l.sec_erased_cnt[s]++
					erased_pages++
				}
			} else if dec.status == 1 {
				l.sec_valid_cnt[s]++
				l.sec_last_non_eras[s] = p
				idx := int(rel_page)
				l.rec_slot_seq[idx] = dec.seq
				l.rec_slot_len[idx] = u32(dec.payload_len)
				l.rec_ordered_pages[valid_count] = rel_page
				valid_count++
				if dec.seq > max_seq {
					max_seq = dec.seq
					max_s = u32(s)
				}
			} else {
				l.sec_corrupt_cnt[s]++
				l.sec_last_non_eras[s] = p
				corrupt_pages++
			}
		}
	}

	sort_pages_by_seq_inplace(mut l.rec_ordered_pages, valid_count, l.rec_slot_seq)
	// Reject duplicate sequence numbers atomically before publishing shadow state.
	for i in 1 .. valid_count {
		prev_s := l.rec_slot_seq[int(l.rec_ordered_pages[i - 1])]
		cur_s := l.rec_slot_seq[int(l.rec_ordered_pages[i])]
		if cur_s <= prev_s {
			return errors.new_literal(err_corrupt_page, .corrupt, 'duplicate sequence number detected during log recovery')
		}
	}

	mut oldest_seq := u64(0)
	mut latest_seq := u64(0)
	mut new_has_latest := false
	mut new_latest_sector := u32(0)
	mut new_next_seq := u64(1)
	mut new_write_sector := u32(0)
	mut new_write_page := u32(0)
	mut new_needs_erase := false

	if valid_count == 0 {
		// Prefer completely erased sector with minimum erase count (tie-break: lowest index).
		mut found_erased := false
		mut best_s := u32(0)
		mut best_erases := max_u64
		for s in 0 .. sec_cnt {
			if l.sec_erased_cnt[s] == l.pages_per_sector {
				e := dev.sector_erases(l.start_sector + u32(s))!
				if !found_erased || e < best_erases {
					found_erased = true
					best_s = u32(s)
					best_erases = e
				}
			}
		}
		if found_erased {
			new_write_sector = best_s
			new_write_page = 0
			new_needs_erase = false
		} else {
			// Otherwise use least-worn sector with trailing erased pages (tie-break: lowest index).
			mut found_partial := false
			mut best_partial_s := u32(0)
			mut best_partial_e := max_u64
			for s in 0 .. sec_cnt {
				if l.sec_last_non_eras[s] + 1 < pps {
					e := dev.sector_erases(l.start_sector + u32(s))!
					if !found_partial || e < best_partial_e {
						found_partial = true
						best_partial_s = u32(s)
						best_partial_e = e
					}
				}
			}
			if found_partial {
				new_write_sector = best_partial_s
				new_write_page = u32(l.sec_last_non_eras[int(best_partial_s)] + 1)
				new_needs_erase = false
			}
			if !found_partial {
				// All sectors dirty/corrupt: pick least-worn sector for erase.
				mut least_s := u32(0)
				mut least_e := max_u64
				for s in 0 .. sec_cnt {
					e := dev.sector_erases(l.start_sector + u32(s))!
					if e < least_e {
						least_e = e
						least_s = u32(s)
					}
				}
				new_write_sector = least_s
				new_write_page = 0
				new_needs_erase = true
			}
		}
	} else {
		oldest_seq = l.rec_slot_seq[int(l.rec_ordered_pages[0])]
		latest_seq = max_seq
		if max_seq == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'log sequence number overflow')
		}
		new_next_seq = max_seq + 1
		new_has_latest = true
		new_latest_sector = max_s

		if l.sec_last_non_eras[int(max_s)] + 1 < pps {
			new_write_sector = max_s
			new_write_page = u32(l.sec_last_non_eras[int(max_s)] + 1)
			new_needs_erase = false
		} else {
			// Circularly advance to next sector (strictly != max_s since sector_count >= 2).
			cand_s := (max_s + 1) % l.sector_count
			cs := int(cand_s)
			if l.sec_erased_cnt[cs] == l.pages_per_sector {
				new_write_sector = cand_s
				new_write_page = 0
				new_needs_erase = false
			} else if l.sec_valid_cnt[cs] == 0 && l.sec_last_non_eras[cs] + 1 < pps {
				new_write_sector = cand_s
				new_write_page = u32(l.sec_last_non_eras[cs] + 1)
				new_needs_erase = false
			} else {
				new_write_sector = cand_s
				new_write_page = 0
				new_needs_erase = true
			}
		}
	}

	// All validations passed: atomically publish shadow index via O(1) slice-header swaps.
	tmp_seq := l.slot_seq
	l.slot_seq = l.rec_slot_seq
	l.rec_slot_seq = tmp_seq

	tmp_len := l.slot_len
	l.slot_len = l.rec_slot_len
	l.rec_slot_len = tmp_len

	tmp_ord := l.ordered_pages
	l.ordered_pages = l.rec_ordered_pages
	l.rec_ordered_pages = tmp_ord

	l.live_head = 0
	l.live_count = valid_count
	l.has_latest = new_has_latest
	l.latest_sector = new_latest_sector
	l.next_seq = new_next_seq
	l.write_sector = new_write_sector
	l.write_page = new_write_page
	l.sector_needs_erase = new_needs_erase

	return RecoveryReport{
		valid_records:      valid_count
		corrupt_pages:      corrupt_pages
		erased_pages:       erased_pages
		oldest_seq:         oldest_seq
		latest_seq:         latest_seq
		write_sector:       l.write_sector
		write_page:         l.write_page
		sector_needs_erase: l.sector_needs_erase
	}
}

fn (mut l FlashLog) evict_sector_records(rel_sector u32) {
	first_page := rel_sector * l.pages_per_sector
	end_page := first_page + l.pages_per_sector
	// Compact live ring in place (0 alloc), dropping pages belonging to rel_sector.
	mut write_i := 0
	for i in 0 .. l.live_count {
		ring_idx := (l.live_head + i) % l.total_pages
		p := l.ordered_pages[ring_idx]
		if p >= first_page && p < end_page {
			l.slot_seq[int(p)] = 0
			l.slot_len[int(p)] = 0
		} else {
			dst_idx := (l.live_head + write_i) % l.total_pages
			l.ordered_pages[dst_idx] = p
			write_i++
		}
	}
	l.live_count = write_i
	if l.live_count == 0 {
		l.live_head = 0
		l.has_latest = false
		l.latest_sector = 0
	}
}

fn (l &FlashLog) sector_has_valid_records(rel_sector u32) bool {
	first := int(rel_sector * l.pages_per_sector)
	end := first + int(l.pages_per_sector)
	for p in first .. end {
		if l.slot_seq[p] != 0 {
			return true
		}
	}
	return false
}

fn (mut l FlashLog) advance_cursor_after_page(was_torn bool) {
	l.write_page++
	if l.write_page >= l.pages_per_sector {
		if was_torn && !l.sector_has_valid_records(l.write_sector) {
			// Sector had zero committed records before tearing its final page:
			// keep targeting this empty/torn sector so we never erase the latest valid sector.
			l.write_page = 0
			l.sector_needs_erase = true
			return
		}
		l.write_sector = (l.write_sector + 1) % l.sector_count
		l.write_page = 0
		l.sector_needs_erase = l.sector_has_valid_records(l.write_sector)
	}
}

fn (mut l FlashLog) sector_is_clean_erased(dev &FlashDevice, rel_sector u32) bool {
	pps := int(l.pages_per_sector)
	for p in 0 .. pps {
		abs_page := int((l.start_sector + rel_sector) * l.pages_per_sector + u32(p))
		if dev.cfg.program_policy == .strict_erased_only
			&& bitset_test_safe(&dev.programmed_pages, abs_page) {
			return false
		}
		rel_page := rel_sector * l.pages_per_sector + u32(p)
		if _ := dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page) {
			if !is_page_erased(l.scratch_page, l.page_size) {
				return false
			}
		} else {
			errors.destroy_error(err)
			return false
		}
	}
	return true
}

fn (mut l FlashLog) verify_cached_latest_intact(dev &FlashDevice) ! {
	if !l.has_latest || l.live_count == 0 {
		return
	}
	tail_idx := (l.live_head + l.live_count - 1) % l.total_pages
	rel_page := l.ordered_pages[tail_idx]
	expected_seq := l.slot_seq[int(rel_page)]
	_ = dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page)!
	dec := decode_page_record(l.scratch_page, l.page_size, l.part_id_buf)
	if dec.status != 1 || dec.seq != expected_seq {
		return errors.new_literal(err_corrupt_page, .corrupt, 'cached latest record corrupted; run recover() before sector erase')
	}
}

fn (mut l FlashLog) record_committed_page(dev &FlashDevice, rel_sector u32, rel_page u32, seq u64, payload_len int) {
	idx := int(rel_page)
	l.slot_seq[idx] = seq
	l.slot_len[idx] = u32(payload_len)
	tail_idx := (l.live_head + l.live_count) % l.total_pages
	l.ordered_pages[tail_idx] = rel_page
	l.live_count++
	l.has_latest = true
	l.latest_sector = rel_sector
	if l.next_seq < max_u64 {
		l.next_seq++
	}
	l.advance_cursor_after_page(false)

	// Completing any sector marks a sector-boundary sync point under .sync_on_sector_rotate.
	if l.write_page == 0 {
		if l.sync_policy == .sync_on_sector_rotate {
			l.pending_rotate_sync = true
		}
		if !l.sector_needs_erase && !l.sector_is_clean_erased(dev, l.write_sector) {
			l.sector_needs_erase = true
		}
	}
}

// append writes payload to the next erased log page with monotonic seq and in-band
// CRC32C + commit trailer (0 alloc on success), rotating and erasing the oldest sector on wrap.
// Verifies the cached latest record is still intact before erasing another sector,
// verifies the target page is clean erased before programming (even under nor_bit_clear_only),
// and burns the sequence number on dirty write failures so retries never create duplicate seqs.
pub fn (mut l FlashLog) append(mut dev FlashDevice, payload []u8) !u64 {
	l.check_device(dev)!
	max_payload := l.page_size - log_overhead_bytes
	if payload.len > max_payload {
		return errors.new_literal(err_record_too_large, .invalid_input, 'payload exceeds max flash log record size')
	}
	if l.next_seq == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'log sequence number overflow')
	}

	if l.sector_needs_erase {
		// Defensive crash-safety invariant: verify the latest committed record on flash
		// is still valid before destructively erasing an older sector.
		l.verify_cached_latest_intact(dev)!
		target_sector := if l.has_latest && l.write_sector == l.latest_sector {
			(l.write_sector + 1) % l.sector_count
		} else {
			l.write_sector
		}
		dev.erase_sector(l.part_id, target_sector)!
		l.write_sector = target_sector
		l.evict_sector_records(target_sector)
		l.write_page = 0
		l.sector_needs_erase = false
		l.rotations++
		if l.sync_policy == .sync_on_sector_rotate {
			l.pending_rotate_sync = true
		}
	}

	rel_sector := l.write_sector
	rel_page := rel_sector * l.pages_per_sector + l.write_page
	abs_page := int((l.start_sector + rel_sector) * l.pages_per_sector + l.write_page)

	// Verify target page is genuinely clean erased before programming (prevents
	// pre-dirtied NOR bytes from defeating commit_magic under .nor_bit_clear_only).
	if dev.cfg.program_policy == .strict_erased_only
		&& bitset_test_safe(&dev.programmed_pages, abs_page) {
		return errors.new_literal(err_not_erased, .conflict, 'target flash log page already programmed')
	}
	_ = dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page)!
	if !is_page_erased(l.scratch_page, l.page_size) {
		return errors.new_literal(err_not_erased, .conflict, 'target flash log page is not erased')
	}

	seq := l.next_seq
	_ = encode_page_record(mut l.scratch_page, l.page_size, l.part_id_buf, seq, payload)

	dev.program_page(l.part_id, rel_page, l.scratch_page) or {
		// Inspect raw flash state after failed program_page to reconcile torn vs full-page writes.
		mut read_ok := false
		if _ := dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page) {
			read_ok = true
		} else {
			errors.destroy_error(err)
		}
		if read_ok {
			dec := decode_page_record(l.scratch_page, l.page_size, l.part_id_buf)
			if dec.status == 1 && dec.seq == seq {
				// Fault (e.g. torn_bytes >= page_size) returned error after writing a
				// complete CRC-valid frame: reconcile index, advance next_seq, and flag uncertainty.
				l.record_committed_page(dev, rel_sector, rel_page, seq, dec.payload_len)
				l.sync_uncertain = true
				return err
			}
		}
		mut dirty := dev.cfg.program_policy == .strict_erased_only
			&& bitset_test_safe(&dev.programmed_pages, abs_page)
		if !dirty && read_ok && !is_page_erased(l.scratch_page, l.page_size) {
			dirty = true
		}
		if dirty {
			// Burn sequence number on dirty write so retries can never emit duplicate seqs.
			if l.next_seq < max_u64 {
				l.next_seq++
			}
			l.advance_cursor_after_page(true)
			if l.write_page == 0 {
				if l.sync_policy == .sync_on_sector_rotate {
					l.pending_rotate_sync = true
				}
				if !l.sector_needs_erase && !l.sector_is_clean_erased(dev, l.write_sector) {
					l.sector_needs_erase = true
				}
			}
		}
		return err
	}

	// Record committed to flash page; update in-memory index and write cursor.
	l.record_committed_page(dev, rel_sector, rel_page, seq, payload.len)

	if l.sync_policy == .sync_on_append
		|| (l.sync_policy == .sync_on_sector_rotate && l.pending_rotate_sync) {
		dev.sync() or {
			l.sync_uncertain = true
			return err
		}
		l.sync_uncertain = false
		l.pending_rotate_sync = false
	}

	return seq
}

// sync invokes FlashDevice.sync() and clears uncertain-sync / pending rotation sync on success.
pub fn (mut l FlashLog) sync(mut dev FlashDevice) ! {
	l.check_device(dev)!
	dev.sync() or {
		l.sync_uncertain = true
		return err
	}
	l.sync_uncertain = false
	l.pending_rotate_sync = false
}

fn (mut l FlashLog) read_page_verified_into(dev &FlashDevice, rel_page u32, expected_seq u64, mut dst []u8) !LogRecordInfo {
	_ = dev.raw_page_bytes_into(l.part_id, rel_page, mut l.scratch_page)!
	dec := decode_page_record(l.scratch_page, l.page_size, l.part_id_buf)
	if dec.status != 1 || dec.seq != expected_seq {
		return errors.new_literal(err_corrupt_page, .corrupt, 'flash log record crc32c or framing mismatch')
	}
	if dst.len < dec.payload_len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination buffer smaller than record payload')
	}
	for i in 0 .. dec.payload_len {
		dst[i] = l.scratch_page[log_header_bytes + i]
	}
	return LogRecordInfo{
		seq:         dec.seq
		payload_len: dec.payload_len
		rel_sector:  rel_page / l.pages_per_sector
		rel_page:    rel_page
		crc32c:      dec.crc32c
	}
}

// read_at_into reads the logical_index-th live record (0 = oldest, len()-1 = latest)
// via raw_page_bytes_into with per-record CRC32C verification (0 alloc).
// On error, dst is not mutated.
pub fn (mut l FlashLog) read_at_into(dev &FlashDevice, logical_index int, mut dst []u8) !LogRecordInfo {
	l.check_device(dev)!
	if logical_index < 0 || logical_index >= l.live_count {
		return errors.new_literal(err_record_not_found, .not_found, 'record index out of live log bounds')
	}
	ring_idx := (l.live_head + logical_index) % l.total_pages
	rel_page := l.ordered_pages[ring_idx]
	expected_seq := l.slot_seq[int(rel_page)]
	return l.read_page_verified_into(dev, rel_page, expected_seq, mut dst)
}

// read_latest_into reads the most recent committed record into dst (0 alloc).
// On error, dst is not mutated.
pub fn (mut l FlashLog) read_latest_into(dev &FlashDevice, mut dst []u8) !LogRecordInfo {
	l.check_device(dev)!
	if l.live_count == 0 {
		return errors.new_literal(err_log_empty, .not_found, 'flash log is empty')
	}
	return l.read_at_into(dev, l.live_count - 1, mut dst)
}

// read_by_seq_into locates a live record by sequence number in O(log N) and reads
// and CRC32C-verifies it via raw_page_bytes_into (0 alloc). On error, dst is not mutated.
pub fn (mut l FlashLog) read_by_seq_into(dev &FlashDevice, seq u64, mut dst []u8) !LogRecordInfo {
	l.check_device(dev)!
	if l.live_count == 0 || seq == 0 {
		return errors.new_literal(err_record_not_found, .not_found, 'record sequence not found in live log')
	}
	mut lo := 0
	mut hi := l.live_count - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		ring_idx := (l.live_head + mid) % l.total_pages
		p := l.ordered_pages[ring_idx]
		s := l.slot_seq[int(p)]
		if s == seq {
			return l.read_page_verified_into(dev, p, seq, mut dst)
		}
		if s < seq {
			lo = mid + 1
		} else {
			if mid == 0 {
				break
			}
			hi = mid - 1
		}
	}
	return errors.new_literal(err_record_not_found, .not_found, 'record sequence not found in live log')
}

// wear_stats returns per-partition erase wear statistics for this log's partition.
pub fn (l &FlashLog) wear_stats(dev &FlashDevice) !WearStats {
	l.check_device(dev)!
	return dev.partition_wear_stats(l.part_id)
}

// max_payload_bytes returns the maximum user payload size per log record (0 if invalid).
pub fn (l &FlashLog) max_payload_bytes() int {
	return if l.valid { l.page_size - log_overhead_bytes } else { 0 }
}

// capacity_records returns the total physical page slots in the log partition (0 if invalid).
pub fn (l &FlashLog) capacity_records() int {
	return if l.valid { l.total_pages } else { 0 }
}

// len returns the current number of live committed records in the log (0 if invalid).
pub fn (l &FlashLog) len() int {
	return if l.valid { l.live_count } else { 0 }
}

// oldest_seq returns the sequence number of the oldest live record, or 0 if empty/invalid.
pub fn (l &FlashLog) oldest_seq() u64 {
	if !l.valid || l.live_count == 0 {
		return 0
	}
	return l.slot_seq[int(l.ordered_pages[l.live_head])]
}

// latest_seq returns the sequence number of the newest live record, or 0 if empty/invalid.
pub fn (l &FlashLog) latest_seq() u64 {
	if !l.valid || l.live_count == 0 {
		return 0
	}
	tail_idx := (l.live_head + l.live_count - 1) % l.total_pages
	return l.slot_seq[int(l.ordered_pages[tail_idx])]
}

// rotation_count returns the number of sector erase rotations executed by this FlashLog instance.
pub fn (l &FlashLog) rotation_count() u64 {
	return if l.valid { l.rotations } else { 0 }
}

// is_sync_uncertain reports whether an append or sync encountered an I/O or sync failure
// after bytes were programmed to flash (cleared only by a successful sync() or policy sync).
pub fn (l &FlashLog) is_sync_uncertain() bool {
	return l.valid && l.sync_uncertain
}

// is_valid reports whether l is initialized and not destroyed.
pub fn (l &FlashLog) is_valid() bool {
	return l.valid
}

// destroy releases all FlashLog working buffers idempotently under -gc none.
pub fn (mut l FlashLog) destroy() {
	if l.part_id_buf.cap > 0 {
		unsafe { l.part_id_buf.free() }
	}
	if l.scratch_page.cap > 0 {
		unsafe { l.scratch_page.free() }
	}
	if l.slot_seq.cap > 0 {
		unsafe { l.slot_seq.free() }
	}
	if l.slot_len.cap > 0 {
		unsafe { l.slot_len.free() }
	}
	if l.ordered_pages.cap > 0 {
		unsafe { l.ordered_pages.free() }
	}
	if l.rec_slot_seq.cap > 0 {
		unsafe { l.rec_slot_seq.free() }
	}
	if l.rec_slot_len.cap > 0 {
		unsafe { l.rec_slot_len.free() }
	}
	if l.rec_ordered_pages.cap > 0 {
		unsafe { l.rec_ordered_pages.free() }
	}
	if l.sec_valid_cnt.cap > 0 {
		unsafe { l.sec_valid_cnt.free() }
	}
	if l.sec_corrupt_cnt.cap > 0 {
		unsafe { l.sec_corrupt_cnt.free() }
	}
	if l.sec_erased_cnt.cap > 0 {
		unsafe { l.sec_erased_cnt.free() }
	}
	if l.sec_last_non_eras.cap > 0 {
		unsafe { l.sec_last_non_eras.free() }
	}
	l = FlashLog{}
}
