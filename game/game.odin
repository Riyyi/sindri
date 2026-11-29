/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package game

import "core:fmt"
import "core:math"
import "core:time"

import "sindri:base"
import "sindri:core"
import "sindri:platform"

// -----------------------------------------
// Types

Game_Memory :: struct {
	should_close: bool,
	camera:       core.Entity_Ref,
	cube:         core.Entity_Ref,
}

Test_Memory :: struct {
	asd: int,
	qwe: int,
}

// -----------------------------------------
// Variables

g: Game_Memory
t: Test_Memory

engine: ^core.Engine_API

game_api := core.Game_API {
	register_api    = register_api,
	register_memory = register_memory,
	init_once       = init_once,
	init            = init,
	update          = update,
	render          = render,
	destroy         = destroy,
	should_close    = should_close,
	force_reload    = force_reload,
	force_restart   = force_restart,
}

mouse_last: base.Vec2

// -----------------------------------------
// Public functions

api :: proc() -> ^core.Game_API {
	return &game_api
}

register_api :: proc(api: ^core.Engine_API) {
	engine = api
}

register_memory :: proc() {
	base.snapshot_register_region("game_memory", &g, size_of(Game_Memory))
	base.snapshot_register_region("test_memory", &t, size_of(Test_Memory))
}

init_once :: proc() {
	fmt.println("init once")

	g.camera = core.entity_add(engine.entities)
	camera := core.entity_get(engine.entities, g.camera)
	camera.kind = .Camera
	camera.pos = {0, 2, 5}
	camera.rot = {-(25 * math.PI / 180), 0, 0}

	cube_ref := core.asset_load_model(engine.assets, "assets/cube.obj")
	suzanne_ref := core.asset_load_model(engine.assets, "assets/suzanne.obj")

	g.cube = core.entity_add(engine.entities)
	cube := core.entity_get(engine.entities, g.cube)
	cube.kind = .Static
	cube.pos.x = 0
	cube.model = cube_ref

	for x in ([]f32{-3, 3, 5, 6, 6.5}) {
		su := core.entity_add(engine.entities)
		e := core.entity_get(engine.entities, su)
		e.kind = .Static
		e.pos = {x, 0, 0}
		e.model = suzanne_ref
	}
}

init :: proc() {
	fmt.println("hello from the game!")

	g.should_close = false
}

clicked: bool
captured: bool
update :: proc(dt: f32) {
	fmt.println("dt:", dt)

	if platform.os_key_state(.Key_Escape) == .Press {
		g.should_close = true
	}

	if platform.os_key_state(.Key_F5) == .Press do t.asd = 555
	if platform.os_key_state(.Key_F6) == .Press do t.asd = 666

	if platform.os_mouse_button_state(.Left) == .Press && !clicked {
		clicked = true
		platform.os_set_mouse_capture(!captured)
		captured = !captured
	}
	if platform.os_mouse_button_state(.Left) == .Release {
		clicked = false
	}

	// Mouse delta
	pos := platform.os_mouse_position()
	if mouse_last == 0 do mouse_last = pos // restore position after hot-reload
	mouse_delta := pos - mouse_last
	mouse_last = pos

	// Update camera
	camera := core.entity_get(engine.entities, g.camera)
	sensitivity := base.settings().mouse_sensitivity
	move: core.Camera_Move
	if platform.os_key_state(.Key_W) == .Press do move.forward += 1
	if platform.os_key_state(.Key_S) == .Press do move.forward -= 1
	if platform.os_key_state(.Key_D) == .Press do move.right += 1
	if platform.os_key_state(.Key_A) == .Press do move.right -= 1
	if platform.os_key_state(.Key_Space) == .Press do move.up += 1
	if platform.os_key_state(.Key_Left_Shift) == .Press do move.up -= 1
	core.camera_update(dt, camera, mouse_delta, sensitivity, move)

	// Rotate cube
	cube := core.entity_get(engine.entities, g.cube)
	cube.rot.y += .4 * dt
}

render :: proc() {  }

destroy :: proc() {
	fmt.println("bye")

	fmt.println(t.asd, t.qwe)
}

start := time.tick_now()

should_close :: proc() -> bool {
	elapsed := time.tick_since(start)
	seconds := time.duration_seconds(elapsed)
	// if seconds > 4 do return true

	return g.should_close
}

force_reload :: proc() -> bool {
	return platform.os_key_state(.Key_F5) == .Press
}

force_restart :: proc() -> bool {
	return platform.os_key_state(.Key_F6) == .Press
}
