defmodule ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob do
  @moduledoc """
  Counts what is archived again once a day and corrects the kept totals. A
  correction means that something changed the catalog without its trigger, so it is
  logged and published as an event.
  """

  # ServiceRadar runs OSS Oban (Oban.Engines.Basic), not Oban Pro.
  # credo:disable-for-next-line Jump.CredoChecks.UseObanProWorker
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Camera.ArchiveTotals
  alias ServiceRadar.Events.OcsfEventPublisher

  require Logger

  # Counts every archived segment.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 2)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  def run(opts \\ []) do
    totals = Keyword.get(opts, :totals, ArchiveTotals)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    publish = Keyword.get(opts, :publish_event, &OcsfEventPublisher.publish(&1, family: :camera))

    with {:ok, streams} <- totals.streams(),
         :ok <- recount(totals, streams, now, publish),
         {:ok, _changed} <- totals.recount_uncataloged(),
         do: totals.prune_hours(now)
  end

  defp recount(totals, streams, now, publish) do
    Enum.reduce_while(streams, :ok, fn stream, :ok ->
      case totals.recount(stream) do
        {:ok, corrections} ->
          Enum.each(corrections, &report(&1, stream, now, publish))
          {:cont, :ok}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp report(correction, {camera_source_id, stream_profile_id}, now, publish) do
    message =
      "Corrected the archive total of camera #{camera_source_id || "unknown"} by " <>
        "#{correction.bytes} bytes and #{correction.copies} recordings"

    Logger.warning(message)

    event = %{
      time: now,
      class_uid: 1008,
      category_uid: 1,
      type_uid: 100_801,
      activity_id: 1,
      activity_name: "Create",
      severity_id: 2,
      severity: "Low",
      message: message,
      status_id: 1,
      status: "Success",
      status_code: "camera_archive_totals_corrected",
      metadata: %{
        "archive_binding_id" => correction.archive_binding_id,
        "camera_source_id" => camera_source_id,
        "stream_profile_id" => stream_profile_id,
        "corrected_bytes" => correction.bytes,
        "corrected_objects" => correction.objects,
        "corrected_copies" => correction.copies
      },
      log_name: "camera.recording.archive",
      log_provider: "serviceradar.core",
      log_level: "warning"
    }

    with {:error, reason} <- publish.(event) do
      Logger.error("Could not publish the correction of an archive total: " <> inspect(reason, limit: 8))
    end
  end
end
