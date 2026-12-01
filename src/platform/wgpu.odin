/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package platform

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"

import "wgpu:wgpu"

import "sindri:base"
import "sindri:engine"

CAMERA_NEAR :: 0.1
CAMERA_FAR :: 100

INSTANCE_STRIDE :: 256 // minUniformBufferOffsetAlignment is guaranteed >= 256

// -----------------------------------------
// Types

// Updated once per frame
Camera_Uniform :: struct {
	mvp: base.Mat4,
}

// Updated once per material
Material_Uniform :: struct {
	dummy: f32,
}

// Updated once per mesh
Object_Uniform :: struct {
	transform: base.Mat4, // TODO: Change to translate+rot+scale, transform calc in shader
}

Material :: struct {
	bind_group:     wgpu.BindGroup,
	uniform_buffer: wgpu.Buffer,
}

// One GPU copy per unique mesh, indexed by Asset_Ref.idx
Mesh_GPU :: struct {
	gen:           u16,         // Asset_Ref.gen of the data that was uploaded
	vertex_buffer: wgpu.Buffer, // lazy-loaded
	index_buffer:  wgpu.Buffer, // lazy-loaded
	index_count:   u32,
}

// -----------------------------------------
// Variables

// Instance -> Surface -> Adapter -> Device -> Queue
state: struct {
	ctx:                        runtime.Context,
	os:                         OS,
	// ----------------------------------------
	instance:                   wgpu.Instance, // entry point: creates Adapter, Device and Surface
	surface:                    wgpu.Surface,  // handle to a presentable surface (e.g. a window)
	adapter:                    wgpu.Adapter,  // handle to physical GPU
	device:                     wgpu.Device,   // open connection to a GPU
	queue:                      wgpu.Queue,    // handle to command queue on a Device
	config:                     wgpu.SurfaceConfiguration,
	module:                     wgpu.ShaderModule,
	pipeline_layout:            wgpu.PipelineLayout,
	pipeline:                   wgpu.RenderPipeline,
	// ----------------------------------------
	capabilities:               wgpu.SurfaceCapabilities,
	vsync:                      bool,
	// ----------------------------------------
	depth_texture:              wgpu.Texture,
	depth_texture_view:         wgpu.TextureView,
	// ----------------------------------------
	camera_uniform_buffer:      wgpu.Buffer,
	camera_bind_group_layout:   wgpu.BindGroupLayout,
	camera_bind_group:          wgpu.BindGroup,
	camera_fov:                 f32,
	// ----------------------------------------
	material_bind_group_layout: wgpu.BindGroupLayout,
	default_material:           Material, // one material, baked at init
	// ----------------------------------------
	objects_bind_group_layout:  wgpu.BindGroupLayout,
	meshes:                     [engine.ASSETS_MAX]Mesh_GPU, // shadow of the asset store
	instances_uniform:          wgpu.Buffer,                 // every transform, one buffer
	instances_bind_group:       wgpu.BindGroup,              // bound with a dynamic offset
	assets:                     ^engine.Assets,
	// ----------------------------------------
	diffuse_texture:            wgpu.Texture,
	diffuse_texture_view:       wgpu.TextureView,
	diffuse_sampler:            wgpu.Sampler,
}

// -----------------------------------------
// Constructor/destructor

instance_init :: proc(
	a: ^engine.Assets,
	settings: base.Settings,
	allocator := context.allocator,
) {
	state.ctx = context

	state.assets = a

	wgpu.SetLogCallback(log_callback, nil)
	wgpu.SetLogLevel(.Warn)

	// Instance
	state.instance = wgpu.CreateInstance(nil)
	if state.instance == nil {
		panic("[wgpu] WebGPU is not supported")
	}

	// Surface
	state.surface = os_get_surface(state.instance)

	// Adapter
	wgpu.InstanceRequestAdapter(
		state.instance,
		&{compatibleSurface = state.surface},
		{callback = on_adapter},
	)

	// Present modes
	get_present_modes()
	state.vsync = settings.vsync
	state.camera_fov = settings.fov

	// Device
	wgpu.AdapterRequestDevice(state.adapter, nil, {callback = on_device})
}

