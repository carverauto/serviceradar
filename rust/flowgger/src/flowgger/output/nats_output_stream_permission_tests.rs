//! Startup against a broker that does not let the output change the stream.

use super::*;
use std::ffi::OsStr;

/// The owner may do anything; everyone else may not create or update a stream.
const PERMISSIONS: &str = r#"
no_auth_user: collector
authorization {
  users = [
    { user: owner, password: synthetic }
    {
      user: collector
      password: synthetic
      permissions: {
        publish: { allow: ">", deny: ["$JS.API.STREAM.CREATE.>", "$JS.API.STREAM.UPDATE.>"] }
      }
    }
  ]
}
"#;

/// Runs an output that publishes to `synthetic.logs` and wants another replica
/// count than its stream, which stores `stream_subject`, has.
fn run_output(stream_subject: &str) -> Result<(), String> {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let directory = tempfile::tempdir().unwrap();
        let permissions = directory.path().join("nats.conf");
        std::fs::write(&permissions, PERMISSIONS).unwrap();
        let mut broker = Broker::start_with(&[OsStr::new("-c"), permissions.as_os_str()]);
        broker
            .connect_with(|| {
                ConnectOptions::with_user_and_password("owner".into(), "synthetic".into())
            })
            .await
            .create_stream(jetstream::stream::Config {
                name: "SYNTHETIC_LOGS".into(),
                subjects: vec![stream_subject.into()],
                ..Default::default()
            })
            .await
            .unwrap();
        let (worker, records) =
            worker_with(&broker.url, 1, 1024, 1_000, "nats_stream_replicas = 3");
        // With its queue closed, the output stops once it has started.
        drop(records);
        timeout(Duration::from_secs(30), worker.run())
            .await
            .expect("the output neither started nor failed")
    })
}

#[test]
fn refused_update_is_accepted_only_when_the_stream_covers_the_published_subject() {
    run_output("synthetic.>").expect("a stream that covers the subject is usable as it is");

    let error = run_output("synthetic.other").unwrap_err();
    assert!(error.contains(r#"["synthetic.logs"]"#), "{error}");
}
