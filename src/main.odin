/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package sindri

import "core:fmt"
import "core:time"

import "sindri:base"
import "sindri:engine"
import "sindri:platform"

import "game:game"

VERSION :: #config(VERSION, "dev")

// -----------------------------------------
// Variables

arena: base.Arena

// -----------------------------------------
// Public functions

main :: proc() {
	fmt.println("hello world!", VERSION)

	arena = base.arena_init_static()
	defer base.arena_destroy(&arena)
	allocator := base.arena_allocator(&arena)

	// Hot reload development functionality
	base.hot_reload_init(VERSION, allocator)
	defer base.hot_reload_destroy()

	// Load game API & settings
	api := game.api_get()
	defer api.destroy()
	settings := base.settings()

	// Event systems
	base.event_bus_init(allocator)
	defer base.event_bus_destroy()

	base.event_subscribe(base.Key_Press_Event, test)

	// Listen for OS signals (SIGINT, SIGTERM)
	platform.signals_init()
	defer platform.signals_destroy()

	// Initialize Window
	platform.os_init(settings)
	platform.os_set_monitor(settings)
	platform.os_set_mouse_capture(settings.mouse_captured)
	defer platform.os_destroy()

	// Assets
	assets := new(engine.Assets, allocator)
	defer free(assets, allocator)
	defer engine.assets_destroy(assets)

	// Initialize GPU resources
	platform.instance_init(assets, settings, allocator)
	defer platform.instance_destroy()

	// Large Array of Entities
	entities := new(engine.Entities, allocator)
	defer free(entities, allocator)

	// Timeline
	timeline: base.Timeline
	base.timeline_init(
		&timeline,
		base.DEFAULT_TIMELINE_FILE,
		base.DEFAULT_TIMELINE_SIZE,
		base.DEFAULT_SNAPSHOT_INTERVAL,
		allocator,
	)
	defer base.timeline_destroy(&timeline)

	// Register engine API
	engine_api := engine.Engine_API {
		assets   = assets,
		entities = entities,
		timeline = &timeline,
	}
	api.register_api(&engine_api)

	// Register memory regions (new)
	base.timeline_register(
		&timeline,
		{"assets", assets, size_of(engine.Assets)},
	)
	base.timeline_register(
		&timeline,
		{"entities", entities, size_of(engine.Entities)},
	)

	// Register memory regions
	asset_size, a_err := base.snapshot_region_size("assets")    // dynamic size
	entity_size, e_err := base.snapshot_region_size("entities") // dynamic size
	if asset_size == 0 do asset_size = engine.asset_memory_size(assets)
	if entity_size == 0 do entity_size = engine.entity_memory_size(entities)
	base.snapshot_register_region("assets", assets, asset_size)
	base.snapshot_register_region("entities", entities, entity_size)
	api.register_memory()
	base.timeline_registration_complete(&timeline)

	// TODO:

	// Read memory snapshot
	fresh, l_err := base.timeline_load(&timeline)
	// fresh, l_err := base.snapshot_load()
	fmt.assertf(l_err == nil, "[main] failed to read snapshot", l_err)
	assets.allocator = allocator

	// Init
	if fresh {
		api.init_once()
	}
	else {
		engine.asset_reload_after_hot_reload(assets, "assets")
	}
	api.init()

	dt: f64
	gt: f64
	st: f64

	for !api.should_close() &&
	    !platform.os_should_close() &&
	    !base.should_close {

		start := time.tick_now()

		platform.os_poll_events()
		base.drain_event_queue()
		api.update(cast(f32)dt)
		base.snapshot_write()
		base.timeline_capture(&timeline)

		packet: engine.Render_Packet
		engine.render_packet_build(assets, entities, &packet)
		platform.frame(&packet)
		api.render()

		dt = time.duration_seconds(time.tick_since(start))
		gt += dt
		st += dt

		if st > 5 {
			st -= 5
			base.set_write_full_snapshot()
		}

		if api.force_reload() do base.force_reload()
		if api.force_restart() do base.force_restart()

		free_all(context.temp_allocator)
	}
}

test :: proc(e: ^base.Key_Press_Event, _: rawptr) -> bool {
	fmt.println("main: @@@@@@@@@@@", e)
	return true
}
