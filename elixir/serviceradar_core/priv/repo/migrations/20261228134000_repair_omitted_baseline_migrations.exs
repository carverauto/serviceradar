defmodule ServiceRadar.Repo.Migrations.RepairOmittedBaselineMigrations do
  @moduledoc """
  The December snapshot credited every filename up to its newest timestamp.
  Seven migrations landed below that timestamp after the dump. Replay their
  original definitions only on affected installs still missing the objects.
  """

  use Ecto.Migration

  alias ServiceRadar.Repo.Migrations

  @snapshot "0d5e66e9196dd16897d702f83a95a9bbc3bcbb46e984b4ffe571d1761cca9870"

  def up do
    if affected?() do
      if !present?("deleted_device_sightings") do
        replay(
          "20261225190000_add_deleted_device_sightings",
          Migrations.AddDeletedDeviceSightings
        )
      end

      if !present?("bgp_observation_receipts") do
        replay(
          "20261226000000_create_bgp_observation_receipts",
          Migrations.CreateBgpObservationReceipts
        )
      end

      if !present?("telemetry_writer_settings") do
        replay(
          "20261226010000_create_telemetry_writer_settings",
          Migrations.CreateTelemetryWriterSettings
        )

        replay(
          "20261226020000_create_telemetry_writer_db_role",
          Migrations.CreateTelemetryWriterDbRole
        )
      end

      if !present?("alerts_fire_key_unique_idx") do
        replay("20261226030000_add_alert_fire_key", Migrations.AddAlertFireKey)
      end

      if !present?("ansible_weekly_delegations") do
        replay(
          "20261226160000_add_ansible_weekly_delegations",
          Migrations.AddAnsibleWeeklyDelegations
        )
      end

      if !present?("webhook_endpoints") do
        replay("20261226182000_add_webhook_endpoints", Migrations.AddWebhookEndpoints)
      end
    end
  end

  # These objects belong to the original migrations. Rolling back the repair
  # must leave their data intact.
  def down, do: :ok

  defp affected? do
    present?("serviceradar_schema_baselines") and
      repo().query!(
        "SELECT 1 FROM platform.serviceradar_schema_baselines WHERE schema_sha256 = $1",
        [@snapshot]
      ).num_rows >
        0
  end

  defp present?(name) do
    repo().query!("SELECT 1 WHERE to_regclass($1) IS NOT NULL", ["platform." <> name]).num_rows ==
      1
  end

  defp replay(filename, module) do
    if !Code.ensure_loaded?(module), do: Code.require_file(filename <> ".exs", __DIR__)

    if function_exported?(module, :up, 0), do: module.up(), else: module.change()
  end
end
