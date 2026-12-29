// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Counts Rust heap allocation requests on the current thread only.

use std::{
    alloc::{GlobalAlloc, Layout, System},
    cell::Cell,
};

thread_local! {
    static REQUESTS: Cell<u64> = const { Cell::new(0) };
}

pub fn count() -> u64 {
    REQUESTS.get()
}

fn record() {
    // Allocator hooks cannot unwind, even during thread teardown.
    let _ = REQUESTS.try_with(|n| n.set(n.get().wrapping_add(1)));
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Counting;

// SAFETY: Every operation delegates directly to System. Recording only touches
// const-initialized, destructor-free thread-local storage and never allocates.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record();
        // SAFETY: Caller supplies a valid non-zero layout.
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record();
        // SAFETY: Caller supplies a valid non-zero layout.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        record();
        // SAFETY: System owns ptr and caller supplies a valid new size.
        unsafe { System.realloc(ptr, layout, size) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: System allocated ptr with this layout.
        unsafe { System.dealloc(ptr, layout) }
    }
}