instance_destroy :: proc() {
	wgpu.TextureViewRelease(state.depth_texture_view)
	wgpu.TextureRelease(state.depth_texture)

	wgpu.SamplerRelease(state.diffuse_sampler)
	wgpu.TextureViewRelease(state.diffuse_texture_view)
	wgpu.TextureRelease(state.diffuse_texture)

	wgpu.BufferRelease(state.camera_uniform_buffer)
	wgpu.BindGroupRelease(state.camera_bind_group)
	wgpu.BindGroupLayoutRelease(state.camera_bind_group_layout)

	for &mesh in state.meshes {
		if mesh.vertex_buffer != nil {
			wgpu.BufferRelease(mesh.vertex_buffer)
			wgpu.BufferRelease(mesh.index_buffer)
		}
	}

	wgpu.BufferRelease(state.instances_uniform)
	wgpu.BindGroupRelease(state.instances_bind_group)
	wgpu.BindGroupLayoutRelease(state.objects_bind_group_layout)

	wgpu.BufferRelease(state.default_material.uniform_buffer)
	wgpu.BindGroupRelease(state.default_material.bind_group)
	wgpu.BindGroupLayoutRelease(state.material_bind_group_layout)

	wgpu.RenderPipelineRelease(state.pipeline)
	wgpu.PipelineLayoutRelease(state.pipeline_layout)
	wgpu.ShaderModuleRelease(state.module)
	wgpu.QueueRelease(state.queue)
	wgpu.DeviceRelease(state.device)
	wgpu.SurfaceCapabilitiesFreeMembers(state.capabilities)
	wgpu.AdapterRelease(state.adapter)
	wgpu.SurfaceRelease(state.surface)
	wgpu.InstanceRelease(state.instance)
}

// -----------------------------------------
// Public functions

log_callback :: proc "c" (
	level: wgpu.LogLevel,
	message: string,
	userdata: rawptr,
) {
	context = state.ctx
	fmt.eprintfln("[wgpu:%v] %v", level, message)
}

resize :: proc "c" () {
	context = state.ctx

	if state.surface == nil || state.device == nil do return

	state.config.width, state.config.height = os_get_framebuffer_size()
	wgpu.SurfaceConfigure(state.surface, &state.config)

	create_depth_texture()
}

