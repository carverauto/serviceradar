//! Consume ready records on the worker. Hand the receiver to a persistent
//! thread only for a blocking wait, so idle input cannot stall pending ACKs.

use std::sync::{
    Arc, Mutex, TryLockError,
    mpsc::{Receiver, SyncSender, TryRecvError, sync_channel},
};
use tokio::sync::mpsc;

type Queue = Arc<Mutex<Receiver<Vec<u8>>>>;
type Record = Result<Vec<u8>, String>;
const POISONED: &str = "Flowgger NATS output queue mutex is poisoned";

pub(super) struct Input {
    // None means a read is outstanding. If select! cancels recv() to handle
    // an ACK or a deadline, the next poll must take that same read first.
    queue: Option<Queue>,
    request: SyncSender<Queue>,
    reply: mpsc::Receiver<(Queue, Record)>,
}

pub(super) fn receive_records(queue: Queue) -> Result<Input, String> {
    let (request, waits) = sync_channel::<Queue>(1);
    let (send, reply) = mpsc::channel(1);
    std::thread::Builder::new()
        .name("flowgger-nats-queue".into())
        .spawn(move || {
            while let Ok(source) = waits.recv() {
                let record = match source.lock() {
                    Ok(rx) => match rx.recv() {
                        Ok(bytes) => Ok(bytes),
                        Err(_) => break,
                    },
                    Err(_) => Err(POISONED.into()),
                };
                if send.blocking_send((source, record)).is_err() {
                    break;
                }
            }
        })
        .map_err(|error| format!("Failed to start Flowgger NATS queue bridge: {error}"))?;
    Ok(Input {
        queue: Some(queue),
        request,
        reply,
    })
}

impl Input {
    pub(super) async fn recv(&mut self) -> Option<Record> {
        if let Some(source) = &self.queue {
            // Long runs of buffered records still yield to the publish tasks.
            tokio::task::consume_budget().await;
            match source.try_lock() {
                Ok(rx) => match rx.try_recv() {
                    Ok(bytes) => return Some(Ok(bytes)),
                    Err(TryRecvError::Disconnected) => return None,
                    Err(TryRecvError::Empty) => {}
                },
                Err(TryLockError::WouldBlock) => {}
                Err(TryLockError::Poisoned(_)) => return Some(Err(POISONED.into())),
            }
            let source = self.queue.take().expect("queue held until handoff");
            if self.request.try_send(source).is_err() {
                return Some(Err("Flowgger NATS queue bridge unavailable".into()));
            }
        }
        let (source, record) = self.reply.recv().await?;
        self.queue = Some(source);
        Some(record)
    }
}
