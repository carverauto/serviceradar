use bytes::{Bytes, BytesMut};
use futures::StreamExt;
use serde_json::Value;
use serviceradar_starrocks_load::{LoadBody, LoadOptions, StreamLoadConfig, deterministic_label};
use sha2::{Digest, Sha256};

use crate::arena::{CSV_COLUMN_SEP, CSV_ROW_DELIM, SinkFormat, write_csv_field};
use crate::tables::TableId;
use super::store::StarRocksStore;

pub(super) async fn start(
    client: async_nats::Client,
    config: StreamLoadConfig,
) -> anyhow::Result<tokio::task::JoinHandle<()>> {
    let store = StarRocksStore::new(config, SinkFormat::StarRocksCsv)?;
    let mut requests = client
        .queue_subscribe("telemetry.writer.exposure.load", "exposure-load".to_owned())
        .await?;
    Ok(tokio::task::spawn_local(async move {
        while let Some(msg) = requests.next().await {
            let Some(reply) = msg.reply.filter(|r| r.starts_with("_INBOX.")) else {
                continue;
            };
            let result = match prepare(&store, &msg.payload) {
                Some((table, load, opts)) => {
                    let count = load.row_count as u64;
                    matches!(store.load(table, load, &opts).await, Ok(n) if n == count)
                }
                None => false,
            };
            let response = Bytes::from_static(if result { b"ok" } else { b"error" });
            let _ = client.publish(reply, response).await;
        }
    }))
}

fn prepare(store: &StarRocksStore, payload: &[u8]) -> Option<(TableId, LoadBody, LoadOptions)> {
    let request: Value = serde_json::from_slice(payload).ok()?;
    let name = request["table"].as_str()?;
    let table = [
        TableId::ExposureFacts,
        TableId::ExposureTransitionsLog,
        TableId::ExposureRetiredOrdinals,
        TableId::ExposureCveDim,
        TableId::ExposurePackageDim,
    ].into_iter().find(|t| t.starrocks_table_name() == name)?;
    let rows = request["rows"].as_array()?;
    let first = rows.first()?.as_object()?;
    let columns: Vec<String> = table.starrocks_columns().iter()
        .filter(|&&key| first.contains_key(key))
        .map(|&key| key.to_owned())
        .collect();
    if columns.len() != first.len() || columns.is_empty() {
        return None;
    }
    let mut body = BytesMut::with_capacity(payload.len());
    for row in rows {
        if row.as_object()?.len() != columns.len() {
            return None;
        }
        for (index, key) in columns.iter().enumerate() {
            if index != 0 {
                body.extend_from_slice(&[CSV_COLUMN_SEP]);
            }
            match row.get(key)? {
                Value::Null => write_csv_field(&mut body, None),
                Value::String(s) => write_csv_field(&mut body, Some(s)),
                value => write_csv_field(&mut body, Some(&value.to_string())),
            }.ok()?;
        }
        body.extend_from_slice(&[CSV_ROW_DELIM]);
    }
    let label = match request["label"].as_str() {
        Some(label) if label.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b)) => label.to_owned(),
        Some(_) => return None,
        None => deterministic_label(name, name, &hex::encode(Sha256::digest(&body))),
    };
    let load = LoadBody {
        raw_len: body.len(),
        bytes: body.freeze(),
        label,
        row_count: rows.len(),
        format: store.load_format(),
        gzip: false,
    };
    let opts = LoadOptions {
        partial_update: table == TableId::ExposureFacts,
        merge_condition: (table != TableId::ExposureTransitionsLog).then(|| "transition_seq".to_owned()),
        columns: Some(columns),
        ..LoadOptions::default()
    };
    Some((table, load, opts))
}