frame :: proc "c" (packet: ^engine.Render_Packet) {
	context = state.ctx

	// Recompute and re-upload the camera matrix every frame, for pos/rot/aspect
	upload_camera(
		state.queue,
		state.camera_uniform_buffer,
		framebuffer_aspect(),
		packet.camera,
	)

	surface_texture := wgpu.SurfaceGetCurrentTexture(state.surface)
	switch surface_texture.status {
		case .SuccessOptimal, .SuccessSuboptimal:
		// All good, could handle suboptimal here.
		case .Timeout, .Outdated, .Lost:
			// Skip this frame, and re-configure surface.
			if surface_texture.texture != nil {
				wgpu.TextureRelease(surface_texture.texture)
			}
			resize()
			return
		case .Occluded:
			// Window is occluded (e.g. minimized), skip this frame.
			return
		case .Error:
			// Fatal error
			fmt.panicf(
				"[wgpu] triangle get_current_texture status=%v",
				surface_texture.status,
			)
	}
	defer wgpu.TextureRelease(surface_texture.texture)

	frame := wgpu.TextureCreateView(surface_texture.texture, nil)
	defer wgpu.TextureViewRelease(frame)

	command_encoder := wgpu.DeviceCreateCommandEncoder(state.device, nil)
	defer wgpu.CommandEncoderRelease(command_encoder)

	render_pass_encoder := wgpu.CommandEncoderBeginRenderPass(
		command_encoder,
		&{
			colorAttachmentCount = 1,
			colorAttachments = &wgpu.RenderPassColorAttachment {
				view = frame,
				loadOp = .Clear,
				storeOp = .Store,
				depthSlice = wgpu.DEPTH_SLICE_UNDEFINED,
				clearValue = {55 / 255.0, 73 / 255.0, 73 / 255.0, 1},
			},
			depthStencilAttachment = &wgpu.RenderPassDepthStencilAttachment {
				view = state.depth_texture_view,
				depthLoadOp = .Clear,
				depthStoreOp = .Store,
				depthClearValue = 1.0,
			},
		},
	)

	wgpu.RenderPassEncoderSetPipeline(render_pass_encoder, state.pipeline)

	// Uniform group 0, camera MVP matrix
	wgpu.RenderPassEncoderSetBindGroup(
		render_pass_encoder,
		0,
		state.camera_bind_group,
		dynamicOffsets = nil, // reuse bind group af different byte offsets, per binding
	)

	// Uniform group 1, the default material
	wgpu.RenderPassEncoderSetBindGroup(
		render_pass_encoder,
		1,
		state.default_material.bind_group,
		dynamicOffsets = nil, // reuse bind group af different byte offsets, per binding
	)

	// Draw every packet instance
	for &inst, i in packet.instances {
		m := &state.meshes[inst.model.idx]

		// Lazy upload, first frame that needs a mesh pays for it
		if m.gen != inst.model.gen {
			asset := engine.asset_get(state.assets, inst.model)
			upload_mesh(asset, inst.model, m)
		}
		if m.vertex_buffer == nil do continue // logged once in mesh_upload

		// Fill slot i with instance transform
		wgpu.QueueWriteBuffer(
			state.queue,
			state.instances_uniform,
			cast(u64)i * INSTANCE_STRIDE, // bufferOffset = which slot to fill
			&inst.transform,
			size_of(Object_Uniform),
		)

		// Uniform group 2, this instance's transform
		wgpu.RenderPassEncoderSetBindGroup(
			render_pass_encoder,
			2,
			state.instances_bind_group,
			dynamicOffsets = {cast(u32)(i * INSTANCE_STRIDE)}, // per-draw
		)

		wgpu.RenderPassEncoderSetVertexBuffer(
			render_pass_encoder,
			slot = 0,
			buffer = m.vertex_buffer,
			offset = 0,             // offset into buffer to start from
			size = wgpu.WHOLE_SIZE, // x bytes of the buffer to use
		)

		wgpu.RenderPassEncoderSetIndexBuffer(
			render_pass_encoder,
			buffer = m.index_buffer,
			format = .Uint16,       // type of each element in the buffer
			offset = 0,             // offset into buffer to start from
			size = wgpu.WHOLE_SIZE, // x bytes of the buffer to use
		)

		wgpu.RenderPassEncoderDrawIndexed(
			render_pass_encoder,
			m.index_count,
			instanceCount = 1, // draw x instance(s) of the mesh
			firstIndex = 0,    // offset into buffer to start from, useful for drawing sub-mesh
			baseVertex = 0,    // value added to index before vertex fetch, useful for multi-mesh vertex buffers
			firstInstance = 0, // number to start instance index from
		)
	}

	wgpu.RenderPassEncoderEnd(render_pass_encoder)
	wgpu.RenderPassEncoderRelease(render_pass_encoder)

	command_buffer := wgpu.CommandEncoderFinish(command_encoder, nil)
	defer wgpu.CommandBufferRelease(command_buffer)

	wgpu.QueueSubmit(state.queue, {command_buffer})
	wgpu.SurfacePresent(state.surface)
}

// -----------------------------------------
// Private functions

@(private = "file")
on_adapter :: proc "c" (
	status: wgpu.RequestAdapterStatus,
	adapter: wgpu.Adapter,
	message: string,
	userdata1: rawptr,
	userdata2: rawptr,
) {
	context = state.ctx
	if status != .Success || adapter == nil {
		fmt.panicf("[wgpu] request adapter failure: [%v] %s", status, message)
	}
	state.adapter = adapter
}

