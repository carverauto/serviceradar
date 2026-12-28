use crate::wire::{COMMUNITY, INFORM, decode_inform, element, inform, message, notification};
use crate::wire::{varbind, vendor_oid};
use snmp_trap::{Answer, Arrival, BatchId, Batcher, InformTracker};
use std::net::SocketAddr;
use std::time::Duration;

const START: Duration = Duration::from_secs(1000);

fn sender(port: u16) -> SocketAddr {
    ([192, 0, 2, 1], port).into()
}

/// The IDs of this many batches of one inform each.
fn batches<const N: usize>() -> [BatchId; N] {
    let mut batcher = Batcher::new();
    std::array::from_fn(|_| {
        let id = batcher.push(sender(0).ip(), b"record", START);
        batcher.seal_all();
        id
    })
}

fn is_new(tracker: &mut InformTracker, from: SocketAddr, datagram: &[u8], now: Duration) -> bool {
    let arrival = tracker.arrival(from, &decode_inform(datagram), now);
    matches!(arrival, Arrival::New)
}

/// Whether the inform is remembered as one that will be answered.
fn store(
    tracker: &mut InformTracker,
    batch: BatchId,
    from: SocketAddr,
    datagram: &[u8],
    now: Duration,
) -> bool {
    assert!(is_new(tracker, from, datagram, now));
    tracker.wait_for(batch, from, &decode_inform(datagram), now)
}

fn sent(answers: Vec<Answer>) -> Vec<(SocketAddr, Vec<u8>)> {
    answers
        .into_iter()
        .map(|answer| (answer.to, answer.bytes))
        .collect()
}

/// The answer to `wire::inform`.
fn response(request_id: u8) -> Vec<u8> {
    let varbinds = varbind(&vendor_oid(&[1]), 0x04, b"ethernet7");
    notification(0xa2, &[request_id], &varbinds)
}

#[test]
fn an_inform_is_answered_once_when_its_batch_is_stored() {
    let [first, second] = batches();
    let mut tracker = InformTracker::new();
    assert!(store(&mut tracker, first, sender(1), &inform(5), START));
    assert!(store(&mut tracker, first, sender(2), &inform(6), START));
    assert!(store(&mut tracker, second, sender(3), &inform(7), START));

    // Retransmissions are not stored, and there is nothing to answer yet.
    let again = tracker.arrival(sender(1), &decode_inform(&inform(5)), START);
    assert!(matches!(again, Arrival::Waiting));

    assert_eq!(
        sent(tracker.batch_stored(first, START)),
        [(sender(1), response(5)), (sender(2), response(6))]
    );
    assert!(tracker.batch_stored(first, START).is_empty());
}

#[test]
fn a_retransmission_of_a_stored_inform_is_answered_at_once() {
    let [batch] = batches();
    let mut tracker = InformTracker::new();
    store(&mut tracker, batch, sender(1), &inform(5), START);
    tracker.batch_stored(batch, START);

    let Arrival::Stored(answer) = tracker.arrival(sender(1), &decode_inform(&inform(5)), START)
    else {
        panic!("the inform is stored");
    };
    assert_eq!(sent(vec![answer]), [(sender(1), response(5))]);
}

#[test]
fn address_port_and_request_id_tell_informs_apart() {
    let [batch] = batches();
    let mut tracker = InformTracker::new();
    store(&mut tracker, batch, sender(1), &inform(5), START);

    let other_address = SocketAddr::from(([198, 51, 100, 1], 1));
    assert!(is_new(&mut tracker, other_address, &inform(5), START));
    assert!(is_new(&mut tracker, sender(2), &inform(5), START));
    assert!(is_new(&mut tracker, sender(1), &inform(6), START));
    assert!(!is_new(&mut tracker, sender(1), &inform(5), START));
}

/// A device that numbers its informs from 1 at each start reuses request IDs. An
/// answer without storage would lose the second inform, because the device then
/// does not send it again.
#[test]
fn another_inform_with_a_known_request_id_is_stored_before_it_is_answered() {
    let [first, second, third] = batches();
    let [before, after, last] = [b"before", b"after!", b"last!!"]
        .map(|text| notification(INFORM, &[5], &varbind(&vendor_oid(&[1]), 0x04, text)));
    let mut tracker = InformTracker::new();
    assert!(store(&mut tracker, first, sender(1), &before, START));
    // The first inform is waiting, and then it is stored.
    assert!(store(&mut tracker, second, sender(1), &after, START));
    assert_eq!(tracker.batch_stored(first, START).len(), 1);
    assert!(store(&mut tracker, third, sender(1), &last, START));

    assert_eq!(tracker.batch_stored(second, START).len(), 1);
    assert_eq!(tracker.batch_stored(third, START).len(), 1);
    for known in [&before, &after, &last] {
        assert!(!is_new(&mut tracker, sender(1), known, START));
    }
}

#[test]
fn an_inform_in_a_lost_batch_is_not_answered_and_can_be_stored_again() {
    let [lost, stored] = batches();
    let mut tracker = InformTracker::new();
    store(&mut tracker, lost, sender(1), &inform(5), START);
    tracker.batch_lost(lost);
    assert!(tracker.batch_stored(lost, START).is_empty());

    assert!(store(&mut tracker, stored, sender(1), &inform(5), START));
    assert_eq!(tracker.batch_stored(stored, START).len(), 1);
}

