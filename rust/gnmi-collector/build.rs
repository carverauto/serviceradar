use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let protos = [
        PathBuf::from("proto/github.com/openconfig/gnmi/proto/gnmi/gnmi.proto"),
        PathBuf::from("proto/github.com/openconfig/grpctunnel/proto/tunnel/tunnel.proto"),
    ];
    let mut includes = vec![PathBuf::from("proto")];
    if let Some(descriptor) = std::env::var_os("PROTOBUF_DESCRIPTOR") {
        // Bazel supplies the well-known types in its own external repository.
        let descriptor = PathBuf::from(descriptor);
        includes.push(
            descriptor
                .ancestors()
                .nth(3)
                .ok_or("invalid descriptor path")?
                .into(),
        );
    }
    tonic_prost_build::configure()
        .disable_comments(["."])
        .bytes(".grpctunnel.Data.data")
        .compile_protos(&protos, &includes)?;
    Ok(())
}