@(private = "file")
on_device :: proc "c" (
	status: wgpu.RequestDeviceStatus,
	device: wgpu.Device,
	message: string,
	userdata1: rawptr,
	userdata2: rawptr,
) {
	context = state.ctx
	if status != .Success || device == nil {
		fmt.panicf("[wgpu] request device failure: [%v] %s", status, message)
	}
	state.device = device

	state.queue = wgpu.DeviceGetQueue(state.device)

	width, height := os_get_framebuffer_size()

	state.config = wgpu.SurfaceConfiguration {
		device      = state.device,
		usage       = {.RenderAttachment},
		format      = .BGRA8Unorm,
		width       = width,
		height      = height,
		presentMode = pick_present_mode(state.vsync),
		alphaMode   = .Opaque,
	}
	wgpu.SurfaceConfigure(state.surface, &state.config)

	// ----------------------------------------
	// Depth buffer

	create_depth_texture()

	// ----------------------------------------
	// Compile shader

	camera_struct := to_wgsl_struct(Camera_Uniform, "Camera")
	defer delete(camera_struct)
	vertex_input_struct := to_wgsl_struct(
		engine.Vertex,
		"VertexInput",
		locations = true,
	)
	defer delete(vertex_input_struct)

	material_struct := to_wgsl_struct(Material_Uniform, "Material")
	defer delete(material_struct)

	renderable_struct := to_wgsl_struct(Object_Uniform, "Renderable")
	defer delete(renderable_struct)

	shader := fmt.tprintf(
		`
	%s
	%s
	%s

	// Changes every frame
	@group(0) @binding(0) var<uniform> c: Camera;

	// Changes per material
	@group(1) @binding(0) var<uniform> m: Material;
	@group(1) @binding(1) var t_diffuse: texture_2d<f32>;
	@group(1) @binding(2) var s_diffuse: sampler;

	// Changes per instance
	@group(2) @binding(0) var<uniform> r: Renderable;

	%s

	struct VertexOutput {{
		@builtin(position) position: vec4<f32>,
		@location(0) col: vec3<f32>,
		@location(1) uv: vec2<f32>,
	}};

	@vertex
	fn vs_main(in: VertexInput) -> VertexOutput {{
		var out: VertexOutput;
		out.position = c.mvp * r.transform * vec4<f32>(in.pos, 1.0);
		out.col = in.col;
		out.uv = in.uv;
		return out;
	}}

	@fragment
	fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {{
		return textureSample(t_diffuse, s_diffuse, in.uv) * vec4<f32>(in.col, 1.0);
	}}
	`,
		camera_struct,
		material_struct,
		renderable_struct,
		vertex_input_struct,
	)

	state.module = wgpu.DeviceCreateShaderModule(
		state.device,
		&{
			nextInChain = &wgpu.ShaderSourceWGSL {
				sType = .ShaderSourceWGSL,
				code = shader,
			},
		},
	)

	// ----------------------------------------
	// Camera uniform: buffer, then the baked layout it will be read through

	state.camera_uniform_buffer = wgpu.DeviceCreateBuffer(
		state.device,
		&{
			label = "camera uniform",
			usage = {.Uniform, .CopyDst}, // shader reads, queue writes
			size  = cast(u64)size_of(Camera_Uniform),
		},
	)

	camera_layout_entries := [?]wgpu.BindGroupLayoutEntry {
		{
			binding = 0, // slot 0
			visibility = {.Vertex},
			buffer = {
				type = .Uniform,
				minBindingSize = cast(u64)size_of(Camera_Uniform),
			},
		},
	}
	state.camera_bind_group_layout = wgpu.DeviceCreateBindGroupLayout(
		state.device,
		&{
			label = "camera layout",
			entryCount = len(camera_layout_entries),
			entries = raw_data(camera_layout_entries[:]),
		},
	)

	// ----------------------------------------
	// Material baked layout

	material_layout_entries := [?]wgpu.BindGroupLayoutEntry {
		{
			binding = 0, // slot 0
			visibility = {.Fragment},
			buffer = {
				type = .Uniform,
				minBindingSize = cast(u64)size_of(Material_Uniform),
			},
		},
		{
			binding = 1, // slot 1
			visibility = {.Fragment},
			texture = {
				sampleType = .Float,
				viewDimension = ._2D,
				multisampled = false,
			},
		},
		{
			binding = 2, // slot 2
			visibility = {.Fragment},
			sampler = {type = .Filtering},
		},
	}
	state.material_bind_group_layout = wgpu.DeviceCreateBindGroupLayout(
		state.device,
		&{
			label = "material layout",
			entryCount = len(material_layout_entries),
			entries = raw_data(material_layout_entries[:]),
		},
	)

	// ----------------------------------------
	// Renderable baked layout

	renderable_layout_entries := [?]wgpu.BindGroupLayoutEntry {
		{
			binding = 0, // slot 0
			visibility = {.Vertex},
			buffer = {
				type             = .Uniform,
				minBindingSize   = cast(u64)size_of(Object_Uniform),
				hasDynamicOffset = true, // per-draw offset in SetBindGroup
			},
		},
	}
	state.objects_bind_group_layout = wgpu.DeviceCreateBindGroupLayout(
		state.device,
		&{
			label = "renderable layout",
			entryCount = len(renderable_layout_entries),
			entries = raw_data(renderable_layout_entries[:]),
		},
	)

	// ----------------------------------------
	// Diffuse texture + sampler

	state.diffuse_texture, state.diffuse_texture_view, state.diffuse_sampler =
		create_diffuse_texture(state.device, state.queue)

	// ----------------------------------------
	// Buffer shape

	vertex_attributes := to_vertex_attributes(engine.Vertex)

	vertex_layout := wgpu.VertexBufferLayout {
			stepMode       = .Vertex,
			arrayStride    = size_of(engine.Vertex),
			attributeCount = len(vertex_attributes),
			attributes     = raw_data(vertex_attributes),
		}

	// ----------------------------------------
	// Render pipeline

	group_layouts := [?]wgpu.BindGroupLayout {
		state.camera_bind_group_layout,
		state.material_bind_group_layout,
		state.objects_bind_group_layout,
	}
	state.pipeline_layout = wgpu.DeviceCreatePipelineLayout(
		state.device,
		&{
			bindGroupLayoutCount = len(group_layouts),
			bindGroupLayouts = raw_data(group_layouts[:]),
		},
	)

	state.pipeline = wgpu.DeviceCreateRenderPipeline(
		state.device,
		&{
			label = "pipeline",
			layout = state.pipeline_layout,
			vertex = {
				module = state.module,
				entryPoint = "vs_main",
				bufferCount = 1,
				buffers = &vertex_layout,
			},
			fragment = &{
				module = state.module,
				entryPoint = "fs_main",
				targetCount = 1,
				targets = &wgpu.ColorTargetState {
					format = .BGRA8Unorm,
					writeMask = wgpu.ColorWriteMaskFlags_All,
				},
			},
			primitive = {topology = .TriangleList},
			multisample = {count = 1, mask = 0xFFFFFFFF},
			depthStencil = &wgpu.DepthStencilState {
				format = .Depth24Plus,
				depthWriteEnabled = .True,
				depthCompare = .Less,
			},
		},
	)

	// ----------------------------------------
	// Camera bind group

	camera_entries := [?]wgpu.BindGroupEntry {
		{
			binding = 0, // slot 0
			buffer  = state.camera_uniform_buffer,
			offset  = 0, // offset into buffer to start from
			size    = cast(u64)size_of(Camera_Uniform),
		},
	}
	state.camera_bind_group = wgpu.DeviceCreateBindGroup(
		state.device,
		&{
			label = "camera bind group",
			layout = state.camera_bind_group_layout,
			entryCount = len(camera_entries),
			entries = raw_data(camera_entries[:]),
		},
	)

	// ----------------------------------------
	// Material bind group; default material, baked once

	material_uniform_buffer := wgpu.DeviceCreateBuffer(
		state.device,
		&{
			label = "material uniform",
			usage = {.Uniform, .CopyDst}, // shader reads, queue writes
			size  = cast(u64)size_of(Material_Uniform),
		},
	)
	material_uniform := Material_Uniform{}
	wgpu.QueueWriteBuffer(
		state.queue,
		material_uniform_buffer,
		0, // bufferOffset = offset into buffer to start from
		&material_uniform,
		size_of(Material_Uniform),
	)

	material_entries := [?]wgpu.BindGroupEntry {
		{
			binding = 0, // slot 0
			buffer  = material_uniform_buffer,
			offset  = 0,
			size    = cast(u64)size_of(Material_Uniform),
		},
		{binding = 1, textureView = state.diffuse_texture_view},
		{binding = 2, sampler = state.diffuse_sampler},
	}
	material_bind_group := wgpu.DeviceCreateBindGroup(
		state.device,
		&{
			label = "material bind group",
			layout = state.material_bind_group_layout,
			entryCount = len(material_entries),
			entries = raw_data(material_entries[:]),
		},
	)
	state.default_material = {
		bind_group     = material_bind_group,
		uniform_buffer = material_uniform_buffer,
	}

	// ----------------------------------------
	// Instances bind group; one buffer and bind group with dynamic offsets

	state.instances_uniform = wgpu.DeviceCreateBuffer(
		state.device,
		&{
			label = "instances uniform",
			usage = {.Uniform, .CopyDst},                                     // shader reads, queue writes
			size  = cast(u64)(engine.RENDER_INSTANCES_MAX * INSTANCE_STRIDE), // 1 MiB
		},
	)
	assert(
		size_of(Object_Uniform) < INSTANCE_STRIDE,
		"[wgpu] uniform grew past instance stride",
	)

	instance_entries := [?]wgpu.BindGroupEntry {
		{
			binding = 0, // slot 0
			buffer  = state.instances_uniform,
			offset  = 0,                                // window base; the dynamic offset slides it per draw
			size    = cast(u64)size_of(Object_Uniform), // NOTE: one window, not the full buffer
		},
	}
	state.instances_bind_group = wgpu.DeviceCreateBindGroup(
		state.device,
		&{
			label = "instances bind group",
			layout = state.objects_bind_group_layout,
			entryCount = len(instance_entries),
			entries = raw_data(instance_entries[:]),
		},
	)
}

