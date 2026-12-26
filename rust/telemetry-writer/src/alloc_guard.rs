// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Makes "no heap allocation after initialization" a tested property.
//!
//! Matches Longshore's `alloc_guard` pattern: install [`AllocGuard`] as the
//! `#[global_allocator]` in a test, simulation, or benchmark binary, then run
//! steady-state code inside [`sealed`]. Any allocation, reallocation, or free
//! on that thread while sealed aborts the process. The seal is per thread so
//! the test harness's own threads are free to allocate.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

thread_local! {
    static SEALED: Cell<bool> = const { Cell::new(false) };
}

/// Global allocator that aborts on any heap use on the current thread while
/// inside [`sealed`].
pub struct AllocGuard;

unsafe extern "C" {
    fn write(fd: i32, buf: *const core::ffi::c_void, n: usize) -> isize;
    fn abort() -> !;
}

#[cold]
fn violation(what: &'static str) -> ! {
    // Write straight to stderr with no formatting so violation reporting never allocates.
    let msg = b"alloc_guard: heap ";
    let tail = b" while sealed (allocation after initialization)\n";
    unsafe {
        let _: isize = write(2, msg.as_ptr().cast(), msg.len());
        let _: isize = write(2, what.as_ptr().cast(), what.len());
        let _: isize = write(2, tail.as_ptr().cast(), tail.len());
        abort()
    }
}

#[inline]
fn check(what: &'static str) {
    // `try_with` guards against TLS teardown. Unwinding panics are exempted so
    // the test harness can format the original assertion message instead of
    // aborting inside `violation`. Production builds use `panic = "abort"`.
    if SEALED.try_with(Cell::get).unwrap_or(false) && !std::thread::panicking() {
        violation(what);
    }
}

unsafe impl GlobalAlloc for AllocGuard {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        check("alloc");
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        check("free");
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        check("realloc");
        unsafe { System.realloc(ptr, layout, new_size) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        check("alloc");
        unsafe { System.alloc_zeroed(layout) }
    }
}

/// Restores the previous seal state on return or panic unwind.
struct Restore(bool);

impl Drop for Restore {
    fn drop(&mut self) {
        let _ = SEALED.try_with(|s| s.set(self.0));
    }
}

/// Runs `f` with heap allocation forbidden on the calling thread.
///
/// The return value `R` must not drop heap memory inside the sealed scope.
pub fn sealed<R>(f: impl FnOnce() -> R) -> R {
    let _restore = Restore(SEALED.with(|s| s.replace(true)));
    f()
}

/// Runs `f` with heap allocation permitted on the calling thread, even when
/// nested inside [`sealed`].
///
/// Reserved for sanctioned cold-path exceptions such as TLS handshakes.
/// Nothing on the steady-state data path may call this.
pub fn allow_alloc<R>(f: impl FnOnce() -> R) -> R {
    let _restore = Restore(SEALED.with(|s| s.replace(false)));
    f()
}
