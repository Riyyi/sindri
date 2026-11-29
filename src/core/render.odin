/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package core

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
	for i: u16 = 1; i < min(e.next_unused, RENDER_INSTANCES_MAX); i += 1 {
		entity := e.entities[i]

		if !entity.slot.used do continue
		if entity.kind == .None do continue
		if asset_deref(a, entity.model) == ASSET_NIL do continue

		if entity.kind == .Camera {
			packet.camera.pos = entity.pos
			packet.camera.rot = entity.rot
		}
		else {
			t := linalg.matrix4_translate(entity.pos)
			r := linalg.matrix4_from_euler_angles_xyz(
				entity.rot.x,
				entity.rot.y,
				entity.rot.z,
			)
			s := linalg.matrix4_scale(entity.scale)

			packet.instances[i] = Render_Instance {
				transform = t * r * s,
				model     = entity.model,
			}
		}
	}
}