@(private = "file")
get_present_modes :: proc() {
	capabilities, status := wgpu.SurfaceGetCapabilities(
		state.surface,
		state.adapter,
	)
	if status != .Success {
		fmt.panicf("[wgpu] surface capabilities failure: [%v]", status)
	}
	state.capabilities = capabilities

	present_modes := capabilities.presentModes[:capabilities.presentModeCount]
	fmt.println("[wgpu] supported present modes", present_modes)
}

@(private = "file")
pick_present_mode :: proc(vsync: bool) -> wgpu.PresentMode {
	present_modes := state.capabilities.presentModes[:state.capabilities.presentModeCount]

	if len(present_modes) == 0 do return .Fifo

	// Mimmick wgpu auto Vsync behavior
	// https://docs.rs/wgpu/latest/wgpu/enum.PresentMode.html
	if vsync {
		if slice.contains(present_modes, wgpu.PresentMode.FifoRelaxed) {
			return .FifoRelaxed // Adaptive Vsync
		}
	}
	else {
		if slice.contains(present_modes, wgpu.PresentMode.Immediate) {
			return .Immediate // Vsync Off
		}
		if slice.contains(present_modes, wgpu.PresentMode.Mailbox) {
			return .Mailbox // Fast Vsync
		}
	}

	return .Fifo // Vsync On
}

