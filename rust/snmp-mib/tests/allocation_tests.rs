//! trapd looks up every variable of every trap, so a lookup must not allocate.

use snmp_mib::{Catalog, Definition, Kind, write_catalog};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

thread_local! {
    static ALLOCATIONS: Cell<usize> = const { Cell::new(0) };
}

struct Counting;

// SAFETY: every call is passed on unchanged to the system allocator. The counter is a
// constant-initialised thread local without a destructor, so it does not allocate.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATIONS.set(ALLOCATIONS.get() + 1);
        // SAFETY: the caller keeps the contract of `alloc`.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        // SAFETY: the block came from `alloc`, which returns blocks of the system allocator.
        unsafe { System.dealloc(block, layout) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

#[test]
fn a_lookup_does_not_allocate() {
    let level = [1, 3, 6, 1, 4, 1, 99999, 2];
    let low = [1, 3, 6, 1, 4, 1, 99999, 0, 1];
    let definitions = [
        Definition::new(
            level.to_vec(),
            "tankLevel",
            "ACME-TANK-MIB",
            "acme",
            Kind::Scalar,
        )
        .with_units("litres")
        .with_enumeration(vec![(1, "empty".into())]),
        Definition::new(
            low.to_vec(),
            "tankLow",
            "ACME-TANK-MIB",
            "acme",
            Kind::Notification,
        )
        .with_objects(vec![("tankLevel".into(), level.to_vec())]),
    ];
    let catalog = Catalog::from_bytes(&write_catalog(&definitions).unwrap()).unwrap();
    let instance = [1, 3, 6, 1, 4, 1, 99999, 2, 0];

    let before = ALLOCATIONS.get();
    let (entry, _) = catalog.longest_prefix(&instance).unwrap();
    let label = entry.enumeration().unwrap().label(1);
    let object = catalog.get(&low).unwrap().objects().next().unwrap();
    let numbers = object.oid().count();
    let allocated = ALLOCATIONS.get() - before;

    assert_eq!(allocated, 0);
    assert_eq!(
        (entry.units(), label, numbers),
        (Some("litres"), Some("empty"), 8)
    );
}
