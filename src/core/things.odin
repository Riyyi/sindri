/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

// OurMachinery style slot map (fast enough for ~50-100k x00 byte entries)
//
// Large Array of Things
// - Fixed size arrays and handles
// - ZII (Zero Is Initialization) and NIL over null
// - Intrusive lists and trees
// - Fat structs (SoA, AoS, byte soup)

package core

import "sindri:base"

THING_NIL :: 0
THINGS_MAX_TYPE :: u16 // ~65k max things
THINGS_MAX :: max(THINGS_MAX_TYPE)

// -----------------------------------------
// Types

Thing_Idx :: THINGS_MAX_TYPE

Thing_Ref :: struct {
	idx: Thing_Idx,
	gen: u16,
}

Thing_Kind :: enum {
	Camera,
	Player,
}

Thing_Slot :: struct {
	// TODO: Collapse used and gen into 1
	used:      bool,
	gen:       u16,
	next_free: Thing_Idx, // free list

	// TODO: intrusive list
	// parent: Thing_Ref
	// first_kid: Thing_Ref
	// prev_sib: Thing_Ref
	// next_sib: Thing_Ref
}

// Fixed size fat struct
Thing :: struct {
	// ----------------------------------------
	// Thing data
	kind: Thing_Kind,

	pos:   base.Vec3,
	rot:   base.Vec3,
	scale: base.Vec3,

	model: ^Model,

	// ----------------------------------------
	// Slot map data

	slot: Thing_Slot,
}

Things :: struct {
	next_free:   Thing_Idx, // first free list slot
	next_unused: Thing_Idx, // never previously used slot
	things:      [THINGS_MAX]Thing,
}

// -----------------------------------------
// Public functions

thing_memory_size :: proc(t: ^Things) -> u32 {
	return(
		cast(u32)offset_of(Things, things) +
		cast(u32)t.next_unused * size_of(Thing) \
	)
}

thing_resize_hot_reload :: proc(t: ^Things) {
	base.snapshot_resize_region(t, thing_memory_size(t))
}

thing_add :: proc(t: ^Things) -> Thing_Ref {
	slot: Thing_Idx
	gen: u16

	// Two-tiered searching of slots:
	// - first search the free-list, that contains freed up slots
	// - fallback to the index that has never been allocated before
	if t.next_free != THING_NIL {
		slot = t.next_free
		t.next_free = t.things[t.next_free].slot.next_free
		t.things[slot].slot.next_free = THING_NIL // clean up the pop'ed free-slot
	}
	else if (t.next_unused < THINGS_MAX) {
		if t.next_unused == THING_NIL do t.next_unused = 1 // first ever add()
		slot = t.next_unused
		t.next_unused += 1
		thing_resize_hot_reload(t)
	}

	if slot != THING_NIL {
		gen := t.things[slot].slot.gen + 1
		t.things[slot] = {} // reset data
		t.things[slot].slot.used = true
		t.things[slot].slot.gen = gen
	}

	return {idx = slot, gen = gen}
}

thing_rem :: proc(t: ^Things, ref: Thing_Ref) {
	idx := thing_deref(t, ref)
	if idx == THING_NIL do return

	t.things[idx].slot.used = false
	t.things[idx].slot.next_free = t.next_free
	t.next_free = idx
}

thing_get :: proc(t: ^Things, ref: Thing_Ref) -> ^Thing {
	return &t.things[thing_deref(t, ref)]
}

thing_deref :: proc(t: ^Things, ref: Thing_Ref) -> Thing_Idx {
	if ref.idx > THING_NIL &&
	   ref.idx < cast(u16)cap(t.things) &&
	   t.things[ref.idx].slot.used &&
	   ref.gen == t.things[ref.idx].slot.gen {
		return ref.idx
	}

	return THING_NIL
}
