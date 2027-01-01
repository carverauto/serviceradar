use std;
use std::fs::File;
use std::io::prelude::*;
use std::io::stderr;
use std::io::{BufReader, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{SyncSender, channel};

use notify::{Config, RecommendedWatcher, RecursiveMode, Watcher};

use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
use crate::flowgger::splitter::{
    DEFAULT_MAX_MESSAGE_BYTES, HandleError, handle_line, log_preview, push_capped,
};

pub struct FileWorker {
    path: PathBuf,
    tx: SyncSender<Vec<u8>>,
    decoder: Box<dyn Decoder + Send>,
    encoder: Box<dyn Encoder + Send>,
}

impl FileWorker {
    pub fn new(
        path: &Path,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder + Send>,
        encoder: Box<dyn Encoder + Send>,
    ) -> FileWorker {
        FileWorker {
            path: PathBuf::from(path),
            tx,
            decoder,
            encoder,
        }
    }

    pub fn run(&mut self, from_tail: bool) {
        let (tx, rx) = channel();
        // notify dropped the debouncing constructor (it lives in notify-debouncer-* now), so
        // this watcher fires on every change rather than once per 2s. The event itself is
        // ignored below -- it only wakes the reader, which then drains to EOF -- so the extra
        // wakeups cost a read that returns 0 bytes.
        let mut watcher =
            RecommendedWatcher::new(tx, Config::default()).expect("Cannot create file watcher");
        watcher
            .watch(&self.path, RecursiveMode::NonRecursive)
            .unwrap();

        let fr = FollowReader::new(&self.path, from_tail);
        let mut reader = BufReader::new(fr);
        let mut buffer = Vec::new();
        let mut discarding_long_line = false;

        let (decoder, encoder): (Box<dyn Decoder>, Box<dyn Encoder>) =
            (self.decoder.clone_boxed(), self.encoder.clone_boxed());
        let mut finish = false;
        while !finish {
            match rx.recv() {
                Ok(_) => loop {
                    let available = match reader.fill_buf() {
                        Ok([]) => break,
                        Ok(available) => available,
                        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => {
                            finish = true;
                            break;
                        }
                    };
                    if let Some(pos) = available.iter().position(|&b| b == b'\n') {
                        if discarding_long_line {
                            reader.consume(pos + 1);
                            discarding_long_line = false;
                            continue;
                        }
                        let chunk = &available[..pos];
                        if chunk.len() > DEFAULT_MAX_MESSAGE_BYTES.saturating_sub(buffer.len()) {
                            let _ = writeln!(
                                stderr(),
                                "File line exceeded {DEFAULT_MAX_MESSAGE_BYTES} bytes; discarding line"
                            );
                            buffer.clear();
                            reader.consume(pos + 1);
                            continue;
                        }
                        push_capped(&mut buffer, chunk, DEFAULT_MAX_MESSAGE_BYTES);
                        reader.consume(pos + 1);
                        if buffer.ends_with(b"\r") {
                            buffer.pop();
                        }
                        match std::str::from_utf8(&buffer) {
                            Ok(line) => {
                                match handle_line(
                                    line,
                                    &self.tx,
                                    decoder.as_ref(),
                                    encoder.as_ref(),
                                ) {
                                    Ok(()) => {}
                                    Err(HandleError::Message(e)) => {
                                        let _ = writeln!(
                                            stderr(),
                                            "{e}: [{}]",
                                            log_preview(line.trim())
                                        );
                                    }
                                    Err(HandleError::ChannelClosed) => {
                                        finish = true;
                                        break;
                                    }
                                }
                            }
                            Err(_) => {
                                let _ = writeln!(stderr(), "Invalid UTF-8 input");
                            }
                        }
                        buffer.clear();
                    } else if discarding_long_line {
                        let len = available.len();
                        reader.consume(len);
                    } else if available.len()
                        > DEFAULT_MAX_MESSAGE_BYTES.saturating_sub(buffer.len())
                    {
                        let _ = writeln!(
                            stderr(),
                            "File line exceeded {DEFAULT_MAX_MESSAGE_BYTES} bytes; discarding line"
                        );
                        buffer.clear();
                        let len = available.len();
                        reader.consume(len);
                        discarding_long_line = true;
                    } else {
                        let len = available.len();
                        push_capped(&mut buffer, available, DEFAULT_MAX_MESSAGE_BYTES);
                        reader.consume(len);
                    }
                },
                Err(_) => {}
            }
        }
    }
}

pub struct FollowReader {
    file: File,
    path: PathBuf,
}

impl FollowReader {
    pub fn new(filename: &Path, from_tail: bool) -> FollowReader {
        let mut f = File::open(filename).expect("Failed to open file");
        if from_tail {
            f.seek(SeekFrom::End(0)).unwrap();
        }
        FollowReader {
            file: f,
            path: PathBuf::from(filename),
        }
    }
}

impl Read for FollowReader {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.path.exists() {
            self.file.sync_data().unwrap();
            self.file.read(buf)
        } else {
            Err(std::io::Error::new(std::io::ErrorKind::Other, ""))
        }
    }
}
