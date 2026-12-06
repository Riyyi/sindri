/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package base

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

MAGIC_STRING :: 0x72646E73 // "rdns" -> "sndr" in little endian
TIMELINE_VERSION :: 1

DEFAULT_TIMELINE_FILE :: "timeline.sndr"
DEFAULT_TIMELINE_SIZE :: mem.Megabyte * 64
DEFAULT_SNAPSHOT_INTERVAL :: 60

// -----------------------------------------
// Types

Region_Descriptor :: struct {
	name: string,
	data: rawptr,
	size: u32,
}

Timeline :: struct {
	file:     ^os.File,
	path:     string,
	regions:  [dynamic]Region_Descriptor,
	shadows:  [dynamic][]u8, // shadow buffer we calculate delta from
	snapshot: []u8,          // size of one full snapshot, worst case
	scratch:  []u8,          // size of largest region, for deltas
	lz4:      ^lz4.LZ4,

	header: Timeline_Header,
}

// -------------------

@(private = "file")
Timeline_Header :: struct #packed #all_or_none {
	magic_string: u32,
	version:      u16, // spec of the snapshot
	size:         u32,
	interval:     u32,
	count:        u32, // amount of registered memory regions

	ring_buffer_offset:     u32, // first usable byte of the ring buffer
	last_full_frame_offset: u32, // anchor to scrub from
	current_write_offset:   u32, // where we're continuing snapshotting at
	current_frame_counter:  u32, // % interval decides snapshot type
}

@(private = "file")
Timeline_Region_Table_Header :: struct #packed #all_or_none {
	data_size: u32,
	name_size: u32,
	// name: string afterwards
}

@(private = "file")
Timeline_Snapshot_Type :: enum u8 {
	None = 0,
	Full,
	Delta,
}

@(private = "file")
Timeline_Snapshot_Header :: struct #packed #all_or_none {
	snapshot_size: u32,
	snapshot_type: Timeline_Snapshot_Type,
}

// -----------------------------------------
// Constructor & destructor

timeline_init :: proc(
	t: ^Timeline,
	filename: string = DEFAULT_TIMELINE_FILE,
	size: u32 = DEFAULT_TIMELINE_SIZE,
	interval: u32 = DEFAULT_SNAPSHOT_INTERVAL,
	allocator := context.allocator,
) -> os.Error {
	assert(t != nil, "[timeline] pointer nil")
	assert(size > 0, "[timeline] size must be > 0")
	assert(interval > 0, "[timeline] interval must be > 0")

	t.path = timeline_set_path(filename) or_return
	t.header.size = size
	t.header.interval = interval
	t.regions = make([dynamic]Region_Descriptor, allocator) or_return
	t.shadows = make([dynamic][]u8, allocator) or_return
	t.lz4 = new(lz4.LZ4, allocator)

	return nil
}

timeline_destroy :: proc(t: ^Timeline) {
	assert(t != nil, "[timeline] pointer nil")

	for s in t.shadows do delete(s, t.shadows.allocator)

	os.close(t.file)
	delete(t.path)
	delete(t.regions)
	delete(t.shadows)
	delete(t.snapshot)
	delete(t.scratch)
	free(t.lz4)
}

// -----------------------------------------
// Public functions

timeline_register :: proc(
	t: ^Timeline,
	region: Region_Descriptor,
) -> runtime.Allocator_Error {
	assert(t != nil, "[timeline] pointer nil")
	assert(t.snapshot == nil, "[timeline] registration is complete")
	assert(region.name != "", "[timeline] region name empty")
	assert(region.data != nil, "[timeline] region data nil")
	assert(region.size > 0, "[timeline] region size must be > 0")

	for r in t.regions {
		assert(
			region.name != r.name,
			"[timeline] region name already registered",
		)
	}

	shadow := make([]u8, region.size, t.shadows.allocator) or_return

	append(&t.regions, region) or_return
	append(&t.shadows, shadow) or_return

	return nil
}

