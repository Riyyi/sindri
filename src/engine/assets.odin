/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

// OurMachinery style slot map (fast enough for ~50-100k x00 byte entries)

package engine

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"

import "sindri:base"

ASSET_NIL :: 0
ASSETS_MAX :: 1 << 12 // 4096

DIGEST :: xxhash.XXH64_hash

// -----------------------------------------
// Types

Vertex :: struct #align (4) {
	pos: base.Vec3,
	col: base.Vec3,
	uv:  base.Vec2, // texture coordinate
}

Model :: struct {
	vertices: []Vertex,
	indices:  []u16,
	// Some file formats embed their texture
	// texture: ^Texture2D,
}

Texture :: struct {
	width:           u32,
	height:          u32,
	id:              u32,
	internal_format: u32,
	data_format:     u32,
	data_type:       u32,
}

Asset_Idx :: u16

Asset_Ref :: struct {
	idx: Asset_Idx,
	gen: u16,
}

Asset_Kind :: enum {
	None = 0,
	Model,
	Texture,
}

Asset_Slot :: struct {
	// TODO: Collapse used and gen into 1
	used:      bool,
	gen:       u16,
	next_free: Asset_Idx, // free list
}

Asset :: struct {
	// ----------------------------------------
	// Asset data
	kind: Asset_Kind,

	digest: DIGEST,

	data: union #no_nil {
		Model,
		Texture,
	},

	// ----------------------------------------
	// Slot map data

	slot: Asset_Slot,
}

Assets :: struct {
	allocator:   runtime.Allocator,
	next_free:   Asset_Idx, // first free'd slot
	next_unused: Asset_Idx, // never previously used slot
	assets:      [ASSETS_MAX]Asset,
}

// -----------------------------------------
// Constructor/destructor

assets_destroy :: proc(a: ^Assets) {
	for &asset, i in a.assets {
		if !a.assets[i].slot.used do continue
		m, ok := asset.data.(Model)
		if !ok do continue
		delete(m.vertices, a.allocator)
		delete(m.indices, a.allocator)
	}
}

// -----------------------------------------
// Public functions

asset_memory_size :: proc(t: ^Assets) -> u32 {
	return(
		cast(u32)offset_of(Assets, assets) +
		cast(u32)t.next_unused * size_of(Asset) \
	)
}

asset_resize_hot_reload :: proc(t: ^Assets) {
	base.snapshot_resize_region(t, asset_memory_size(t))
}

asset_add :: proc(a: ^Assets) -> Asset_Ref {
	slot: Asset_Idx
	gen: u16

	// Two-tiered searching of slots:
	// - first search the free-list, that contains freed up slots
	// - fallback to the index that has never been allocated before
	if a.next_free != ASSET_NIL {
		slot = a.next_free
		a.next_free = a.assets[a.next_free].slot.next_free
		a.assets[slot].slot.next_free = ASSET_NIL // clean up the pop'ed free-slot
	}
	else if (a.next_unused < ASSETS_MAX) {
		if a.next_unused == ASSET_NIL do a.next_unused = 1 // first ever add()
		slot = a.next_unused
		a.next_unused += 1
		asset_resize_hot_reload(a)
	}

	if slot != ASSET_NIL {
		gen = a.assets[slot].slot.gen + 1
		a.assets[slot] = {} // reset data
		a.assets[slot].slot.used = true
		a.assets[slot].slot.gen = gen
	}

	return {idx = slot, gen = gen}
}

asset_rem :: proc(a: ^Assets, ref: Asset_Ref) {
	idx := asset_deref(a, ref)
	if idx == ASSET_NIL do return

	a.assets[idx].slot.used = false
	a.assets[idx].slot.next_free = a.next_free
	a.next_free = idx
}

asset_get :: proc(a: ^Assets, ref: Asset_Ref) -> ^Asset {
	return &a.assets[asset_deref(a, ref)]
}

asset_deref :: proc(a: ^Assets, ref: Asset_Ref) -> Asset_Idx {
	if ref.idx > ASSET_NIL &&
	   ref.idx < ASSETS_MAX &&
	   a.assets[ref.idx].slot.used &&
	   ref.gen == a.assets[ref.idx].slot.gen {
		return ref.idx
	}

	return ASSET_NIL
}

asset_find :: proc(a: ^Assets, path: string) -> (Asset_Idx, DIGEST) {
	digest := xxhash.XXH64(transmute([]u8)path)

	found: u16
	for i: u16 = 1; i < min(a.next_unused, ASSETS_MAX); i += 1 {
		if a.assets[i].slot.used && a.assets[i].digest == digest {
			return i, digest
		}
	}

	return ASSET_NIL, digest
}

asset_load_model :: proc(a: ^Assets, path: string) -> Asset_Ref {
	asset, digest := asset_find(a, path)
	if asset != ASSET_NIL {
		fmt.println("[assets] loading cached model", path)
		return {idx = asset, gen = a.assets[asset].slot.gen}
	}

	fmt.println("[assets] loading model", path)
	vertices, indices, ok := load_obj_model(path, a.allocator)
	fmt.assertf(ok, "[assets] failed to read model: %s", path)

	ref := asset_add(a)
	a.assets[ref.idx] = {
		kind = .Model,
		digest = digest,
		data = Model{vertices = vertices, indices = indices},
		slot = {used = true, gen = ref.gen}, // NOTE: dont forget to keep the slot intact
	}

	return ref
}

asset_reload_after_hot_reload :: proc(a: ^Assets, path: string) {
	pwd, pwd_err := os.get_working_directory(context.temp_allocator)
	if pwd_err != nil {
		fmt.eprintfln("[assets] failed to get working directory: %s", pwd_err)
		return
	}

	w := os.walker_create(path)
	defer os.walker_destroy(&w)

	for info in os.walker_walk(&w) {
		if path, err := os.walker_error(&w); err != nil {
			fmt.eprintfln("[assets] failed walking %s: %s", path, err)
			continue
		}

		a_path := info.fullpath[len(pwd) + 1:]
		digest := xxhash.XXH64(transmute([]u8)a_path)

		for i: u16 = 1; i < min(a.next_unused, ASSETS_MAX); i += 1 {
			if !a.assets[i].slot.used || a.assets[i].kind != .Model do continue
			if a.assets[i].digest == digest {
				fmt.println("[assets] loading model", a_path)
				vertices, indices, ok := load_obj_model(a_path, a.allocator)
				fmt.assertf(ok, "[assets] failed to read model: %s", a_path)

				a.assets[i].data = Model {
					vertices = vertices,
					indices  = indices,
				}
			}
		}
	}
}

// Batching:
// max_vertices 60k
// max_elements 60k
// max_texture_slots 32, query gpu or can wgpu do a larger buffer?

// Scene load: loop through all models, add all model sizes together,
// then create a vertex_buffer using the max size, storing the index somewhere.
