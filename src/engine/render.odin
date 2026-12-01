/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package engine

import "core:fmt"
import "core:math/linalg"

import "sindri:base"

RENDER_INSTANCES_MAX :: 1 << 12 // 4096

// -----------------------------------------
// Types

Render_Camera :: struct {
	pos: base.Vec3,
	rot: base.Vec3,
}

Render_Instance :: struct {
	transform: base.Mat4, // TODO: change to pos/rot/scale in uniform, let the GPU compute it
	model:     Asset_Ref,
}

Render_Packet :: struct {
	camera:    Render_Camera, // first live entity with kind == .Camera
	instances: []Render_Instance,
}

// -----------------------------------------
// Public functions

render_packet_build :: proc(
	a: ^Assets,
	e: ^Entities,
	packet: ^Render_Packet,
	allocator := context.temp_allocator,
) {
	packet.camera = {}

	packet.instances = make([]Render_Instance, RENDER_INSTANCES_MAX, allocator)

	camera_found := false
	count: Entity_Idx
	for i: Entity_Idx = 1; i < e.next_unused; i += 1 {
		entity := &e.entities[i]

		if !entity.slot.used || entity.kind == .None do continue

		if entity.kind == .Camera {
			if !camera_found {
				packet.camera.pos = entity.pos
				packet.camera.rot = entity.rot
			}
			camera_found = true
			continue
		}

		if asset_deref(a, entity.model) == ASSET_NIL do continue

		fmt.assertf(
			count < RENDER_INSTANCES_MAX,
			"[render] more than %d instances",
			RENDER_INSTANCES_MAX,
		)

		packet.instances[count] = Render_Instance {
			transform = entity_model_matrix(entity),
			model     = entity.model,
		}
		count += 1
	}

	packet.instances = packet.instances[:count]
}

@(private = "file")
entity_model_matrix :: proc(e: ^Entity) -> base.Mat4 {
	t := linalg.matrix4_translate(e.pos)
	r := linalg.matrix4_from_euler_angles_xyz(e.rot.x, e.rot.y, e.rot.z)
	s := linalg.matrix4_scale(e.scale)
	return t * r * s
}