// Depth buffer: same size as the surface, should get recreated on resize
@(private = "file")
create_depth_texture :: proc() {
	if state.depth_texture != nil {
		wgpu.TextureViewRelease(state.depth_texture_view)
		wgpu.TextureRelease(state.depth_texture)
	}

	state.depth_texture = wgpu.DeviceCreateTexture(
		state.device,
		&{
			label = "depth texture",
			usage = {.RenderAttachment},
			dimension = ._2D,
			size = {
				width = state.config.width,
				height = state.config.height,
				depthOrArrayLayers = 1,
			},
			format = .Depth24Plus,
			mipLevelCount = 1,
			sampleCount = 1,
		},
	)
	state.depth_texture_view = wgpu.TextureCreateView(state.depth_texture, nil)
}

@(private = "file")
framebuffer_aspect :: proc() -> f32 {
	width, height := os_get_framebuffer_size()
	if height == 0 {
		return 1
	}
	return cast(f32)width / cast(f32)height
}

// Perspective projection, WebGPU flavour
@(private = "file")
camera_perspective :: proc(fovy_degrees, aspect, near, far: f32) -> base.Mat4 {
	gl := linalg.matrix4_perspective(
		fovy_degrees * math.PI / 180.0,
		aspect,
		near,
		far,
	)
	// GL's clip space is [-1, 1] and WebGPU's clip space is [0, 1],
	// so fold z with a remap: z' = 1/2 z + 1/2 w
	remap := linalg.identity(base.Mat4)
	remap[2, 2] = 0.5
	remap[2, 3] = 0.5
	return remap * gl
}

@(private = "file")
camera_mvp :: proc(aspect: f32, camera: engine.Render_Camera) -> base.Mat4 {
	projection := camera_perspective(
		state.camera_fov,
		aspect,
		CAMERA_NEAR,
		CAMERA_FAR,
	)

	yaw := linalg.matrix4_rotate(camera.rot.y, {0, 1, 0})
	pitch := linalg.matrix4_rotate(camera.rot.x, {1, 0, 0})
	rotation := yaw * pitch

	forward := (rotation * base.Vec4{0, 0, -1, 0}).xyz
	up := (rotation * base.Vec4{0, 1, 0, 0}).xyz

	view := linalg.matrix4_look_at_f32(camera.pos, camera.pos + forward, up)
	// model = identity: the loader already centered the model at the origin
	return projection * view // * model
}

