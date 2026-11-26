/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

// Large Array of Things
// - Fixed size arrays and handles
// - ZII (Zero Is Initialization) and NIL over null
// - Intrusive lists and trees
// - Fat structs (SoA, AoS, byte soup)

package core

import "sindri:base"

THING_NIL :: 0
THINGS_MAX :: 1024

// -----------------------------------------
// Types

Thing_Idx :: u16

Thing_Ref :: struct {
	// TODO: 22 bits index, 10 bits generation, so we can store it in one 32bit number
	idx: Thing_Idx,
	gen: u16,
}

Thing_Kind :: enum {
	Camera,
	Player,
}

// Fixed size fat struct
Thing :: struct {
	kind: Thing_Kind,

	pos:   base.Vec3,
	rot:   base.Vec3,
	scale: base.Vec3,

	model: ^Model,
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

Things :: struct {
	things:      [THINGS_MAX]Thing,
	slots:       [THINGS_MAX]Thing_Slot,
	next_free:   Thing_Idx, // first free'd slot
	next_unused: Thing_Idx, // never previously used slot
}

// -----------------------------------------
// Public functions

thing_add :: proc(t: ^Things) -> Thing_Ref {
	slot: Thing_Idx
	gen: u16

	// Two-tiered searching of slots:
	// - first search the free-list, that contains freed up slots
	// - fallback to the index that has never been allocated before
	if t.next_free != THING_NIL {
		slot = t.next_free
		t.next_free = t.slots[t.next_free].next_free
		t.slots[slot].next_free = THING_NIL // clean up the pop'ed free-slot
	}
	else if (t.next_unused < THINGS_MAX) {
		if t.next_unused == THING_NIL do t.next_unused = 1 // first ever add()
		slot = t.next_unused
		t.next_unused += 1
	}

	if slot != THING_NIL {
		t.things[slot] = {} // reset data
		t.slots[slot].used = true
		t.slots[slot].gen += 1
		gen = t.slots[slot].gen
	}

	return {idx = slot, gen = gen}
}

thing_rem :: proc(t: ^Things, ref: Thing_Ref) {
	idx := thing_deref(t, ref)
	if idx == THING_NIL do return

	t.slots[idx].used = false
	t.slots[idx].next_free = t.next_free
	t.next_free = idx
}

thing_get :: proc(t: ^Things, ref: Thing_Ref) -> ^Thing {
	return &t.things[thing_deref(t, ref)]
}

thing_deref :: proc(t: ^Things, ref: Thing_Ref) -> Thing_Idx {
	if ref.idx > THING_NIL &&
	   ref.idx < THINGS_MAX &&
	   t.slots[ref.idx].used &&
	   ref.gen == t.slots[ref.idx].gen {
		return ref.idx
	}

	return THING_NIL
}
