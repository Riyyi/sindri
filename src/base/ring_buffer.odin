/*
 * Copyright (C) 2026 Riyyi
 *
 * SPDX-License-Identifier: MIT
 */

package base

// -----------------------------------------
// Types

Ring_Buffer :: struct($T: typeid, $N: u32) where N > 0 {
	data: [N]T,
	zero: u32, // first item
	len:  u32,
}

// -----------------------------------------
// Public functions

// Returns the element from the ring buffer at the given index
ring_get :: proc(r: ^Ring_Buffer($T, $N), index: u32) -> ^T {
	ensure(r != nil, "[ring_buffer] pointer nil")
	ensure(index < r.len, "[ring_buffer] index %d out of range", index)

	return &r.data[(r.zero + index) % N]
}

// Pop the newest element from the ring buffer
ring_pop :: proc(r: ^Ring_Buffer($T, $N)) -> (^T, bool) {
	ensure(r != nil, "[ring_buffer] pointer nil")

	if r.len == 0 do return {}, false

	item := ring_get(r, r.len - 1)

	r.len -= 1

	return item, true
}

// Pop the oldest element from the ring buffer
ring_pop_front :: proc(r: ^Ring_Buffer($T, $N)) -> (^T, bool) {
	ensure(r != nil, "[ring_buffer] pointer nil")

	if r.len == 0 do return {}, false

	item := ring_get(r, 0)

	r.zero = (r.zero + 1) % N
	r.len -= 1

	return item, true
}

// Push an element to the ring buffer, overwriting the oldest if full
ring_push :: proc(r: ^Ring_Buffer($T, $N), value: T) {
	ensure(r != nil, "[ring_buffer] pointer nil")

	r.data[(r.zero + r.len) % N] = value

	if r.len < N {
		r.len += 1
	}
	else {
		r.zero = (r.zero + 1) % N
	}
}

// Push an element to the front of the ring buffer, overwriting the newest if full
ring_push_front :: proc(r: ^Ring_Buffer($T, $N), value: T) {
	ensure(r != nil, "[ring_buffer] pointer nil")

	r.zero = (r.zero + N - 1) % N
	r.data[r.zero] = value

	if r.len < N do r.len += 1
}

// Returns the maximum number of elements the ring buffer can hold
ring_size_of :: proc(r: ^Ring_Buffer($T, $N)) -> u32 {
	return N
}
