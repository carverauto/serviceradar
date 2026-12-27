//! Reusable Stream Load body buffer with incremental SHA-256 label hashing.

use std::io::Write;

use bytes::{Bytes, BytesMut};
use flate2::Compression;
use flate2::write::GzEncoder;
use sha2::{Digest, Sha256};

/// Wire format for a StarRocks Stream Load body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoadFormat {
    /// Newline-delimited JSON (`read_json_by_line: true`).
    NdJson,
    /// Delimited text (`format: csv`) with configurable separators.
    Csv {
        column_separator: String,
        row_delimiter: String,
    },
}

impl LoadFormat {
    /// Returns the StarRocks `format` HTTP header value.
    #[must_use]
    pub fn header_value(&self) -> &'static str {
        match self {
            Self::NdJson => "json",
            Self::Csv { .. } => "csv",
        }
    }

    /// Returns the HTTP `Content-Type` header value.
    #[must_use]
    pub fn content_type(&self) -> &'static str {
        match self {
            Self::NdJson => "application/json",
            Self::Csv { .. } => "text/plain; charset=utf-8",
        }
    }
}

/// Completed immutable body ready to send (and retry identically) to Stream Load.
#[derive(Debug, Clone)]
pub struct LoadBody {
    /// Encoded (and optionally gzip-compressed) payload bytes.
    pub bytes: Bytes,
    /// Deterministic idempotency label derived from `(dataset, table, sha256_hex)`.
    pub label: String,
    /// Number of rows contained in `bytes`.
    pub row_count: usize,
    /// Wire format of the uncompressed body.
    pub format: LoadFormat,
    /// Whether `bytes` are gzip-compressed (`compression: gzip` header).
    pub gzip: bool,
    /// Uncompressed payload size in bytes (for metrics / accounting).
    pub raw_len: usize,
}

impl LoadBody {
    /// Returns the `compression` header value when gzip is enabled.
    #[must_use]
    pub fn compression_header(&self) -> Option<&'static str> {
        if self.gzip { Some("gzip") } else { None }
    }
}

/// Computes the deterministic Stream Load label for `(dataset, table, sha256_hex)`.
///
/// Matches the `sr-<32 hex>` label convention of the Elixir `StreamLoad` client.
#[must_use]
pub fn deterministic_label(dataset: &str, table: &str, sha256_hex: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(dataset.as_bytes());
    hasher.update(b":");
    hasher.update(table.as_bytes());
    hasher.update(b":");
    hasher.update(sha256_hex.as_bytes());
    let digest = hex::encode(hasher.finalize());
    format!("sr-{}", &digest[..32])
}

/// Worker-local reusable byte buffer that hashes row bytes incrementally.
///
/// Calling [`finish`](Self::finish) yields an immutable [`LoadBody`] with a
/// deterministic label and resets the buffer so its backing capacity can be
/// reused across flushes.
pub struct LoadBodyBuilder {
    dataset: String,
    table: String,
    format: LoadFormat,
    gzip: bool,
    buf: BytesMut,
    hasher: Sha256,
    row_count: usize,
    initial_capacity: usize,
}

impl LoadBodyBuilder {
    /// Creates a new reusable builder for `dataset` / `table`.
    #[must_use]
    pub fn new(
        dataset: impl Into<String>,
        table: impl Into<String>,
        format: LoadFormat,
        capacity: usize,
    ) -> Self {
        Self {
            dataset: dataset.into(),
            table: table.into(),
            format,
            gzip: false,
            buf: BytesMut::with_capacity(capacity),
            hasher: Sha256::new(),
            row_count: 0,
            initial_capacity: capacity,
        }
    }

    /// Enables or disables gzip compression on [`finish`](Self::finish).
    #[must_use]
    pub fn with_gzip(mut self, enabled: bool) -> Self {
        self.gzip = enabled;
        self
    }

    /// Returns the builder's configured format.
    #[must_use]
    pub fn format(&self) -> &LoadFormat {
        &self.format
    }

    /// Returns the dataset name.
    #[must_use]
    pub fn dataset(&self) -> &str {
        &self.dataset
    }

    /// Returns the target table name.
    #[must_use]
    pub fn table(&self) -> &str {
        &self.table
    }

    /// Returns the number of buffered rows.
    #[must_use]
    pub fn row_count(&self) -> usize {
        self.row_count
    }

    /// Returns the current uncompressed byte length.
    #[must_use]
    pub fn len(&self) -> usize {
        self.buf.len()
    }

    /// Returns `true` when no bytes have been buffered.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }

    /// Appends one encoded row and its row terminator (if not already present).
    ///
    /// For [`LoadFormat::NdJson`], appends `\n` unless `row_bytes` already ends
    /// with `\n`. For [`LoadFormat::Csv`], appends `row_delimiter` unless
    /// `row_bytes` already ends with it.
    pub fn push_row(&mut self, row_bytes: &[u8]) {
        self.buf.extend_from_slice(row_bytes);
        self.hasher.update(row_bytes);

        match &self.format {
            LoadFormat::NdJson => {
                if !row_bytes.ends_with(b"\n") {
                    self.buf.extend_from_slice(b"\n");
                    self.hasher.update(b"\n");
                }
            }
            LoadFormat::Csv { row_delimiter, .. } => {
                let delim = row_delimiter.as_bytes();
                if !delim.is_empty() && !row_bytes.ends_with(delim) {
                    self.buf.extend_from_slice(delim);
                    self.hasher.update(delim);
                }
            }
        }

        self.row_count += 1;
    }

    /// Appends pre-framed raw bytes representing `rows` rows directly.
    pub fn push_raw(&mut self, bytes: &[u8], rows: usize) {
        self.buf.extend_from_slice(bytes);
        self.hasher.update(bytes);
        self.row_count += rows;
    }

    /// Finalizes the current batch into a [`LoadBody`] and resets the builder.
    ///
    /// The label is computed from the uncompressed content digest so retries
    /// (and identical redeliveries) always share the exact same label.
    pub fn finish(&mut self) -> std::io::Result<LoadBody> {
        let digest_bytes = self.hasher.finalize_reset();
        let sha256_hex = hex::encode(digest_bytes);
        let label = deterministic_label(&self.dataset, &self.table, &sha256_hex);
        let row_count = self.row_count;
        self.row_count = 0;

        let raw_len = self.buf.len();
        let bytes = if self.gzip {
            let mut encoder =
                GzEncoder::new(Vec::with_capacity(raw_len / 2 + 32), Compression::fast());
            encoder.write_all(&self.buf)?;
            let compressed = encoder.finish()?;
            self.buf.clear();
            Bytes::from(compressed)
        } else {
            let out = self.buf.split().freeze();
            if self.buf.capacity() < self.initial_capacity {
                self.buf.reserve(self.initial_capacity);
            }
            out
        };

        Ok(LoadBody {
            bytes,
            label,
            row_count,
            format: self.format.clone(),
            gzip: self.gzip,
            raw_len,
        })
    }

    /// Clears buffered bytes, row count, and incremental hash state.
    pub fn reset(&mut self) {
        self.buf.clear();
        self.hasher = Sha256::new();
        self.row_count = 0;
    }
}
