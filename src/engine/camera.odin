/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package engine

import "core:math"
import "core:math/linalg"

import "sindri:base"

CAMERA_SPEED :: 5

// -----------------------------------------
// Types

Camera_Move :: struct {
	forward: f32, // +1 toward look direction, -1 away
	right:   f32, // +1 strafe right,          -1 left
	up:      f32, // +1 world-up,              -1 down
}

// -----------------------------------------
// Public functions

camera_update :: proc(
	dt: f32,
	camera: ^Entity,
	mouse_delta: base.Vec2,
	sensitivity: f32,
	move: Camera_Move,
) {
	// Look
	camera.rot.y -= mouse_delta.x * sensitivity
	camera.rot.x -= mouse_delta.y * sensitivity
	camera.rot.x = clamp(camera.rot.x, -math.PI / 2 + 0.01, math.PI / 2 - 0.01)

	// Move (yaw-relative, world-Y up)
	up := base.Vec3{0, 1, 0} // +y
	yaw := linalg.matrix4_rotate(camera.rot.y, up)
	forward := (yaw * base.Vec4{0, 0, -1, 0}).xyz // -z
	right := (yaw * base.Vec4{1, 0, 0, 0}).xyz    // +x

	world_move :=
		(forward * move.forward) + (right * move.right) + (up * move.up)

	if world_move != {0, 0, 0} {
		world_move = linalg.normalize(world_move) * CAMERA_SPEED
		camera.pos += world_move * dt
	}
}
