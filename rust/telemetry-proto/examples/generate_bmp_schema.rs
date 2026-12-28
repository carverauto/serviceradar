//! Regenerate the shared binding after a change to the Arancini route schema.
//! Run with the Cap'n Proto compiler on PATH. Normal builds use the checked-in file.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("schemas");
    capnpc::CompilerCommand::new()
        .src_prefix(&dir)
        .file(dir.join("update.capnp"))
        .output_path(&dir)
        .run()?;
    Ok(())
}
