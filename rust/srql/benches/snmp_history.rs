use criterion::{Criterion, criterion_group, criterion_main};
use srql::{QueryRequest, config::AppConfig, query::translate_request};
use std::hint::black_box;

fn snmp_history(c: &mut Criterion) {
    let config = AppConfig::embedded("postgres://example/db".into());
    for mode in [None, Some("starrocks")] {
        let request = QueryRequest {
            query: "in:snmp_metrics device_id:sr:sample base_oid:1.3.6.1.4.1.32473.1.2 oid_index:4.2 time:last_24h limit:100".into(),
            mode: mode.map(String::from),
            cursor: None,
            direction: Default::default(),
            limit: None,
            permitted_signals: None,
        };
        c.bench_function(&format!("snmp_history/{}", mode.unwrap_or("cnpg")), |b| {
            b.iter(|| translate_request(&config, black_box(request.clone())).unwrap())
        });
    }
}

criterion_group!(benches, snmp_history);
criterion_main!(benches);
