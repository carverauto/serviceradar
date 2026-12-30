defmodule ServiceRadar.TelemetryWriter.SnapshotOutbox do
  @moduledoc false
  use Oban.Worker, queue: :monitoring, max_attempts: 10

  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker

  def enqueue(settings) do
    with {:ok, subjects} <- ServiceRadar.TelemetryWriter.OtlpLogSubjects.load(),
         payload = SnapshotPublisher.encode_settings_snapshot(settings, subjects),
         {:ok, event} <- SnapshotPublisher.outbox_event("settings", settings.version, payload),
         {:ok, _} <-
           Repo.insert(new(Map.take(event, [:snapshot_name, :version, :sha256])),
             prefix: "platform"
           ) do
      :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if ServiceRadar.TelemetryWriter.Supervisor.enabled?() && Process.whereis(SnapshotSyncWorker) do
      case SnapshotSyncWorker.sync() do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end
end

defmodule ServiceRadar.TelemetryWriter.QueueRuleSnapshot do
  @moduledoc false
  use Ash.Resource.Change

  alias ServiceRadar.TelemetryWriter.SnapshotOutbox

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _, rule ->
      if refresh?(rule) or refresh?(changeset.data) do
        record_id = Map.get(rule, :id) || Map.get(rule, :key)
        job = SnapshotOutbox.new(%{resource: inspect(changeset.resource), id: record_id})

        with {:ok, _} <- ServiceRadar.Repo.insert(job, prefix: "platform") do
          {:ok, rule}
        end
      else
        {:ok, rule}
      end
    end)
  end

  defp refresh?(%{addon_id: id, params: params}) do
    id == "otel-collector" and ServiceRadar.Edge.DirectLeafEligibility.direct?(params)
  end

  defp refresh?(_), do: true

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
