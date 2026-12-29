use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let proto = "proto/github.com/openconfig/gnmi/proto/gnmi/gnmi.proto";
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
        .compile_protos(&[PathBuf::from(proto)], &includes)?;
    Ok(())
}
