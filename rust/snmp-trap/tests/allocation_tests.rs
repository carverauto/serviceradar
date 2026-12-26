use crate::allocator::allocations_of;
use crate::wire::{SNMP_TRAP_OID, SYS_UP_TIME, trap_v1, trap_v2c, varbind, vendor_oid};
use snmp_trap::{Batcher, Trap};
use std::fmt::Write;
use std::net::{IpAddr, Ipv4Addr};
use std::time::Duration;

/// An interface trap as both SNMP versions send it.
fn typical_traps() -> [Vec<u8>; 2] {
    let interface = [
        varbind(&[0x2b, 6, 1, 2, 1, 2, 2, 1, 1, 7], 0x02, &[7]),
        varbind(&[0x2b, 6, 1, 2, 1, 2, 2, 1, 2, 7], 0x04, b"ethernet7"),
        varbind(&[0x2b, 6, 1, 2, 1, 2, 2, 1, 8, 7], 0x02, &[2]),
        varbind(&vendor_oid(&[1]), 0x46, &[1, 2, 3, 4, 5]),
    ]
    .concat();
    let identity = [
        varbind(SYS_UP_TIME, 0x43, &[1, 0]),
        varbind(SNMP_TRAP_OID, 0x06, &[0x2b, 6, 1, 6, 3, 1, 1, 5, 3]),
    ]
    .concat();
    [
        trap_v1(&vendor_oid(&[7]), 2, &[0], &interface),
        trap_v2c(&[identity, interface].concat()),
    ]
}

/// A second of traps from many sources, which closes batches by count and by
/// age. Returns how many batches left.
fn receive(
    traps: &[Vec<u8>],
    batcher: &mut Batcher,
    record: &mut String,
    start: Duration,
) -> usize {
    let mut batches = 0;
    for turn in 0..1_000 {
        let now = start + Duration::from_millis(turn);
        for (position, datagram) in traps.iter().cycle().take(100).enumerate() {
            let trap = Trap::decode(datagram).unwrap();
            // Stands in for the record that a worker writes into its own buffer.
            record.clear();
            write!(record, "{} {:?}", trap.oid().unwrap(), trap.uptime()).unwrap();
            for varbind in trap.varbinds {
                write!(record, " {:?}", varbind.unwrap()).unwrap();
            }
            // Half of the traps come from one busy source.
            let host = if position % 2 == 0 { 1 } else { position as u8 };
            let source: IpAddr = Ipv4Addr::new(192, 0, 2, host).into();
            batcher.push(source, record.as_bytes(), now);
        }
        while let Some(batch) = batcher.next_sealed(now) {
            batches += 1;
            batcher.recycle(batch);
        }
    }
    batches
}

#[test]
fn decoding_and_batching_do_not_allocate_after_the_first_second() {
    let traps = typical_traps();
    let mut batcher = Batcher::new();
    let mut record = String::new();
    let second = Duration::from_secs(1);
    let warm_up = allocations_of(|| {
        receive(&traps, &mut batcher, &mut record, second);
    });
    assert!(warm_up > 0, "the allocator counts");

    let mut batches = 0;
    let allocations = allocations_of(|| {
        batches = receive(&traps, &mut batcher, &mut record, 2 * second);
    });
    assert_eq!(allocations, 0);
    assert!(batches > 100);
}