#[test]
fn a_stored_inform_is_forgotten_after_a_time_and_a_waiting_one_is_not() {
    let [stored, waiting] = batches();
    let mut tracker = InformTracker::new();
    store(&mut tracker, stored, sender(1), &inform(5), START);
    store(&mut tracker, waiting, sender(2), &inform(6), START);
    let stored_at = START + Duration::from_secs(60);
    tracker.batch_stored(stored, stored_at);

    let forgotten = stored_at + InformTracker::MEMORY;
    let before = forgotten - Duration::from_millis(1);
    assert!(!is_new(&mut tracker, sender(1), &inform(5), before));
    assert!(is_new(&mut tracker, sender(1), &inform(5), forgotten));
    let much_later = START + Duration::from_secs(86_400);
    assert!(!is_new(&mut tracker, sender(2), &inform(6), much_later));
    assert_eq!(tracker.batch_stored(waiting, much_later).len(), 1);
}

#[test]
fn a_full_tracker_forgets_stored_informs_first_and_then_refuses() {
    let [stored, waiting] = batches();
    let mut tracker = InformTracker::new();
    let datagram = inform(5);
    let oldest = SocketAddr::from(([198, 51, 100, 1], 1));
    store(&mut tracker, stored, oldest, &datagram, START);
    tracker.batch_stored(stored, START);
    for port in 0..=u16::MAX {
        let from = sender(port);
        assert!(store(&mut tracker, waiting, from, &datagram, START));
    }
    assert!(is_new(&mut tracker, oldest, &datagram, START));

    let refused = SocketAddr::from(([198, 51, 100, 2], 1));
    assert!(!store(&mut tracker, waiting, refused, &datagram, START));
    let answers = tracker.batch_stored(waiting, START);
    assert_eq!(answers.len(), InformTracker::MAX_INFORMS);
    assert!(answers.iter().all(|answer| answer.to != refused));

    // Now that informs are stored, there is room again.
    assert!(store(&mut tracker, waiting, refused, &datagram, START));
}

#[test]
fn the_bytes_held_for_answers_are_bounded_and_given_back() {
    let [first, second, third] = batches();
    let large = varbind(&vendor_oid(&[1]), 0x04, &[0xab; 60_000]);
    let large = notification(INFORM, &[5], &large);
    let fit = InformTracker::MAX_HELD_BYTES / large.len();
    let mut ports = 0..=u16::MAX;
    let mut tracker = InformTracker::new();
    // What a batch held is free again, whether it was stored or lost.
    for batch in [first, second, third] {
        for port in ports.by_ref().take(fit) {
            assert!(store(&mut tracker, batch, sender(port), &large, START));
        }
        let refused = sender(ports.next().unwrap());
        assert!(!store(&mut tracker, batch, refused, &large, START));
        if batch == first {
            tracker.batch_lost(batch);
        } else {
            assert_eq!(tracker.batch_stored(batch, START).len(), fit);
        }
    }
}

/// The request may write its numbers in more octets than they need, claim an
/// error and have bytes after it. The response is never longer.
#[test]
fn a_response_repeats_the_request_without_its_error_and_padding() {
    let varbinds = varbind(&vendor_oid(&[1]), 0x04, b"ethernet7");
    let with = |pdu_tag, error_status: &[u8], error_index: &[u8]| {
        let header = [
            element(0x02, &[0, 0, 5]),
            element(0x02, error_status),
            element(0x02, error_index),
        ]
        .concat();
        message(1, pdu_tag, &header, &varbinds)
    };
    let request = [&with(INFORM, &[0, 3], &[9])[..], &[0; 4]].concat();

    let [batch] = batches();
    let mut tracker = InformTracker::new();
    store(&mut tracker, batch, sender(1), &request, START);
    let answers = sent(tracker.batch_stored(batch, START));
    assert_eq!(answers, [(sender(1), with(0xa2, &[0, 0], &[0]))]);

    let answer = snmp2::Pdu::from_bytes(&answers[0].1).unwrap();
    assert_eq!(answer.message_type, snmp2::MessageType::Response);
    assert_eq!(answer.community, COMMUNITY);
    assert_eq!(answer.req_id, 5);
    assert_eq!(answer.varbinds.count(), 1);
}

#[test]
fn more_arrivals_do_not_extend_a_batch_deadline() {
    let [first, second] = batches();
    let mut tracker = InformTracker::new();
    assert_eq!(tracker.first_waiting_at(first), None);
    assert!(store(&mut tracker, first, sender(1), &inform(1), START));
    let later = START + Duration::from_millis(75);
    assert!(store(&mut tracker, first, sender(1), &inform(2), later));
    assert!(store(&mut tracker, second, sender(1), &inform(3), later));
    assert_eq!(tracker.first_waiting_at(first), Some(START));
    assert_eq!(tracker.first_waiting_at(second), Some(later));
    tracker.batch_lost(first);
    assert_eq!(tracker.first_waiting_at(first), None);
    tracker.batch_stored(second, later);
    assert_eq!(tracker.first_waiting_at(second), None);
}