timeline_registration_complete :: proc(t: ^Timeline) {
	// Gather worst-case size of one full snapshot and largest region
	size := size_of(Timeline_Snapshot_Header)
	largest: u32
	for r in t.regions {
		size += size_of(u32) // each entry specifies its length
		size += lz4.compress_block_bound(cast(int)r.size)
		if r.size > largest do largest = r.size
	}

	err: runtime.Allocator_Error

	t.snapshot, err = make([]u8, size, t.regions.allocator)
	fmt.ensuref(err == nil, "[timeline] failed to allocate %vb", size)
	fmt.printfln("[timeline] allocated '%v' byte snapshot", size)

	t.scratch, err = make([]u8, largest, t.regions.allocator)
	fmt.ensuref(err == nil, "[timeline] failed to allocate %vb", largest)
	fmt.printfln("[timeline] allocated '%v' byte scratch", largest)
}

timeline_load :: proc(t: ^Timeline) {
	new, err := timeline_ensure_file(t)
	if new {
		timeline_write_header_and_region_table(t)
		return
	}

	timeline_validate_header_and_region_table(t)
}

timeline_capture :: proc(t: ^Timeline) -> os.Error {
	assert(t != nil, "[timeline] pointer nil")

	type: Timeline_Snapshot_Type = .Delta
	if t.header.current_frame_counter % t.header.interval == 0 do type = .Full
	n := timeline_build_snapshot(t, type)

	timeline_update_shadow_buffers(t)

	// Write wrap marker and wrap around
	if t.header.current_write_offset + n > t.header.size {
		assert(
			t.header.size - t.header.current_write_offset >= size_of(u32),
			"[timeline] wrap gap too small for marker",
		)
		wrap_marker := max(u32)
		wrap_marker_bytes := mem.ptr_to_bytes(&wrap_marker)
		os.write_at(
			t.file,
			wrap_marker_bytes,
			cast(i64)t.header.current_write_offset,
		) or_return
		t.header.current_write_offset = t.header.ring_buffer_offset
	}

	// Write snapshot to disk
	os.write_at(
		t.file,
		t.snapshot[:n],
		cast(i64)t.header.current_write_offset,
	) or_return

	// Only update header offsets after everything was successful
	if type == .Full {
		t.header.last_full_frame_offset = t.header.current_write_offset
	}
	t.header.current_write_offset += n
	t.header.current_frame_counter += 1
	header_bytes := mem.ptr_to_bytes(&t.header)
	os.write_at(t.file, header_bytes, 0) or_return

	return nil
}

// -----------------------------------------
// Private functions

@(private)
timeline_build_snapshot :: proc(
	t: ^Timeline,
	type: Timeline_Snapshot_Type,
) -> u32 {
	assert(t != nil, "[timeline] pointer nil")

	offset: u32

	offset += size_of(Timeline_Snapshot_Header)

	for r, ri in t.regions {
		// NOTE: size of the compressed region comes before the data in the snapshot

		len_pos := offset
		offset += size_of(u32)

		n: u32

		// Full/delta
		if type == .Full {
			n = timeline_compress_region_full(t, &offset, r)
		}
		else {
			n = timeline_compress_region_delta(t, &offset, r, ri)
		}

		region_size_bytes := mem.ptr_to_bytes(&n)
		copy(t.snapshot[len_pos:], region_size_bytes)
	}

	header: Timeline_Snapshot_Header = {
		snapshot_size = cast(u32)(offset),
		snapshot_type = type,
	}
	header_bytes := mem.ptr_to_bytes(&header)
	copy(t.snapshot, header_bytes)

	return offset
}

@(private)
timeline_compress_region_full :: proc(
	t: ^Timeline,
	offset: ^u32,
	region: Region_Descriptor,
) -> u32 {
	from := mem.byte_slice(region.data, region.size)
	compressed := timeline_compress(t, from, t.snapshot[offset^:])
	region_size := cast(u32)len(compressed)
	offset^ += region_size

	return region_size
}

