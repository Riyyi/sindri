/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

// OurMachinery style slot map (fast enough for ~50-100k x00 byte entries)
//
// Large Array of Entities
// - Fixed size arrays and handles
// - ZII (Zero Is Initialization) and NIL over null
// - Intrusive lists and trees
// - Fat structs (SoA, AoS, byte soup)

package core

import "sindri:base"

ENTITY_NIL :: 0
ENTITIES_MAX_TYPE :: u16 // ~65k max entities
ENTITIES_MAX :: max(ENTITIES_MAX_TYPE)

// -----------------------------------------
// Types

Entity_Idx :: ENTITIES_MAX_TYPE

Entity_Ref :: struct {
	idx: Entity_Idx,
	gen: u16,
}

Entity_Kind :: enum {
	Camera,
	Player,
}

Entity_Slot :: struct {
	// TODO: Collapse used and gen into 1
	used:      bool,
	gen:       u16,
	next_free: Entity_Idx, // free list

	// TODO: intrusive list
	// parent: Entity_Ref
	// first_kid: Entity_Ref
	// prev_sib: Entity_Ref
	// next_sib: Entity_Ref
}

// Fixed size fat struct
Entity :: struct {
	// ----------------------------------------
	// Entity data
	kind: Entity_Kind,

	pos:   base.Vec3,
	rot:   base.Vec3,
	scale: base.Vec3,

	model: ^Model,

	// ----------------------------------------
	// Slot map data

	slot: Entity_Slot,
}

Entities :: struct {
	next_free:   Entity_Idx, // first free list slot
	next_unused: Entity_Idx, // never previously used slot
	entities:    [ENTITIES_MAX]Entity,
}

// -----------------------------------------
// Public functions

entity_memory_size :: proc(t: ^Entities) -> u32 {
	return(
		cast(u32)offset_of(Entities, entities) +
		cast(u32)t.next_unused * size_of(Entity) \
	)
}

entity_resize_hot_reload :: proc(t: ^Entities) {
	base.snapshot_resize_region(t, entity_memory_size(t))
}

entity_add :: proc(t: ^Entities) -> Entity_Ref {
	slot: Entity_Idx
	gen: u16

	// Two-tiered searching of slots:
	// - first search the free-list, that contains freed up slots
	// - fallback to the index that has never been allocated before
	if t.next_free != ENTITY_NIL {
		slot = t.next_free
		t.next_free = t.entities[t.next_free].slot.next_free
		t.entities[slot].slot.next_free = ENTITY_NIL // clean up the pop'ed free-slot
	}
	else if (t.next_unused < ENTITIES_MAX) {
		if t.next_unused == ENTITY_NIL do t.next_unused = 1 // first ever add()
		slot = t.next_unused
		t.next_unused += 1
		entity_resize_hot_reload(t)
	}

	if slot != ENTITY_NIL {
		gen := t.entities[slot].slot.gen + 1
		t.entities[slot] = {} // reset data
		t.entities[slot].slot.used = true
		t.entities[slot].slot.gen = gen
	}

	return {idx = slot, gen = gen}
}

entity_rem :: proc(t: ^Entities, ref: Entity_Ref) {
	idx := entity_deref(t, ref)
	if idx == ENTITY_NIL do return

	t.entities[idx].slot.used = false
	t.entities[idx].slot.next_free = t.next_free
	t.next_free = idx
}

entity_get :: proc(t: ^Entities, ref: Entity_Ref) -> ^Entity {
	return &t.entities[entity_deref(t, ref)]
}

entity_deref :: proc(t: ^Entities, ref: Entity_Ref) -> Entity_Idx {
	if ref.idx > ENTITY_NIL &&
	   ref.idx < cast(u16)cap(t.entities) &&
	   t.entities[ref.idx].slot.used &&
	   ref.gen == t.entities[ref.idx].slot.gen {
		return ref.idx
	}

	return ENTITY_NIL
}
