# Generate the camera recording rules table, its history table and their snapshots
# with the pinned AshPostgres toolchain.
Mix.start()
Mix.env(:test)

defmodule ServiceRadar.CameraRecordingRulesSchema do
  @moduledoc false
  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshPaperTrail.Domain]

  paper_trail do
    include_versions? true
  end

  resources do
    resource ServiceRadar.Camera.CameraRecordingRule
  end
end

[rule_output, rule_version_output, migration_output] = System.argv()

scratch = Path.join(Path.dirname(migration_output), "camera_recording_rules_schema_scratch")
File.mkdir_p!(scratch)

try do
  AshPostgres.MigrationGenerator.generate(ServiceRadar.CameraRecordingRulesSchema,
    snapshot_path: scratch,
    migration_path: Path.join(scratch, "migrations"),
    tenant_migration_path: Path.join(scratch, "tenant_migrations"),
    name: "create_camera_recording_rules",
    no_shell?: true,
    quiet: true,
    format: false
  )

  for {table, output} <- [
        {"camera_recording_rules", rule_output},
        {"camera_recording_rules_versions", rule_version_output}
      ] do
    [snapshot] = Path.wildcard(Path.join(scratch, "repo/platform.#{table}/*.json"))
    File.cp!(snapshot, output)
  end

  [migration] =
    Path.wildcard(
      Path.join(scratch, "migrations/*_create_camera_recording_rules.exs")
    )

  File.write!(migration_output, [Code.format_string!(File.read!(migration)), "\n"])
after
  File.rm_rf!(scratch)
end