@(private)
timeline_compress_region_delta :: proc(
	t: ^Timeline,
	offset: ^u32,
	region: Region_Descriptor,
	region_index: int,
) -> u32 {
	// TODO: Chunked deltas - split each region into 16KiB chunks,
	//       to combat LZ4's match-length encoding bills

	shadow := t.shadows[region_index]
	current := mem.byte_slice(region.data, region.size)

	// Unchanged: fast SIMD compare
	if mem.compare(shadow[:region.size], current) == 0 {
		return 0
	}

	// Changed: word-sized
	for i in 0 ..< cast(int)region.size / 8 {
		off := i * 8
		src := intrinsics.unaligned_load(cast(^u64)&shadow[off])
		cur := intrinsics.unaligned_load(cast(^u64)&current[off])
		intrinsics.unaligned_store(cast(^u64)&t.scratch[off], src ~ cur)
	}
	// Remaining tail bytes, byte-by-byte
	for i in region.size / 8 * 8 ..< region.size {
		t.scratch[i] = shadow[i] ~ current[i]
	}

	compressed := timeline_compress(
		t,
		t.scratch[:region.size],
		t.snapshot[offset^:],
	)
	region_size := cast(u32)len(compressed)
	offset^ += region_size

	return region_size
}

@(private)
timeline_compress :: proc(t: ^Timeline, from: []u8, to: []u8) -> []u8 {
	written, err := lz4.compress_block_to_slice(t.lz4, to, from, .Fastest)
	if err != nil do fmt.eprintln("[timeline] failed to compress", err)
	return to[:written]
}

@(private)
timeline_decompress :: proc(t: ^Timeline, data: []u8) -> []u8 {
	written, err := lz4.decompress_block_to_slice(t.snapshot, data)
	if err != nil do fmt.eprintln("[timeline] failed to decompress", err)
	return t.snapshot[:written]
}

@(private)
timeline_ensure_file :: proc(t: ^Timeline) -> (new: bool, err: os.Error) {
	assert(t != nil, "[timeline] pointer nil")

	if t.file != nil do return

	assert(t.path != "", "[timeline] path unset")
	assert(t.header.size > 0, "[timeline] region size must be > 0")

	// Ensure timeline file
	t.file, err = os.open(
		t.path,
		{.Read, .Write, .Create},
		os.perm_number(0o644),
	)
	assert(err == nil, "[timeline] could not open timeline")

	// Pre-size timeline file
	file_size: i64
	file_size, err = os.file_size(t.file)
	assert(err == nil, "[timeline] could not get timeline size")
	assert(
		file_size == 0 || file_size == cast(i64)t.header.size,
		"[timeline] unexpected file size",
	)

	if file_size == 0 {
		err = os.truncate(t.file, cast(i64)t.header.size)
		assert(err == nil, "[timeline] could not resize timeline")
		new = true
	}

	return new, nil
}

@(private)
timeline_set_path :: proc(filename: string) -> (path: string, err: os.Error) {
	// Get snapshot path
	out := os.get_executable_directory(context.temp_allocator) or_return // ./out
	path, err = filepath.join({out, filename}, context.temp_allocator)
	assert(err == nil, "[timeline] failed to join timeline path")
	return strings.clone(path)
}

@(private)
timeline_update_shadow_buffers :: proc(t: ^Timeline) {
	assert(t != nil, "[timeline] pointer nil")

	for &s, i in t.shadows {
		region := t.regions[i]
		copy(s, mem.byte_slice(region.data, region.size))
	}
}

@(private)
timeline_validate_header_and_region_table :: proc(t: ^Timeline) {

}

@(private)
timeline_write_header_and_region_table :: proc(t: ^Timeline) -> os.Error {
	offset: i64
	n: int

	offset += size_of(Timeline_Header)

	for r in t.regions {
		reg_header: Timeline_Region_Table_Header = {
			data_size = r.size,
			name_size = cast(u32)len(r.name),
		}

		reg_bytes := mem.ptr_to_bytes(&reg_header)
		n = os.write_at(t.file, reg_bytes, offset) or_return
		offset += cast(i64)n

		name_bytes := transmute([]byte)r.name
		n = os.write_at(t.file, name_bytes, offset) or_return
		offset += cast(i64)n
	}

	t.header = {
		magic_string           = MAGIC_STRING,
		version                = TIMELINE_VERSION,
		size                   = t.header.size,
		interval               = t.header.interval,
		count                  = cast(u32)len(t.regions),
		ring_buffer_offset     = cast(u32)offset,
		last_full_frame_offset = cast(u32)offset,
		current_write_offset   = cast(u32)offset,
		current_frame_counter  = 0,
	}
	header_bytes := mem.ptr_to_bytes(&t.header)
	n = os.write_at(t.file, header_bytes, 0) or_return

	return nil
}
