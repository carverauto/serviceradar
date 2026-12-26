defmodule ServiceRadar.Repo.Migrations.CreateTelemetryWriterSettings do
  @moduledoc """
  Creates the singleton `platform.telemetry_writer_settings` table backing
  `ServiceRadar.TelemetryWriter.Settings` and the optional read-time redaction
  policy (add-rust-telemetry-writer tasks 4.7 and 7.1).
  """

  use Ecto.Migration

  @prefix "platform"
  @table :telemetry_writer_settings

  def up do
    create_if_not_exists table(@table, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()")
      add :singleton, :boolean, null: false, default: true
      add :version, :bigint, null: false, default: 1

      add :dataset_flush, :map, null: false, default: %{}
      add :default_flush_max_rows, :integer, null: false, default: 10_000
      add :default_flush_max_bytes, :bigint, null: false, default: 8_388_608
      add :default_flush_max_age_ms, :bigint, null: false, default: 5_000

      add :load_concurrency_min, :integer, null: false, default: 1
      add :load_concurrency_max, :integer, null: false, default: 4
      add :load_concurrency_increase_after_successes, :integer, null: false, default: 8

      add :in_flight_budget_messages, :integer, null: false, default: 4_096
      add :in_flight_budget_bytes, :bigint, null: false, default: 33_554_432

      add :bucket_counts, :map, null: false, default: %{}
      add :candidate_inline_max_bytes, :bigint, null: false, default: 524_288
      add :starrocks_enabled, :boolean, null: false, default: false

      add :ack_wait_ms, :bigint, null: false, default: 15_000
      add :progress_interval_ms, :bigint, null: false, default: 5_000
      add :pull_batch_size, :integer, null: false, default: 256
      add :pull_max_bytes, :bigint, null: false, default: 8_388_608
      add :pull_expires_ms, :bigint, null: false, default: 5_000
      add :publish_retry_backoff_max_ms, :bigint, null: false, default: 5_000

      add :state_stream_max_bytes, :bigint

      add :read_time_redaction_enabled, :boolean, null: false, default: false
      add :read_time_redaction_use_builtin, :boolean, null: false, default: true
      add :read_time_redaction_extra_keys, {:array, :string}, null: false, default: []

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(@table, [:singleton],
                           name: :telemetry_writer_settings_singleton_idx,
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_singleton_true,
                           check: "singleton = true",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_positive_version,
                           check: "version >= 1",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_positive_flush_bounds,
                           check:
                             "default_flush_max_rows >= 1 AND default_flush_max_bytes >= 1 AND default_flush_max_age_ms >= 1",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_valid_load_concurrency,
                           check:
                             "load_concurrency_min >= 1 AND load_concurrency_max >= load_concurrency_min AND load_concurrency_increase_after_successes >= 1",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_valid_in_flight_budget,
                           check: "in_flight_budget_messages >= 1 AND in_flight_budget_bytes >= 1",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_valid_pull_bounds,
                           check:
                             "candidate_inline_max_bytes >= 1 AND ack_wait_ms >= 1 AND progress_interval_ms >= 1 AND pull_batch_size >= 1 AND pull_max_bytes >= 1 AND pull_expires_ms >= 1 AND publish_retry_backoff_max_ms >= 1",
                           prefix: @prefix
                         )

    create_if_not_exists constraint(@table, :telemetry_writer_settings_valid_state_stream_size,
                           check: "state_stream_max_bytes IS NULL OR state_stream_max_bytes >= 1",
                           prefix: @prefix
                         )
  end

  def down do
    drop_if_exists table(@table, prefix: @prefix)
  end
end