@(private = "file")
upload_camera :: proc(
	queue: wgpu.Queue,
	buffer: wgpu.Buffer,
	aspect: f32,
	camera: engine.Render_Camera,
) {
	uniforms := Camera_Uniform {
		mvp = camera_mvp(aspect, camera),
	}
	// bufferOffset = offset into buffer to start from
	wgpu.QueueWriteBuffer(queue, buffer, 0, &uniforms, size_of(Camera_Uniform))
}

// Upload mesh per (idx, gen) pair, `mesh` is the shadow-table slot
@(private = "file")
upload_mesh :: proc(a: ^engine.Asset, ref: engine.Asset_Ref, mesh: ^Mesh_GPU) {
	// Release previous GPU copies
	if mesh.vertex_buffer != nil {
		wgpu.BufferRelease(mesh.vertex_buffer)
		wgpu.BufferRelease(mesh.index_buffer)
		mesh.vertex_buffer = nil
		mesh.index_buffer = nil
	}

	mesh.gen = ref.gen // consumed, even if the data turns out missing

	model, model_ok := a.data.(engine.Model)
	if !model_ok || len(model.vertices) == 0 {
		fmt.eprintfln(
			"[wgpu] model idx %d has no vertex data, skipping",
			ref.idx,
		)
		return
	}

	mesh.vertex_buffer = wgpu.DeviceCreateBuffer(
		state.device,
		&{
			label = "mesh vertices",
			usage = {.Vertex, .CopyDst}, // shader reads, queue writes
			size  = cast(u64)(len(model.vertices) * size_of(engine.Vertex)),
		},
	)
	wgpu.QueueWriteBuffer(
		state.queue,
		mesh.vertex_buffer,
		0, // bufferOffset = offset into buffer to start from
		raw_data(model.vertices),
		cast(uint)(len(model.vertices) * size_of(engine.Vertex)),
	)

	mesh.index_buffer = wgpu.DeviceCreateBuffer(
		state.device,
		&{
			label = "mesh indices",
			usage = {.Index, .CopyDst}, // shader reads, queue writes
			size  = cast(u64)(len(model.indices) * size_of(u16)),
		},
	)
	wgpu.QueueWriteBuffer(
		state.queue,
		mesh.index_buffer,
		0,
		raw_data(model.indices),
		cast(uint)(len(model.indices) * size_of(u16)),
	)

	mesh.index_count = cast(u32)len(model.indices)
}

// Test 256x256 checkerboard texture, uploaded once
@(private = "file")
create_diffuse_texture :: proc(
	device: wgpu.Device,
	queue: wgpu.Queue,
) -> (
	wgpu.Texture,
	wgpu.TextureView,
	wgpu.Sampler,
) {
	width, height: u32 = 256, 256
	pixels := make([]u8, width * height * 4)
	defer delete(pixels)

	for y in 0 ..< height {
		for x in 0 ..< width {
			checker := ((x / 32) + (y / 32)) % 2 == 0
			idx := (y * width + x) * 4
			if checker {
				pixels[idx + 0] = 240
				pixels[idx + 1] = 240
				pixels[idx + 2] = 240
				pixels[idx + 3] = 255
			}
			else {
				pixels[idx + 0] = 64
				pixels[idx + 1] = 64
				pixels[idx + 2] = 64
				pixels[idx + 3] = 255
			}
		}
	}

	texture := wgpu.DeviceCreateTexture(
		device,
		&{
			label = "diffuse texture",
			usage = {.TextureBinding, .CopyDst}, // shader samples, queue writes
			dimension = ._2D,
			size = {width = width, height = height, depthOrArrayLayers = 1},
			format = .RGBA8Unorm,
			mipLevelCount = 1,
			sampleCount = 1,
		},
	)

	// Upload texture to GPU
	wgpu.QueueWriteTexture(
		queue,
		&{texture = texture, mipLevel = 0, origin = {0, 0, 0}, aspect = .All}, // destination
		raw_data(pixels),
		len(pixels),
		&{offset = 0, bytesPerRow = width * 4, rowsPerImage = height}, // data layout
		&{width = width, height = height, depthOrArrayLayers = 1},     // 3D extent
	)

	view := wgpu.TextureCreateView(texture, nil)

	sampler := wgpu.DeviceCreateSampler(
		device,
		&{
			addressModeU = .Repeat,
			addressModeV = .Repeat,
			magFilter = .Nearest,
			minFilter = .Nearest,
			mipmapFilter = .Nearest,
			maxAnisotropy = 1,
		},
	)

	return texture, view, sampler
}
