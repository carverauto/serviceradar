// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Counts Rust heap allocation requests globally and on the current thread.

use std::{
    alloc::{GlobalAlloc, Layout, System},
    cell::Cell,
    sync::atomic::{AtomicU64, Ordering},
};

static GLOBAL_REQUESTS: AtomicU64 = AtomicU64::new(0);

thread_local! {
    static THREAD_REQUESTS: Cell<u64> = const { Cell::new(0) };
}

pub fn count() -> u64 {
    GLOBAL_REQUESTS.load(Ordering::Relaxed)
}

#[allow(dead_code)]
pub fn thread_count() -> u64 {
    THREAD_REQUESTS.get()
}

fn record() {
    GLOBAL_REQUESTS.fetch_add(1, Ordering::Relaxed);
    let _ = THREAD_REQUESTS.try_with(|n| n.set(n.get().wrapping_add(1)));
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Counting;

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record();
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record();
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        record();
        unsafe { System.realloc(ptr, layout, size) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}
