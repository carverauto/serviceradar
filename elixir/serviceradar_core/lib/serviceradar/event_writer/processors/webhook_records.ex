defmodule ServiceRadar.EventWriter.Processors.WebhookRecords do
  @moduledoc "Checks attested webhook relay records before publishing Events."
  @behaviour ServiceRadar.EventWriter.Processor

  alias Ash.Error.Unknown
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadar.Webhooks.Ingress

  require Logger

  @actor SystemActor.system(:webhook_edge)

  @impl true
  def table_name, do: "webhook_receipts"

  @impl true
  def process_batch(messages) do
    Enum.reduce_while(messages, {:ok, 0}, fn message, {:ok, count} ->
      case consume(message) do
        :unavailable ->
          {:halt, {:error, :webhook_publish_failed}}

        :rejected ->
          Logger.warning("Rejected invalid or unassigned webhook relay record")
          {:cont, {:ok, count}}

        _ ->
          {:cont, {:ok, count + 1}}
      end
    end)
  end

  defp consume(%{
         metadata: %{headers: headers, subject: "addons.records.webhook.v1"},
         data: bytes
       }) do
    with agent when is_binary(agent) <- header(headers, "sr-agent-id"),
         instance when is_binary(instance) <- header(headers, "sr-addon-instance"),
         {:ok, %{"assignment" => ^instance} = record} <- Jason.decode(bytes),
         {:ok, assignment} <- Ecto.UUID.cast(instance),
         {:ok,
          %{enabled: true, agent_uid: ^agent, addon_id: "webhook", addon_package: package}} <-
           Ash.get(AddonAssignment, assignment, actor: @actor, load: [:addon_package]),
         true <- Edge.relay_approved?(package) do
      apply_record(record, assignment)
    else
      {:error, %Unknown{}} -> :unavailable
      _ -> :rejected
    end
  end

  defp consume(_), do: :rejected

  defp apply_record(
         %{"schema" => "applied.v1", "revision" => revision, "received_at" => time},
         assignment
       )
       when is_binary(revision) and is_binary(time) do
    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, revision),
         {:ok, at, _} <- DateTime.from_iso8601(time) do
      ServiceRadar.Repo.query!(
        """
        UPDATE platform.webhook_endpoints SET applied_revision=$2, applied_at=$3
        WHERE assignment_id=$1 AND (applied_at IS NULL OR applied_at < $3)
        """,
        [Ecto.UUID.dump!(assignment), revision, DateTime.to_naive(at)]
      )

      :applied
    else
      _ -> :rejected
    end
  end

  defp apply_record(
         %{
           "schema" => "github.v1",
           "endpoint" => id,
           "delivery" => delivery,
           "kind" => kind,
           "received_at" => received,
           "payload" => payload
         },
         assignment
       ) do
    with true <- is_binary(received),
         {:ok, received_at, _} <- DateTime.from_iso8601(received),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, uuid} <- Ecto.UUID.cast(delivery),
         true <- kind == "ping" or kind in GitHub.events(),
         {:ok, %{enabled: true, assignment_id: ^assignment} = ep} <-
           Ash.get(Endpoint, id, actor: @actor) do
      Ingress.deliver(ep, uuid, kind, payload, received_at)
    else
      {:error, %Unknown{}} -> :unavailable
      _ -> :rejected
    end
  end

  defp apply_record(_, _), do: :rejected

  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name, do: List.first(List.wrap(v))
    end)
  end

  defp header(_, _), do: nil
end
