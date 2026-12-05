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

package engine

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

Entity_Kind :: enum u8 {
	None = 0,
	Camera,
	Player,
	Static,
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

	model: Asset_Ref,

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

entity_memory_size :: proc(e: ^Entities) -> u32 {
	return(
		cast(u32)offset_of(Entities, entities) +
		cast(u32)e.next_unused * size_of(Entity) \
	)
}

entity_resize_hot_reload :: proc(e: ^Entities) {
	base.snapshot_resize_region(e, entity_memory_size(e))
}

entity_add :: proc(e: ^Entities) -> Entity_Ref {
	slot: Entity_Idx
	gen: u16

	// Two-tiered searching of slots:
	// - first search the free-list, that contains freed up slots
	// - fallback to the index that has never been allocated before
	if e.next_free != ENTITY_NIL {
		slot = e.next_free
		e.next_free = e.entities[e.next_free].slot.next_free
		e.entities[slot].slot.next_free = ENTITY_NIL // clean up the pop'ed free-slot
	}
	else if (e.next_unused < ENTITIES_MAX) {
		if e.next_unused == ENTITY_NIL do e.next_unused = 1 // first ever add()
		slot = e.next_unused
		e.next_unused += 1
		entity_resize_hot_reload(e)
	}

	if slot != ENTITY_NIL {
		gen = e.entities[slot].slot.gen + 1
		e.entities[slot] = {} // reset data
		e.entities[slot].scale = {1, 1, 1}
		e.entities[slot].slot.used = true
		e.entities[slot].slot.gen = gen
	}

	return {idx = slot, gen = gen}
}

entity_rem :: proc(e: ^Entities, ref: Entity_Ref) {
	idx := entity_deref(e, ref)
	if idx == ENTITY_NIL do return

	e.entities[idx].slot.used = false
	e.entities[idx].slot.next_free = e.next_free
	e.next_free = idx
}

entity_get :: proc(e: ^Entities, ref: Entity_Ref) -> ^Entity {
	return &e.entities[entity_deref(e, ref)]
}

entity_deref :: proc(e: ^Entities, ref: Entity_Ref) -> Entity_Idx {
	if ref.idx > ENTITY_NIL &&
	   ref.idx < cast(u16)cap(e.entities) &&
	   e.entities[ref.idx].slot.used &&
	   ref.gen == e.entities[ref.idx].slot.gen {
		return ref.idx
	}

	return ENTITY_NIL
}
