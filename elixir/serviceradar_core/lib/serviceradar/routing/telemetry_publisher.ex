defmodule ServiceRadar.Routing.TelemetryPublisher do
  @moduledoc """
  Publishes routing control-plane metrics and state-change events to NATS
  JetStream (`routing.telemetry.>`).

  All routing prefix counts, BGP update counters, BFD flap transitions, and
  IGP adjacency state changes MUST flow through JetStream to `event_writer`,
  never directly to telemetry tables in CNPG or StarRocks.
  """

  alias ServiceRadar.NATS.JetStreamPublish

  require Logger

  @subject_prefix "routing.telemetry."

  @doc "JetStream subject for a routing telemetry message kind."
  @spec subject(String.t()) :: String.t()
  def subject(kind) when kind in ["bgp", "igp", "bfd", "l2vpn"] do
    @subject_prefix <> kind
  end

  @doc """
  Publishes a BGP peer telemetry or state-transition envelope to
  `routing.telemetry.bgp`.
  """
  @spec publish_bgp_sample(map(), keyword()) :: :ok | {:error, term()}
  def publish_bgp_sample(sample, opts \\ []) when is_map(sample) do
    publish_event("bgp", Map.put_new(sample, "event_type", "bgp_peer_sample"), opts)
  end

  @doc """
  Publishes an IGP (IS-IS / OSPF / OSPFv3) adjacency state transition to
  `routing.telemetry.igp`.
  """
  @spec publish_igp_transition(map(), keyword()) :: :ok | {:error, term()}
  def publish_igp_transition(transition, opts \\ []) when is_map(transition) do
    publish_event("igp", Map.put_new(transition, "event_type", "igp_adjacency_transition"), opts)
  end

  @doc """
  Publishes a BFD session state transition or flap event to
  `routing.telemetry.bfd`.
  """
  @spec publish_bfd_transition(map(), keyword()) :: :ok | {:error, term()}
  def publish_bfd_transition(transition, opts \\ []) when is_map(transition) do
    publish_event("bfd", Map.put_new(transition, "event_type", "bfd_session_transition"), opts)
  end

  @doc """
  Builds an OCSF Network Activity / Routing State-Change event payload for
  IGP adjacency loss or BFD flapping alerts.
  """
  @spec build_ocsf_routing_event(map()) :: map()
  def build_ocsf_routing_event(attrs) when is_map(attrs) do
    protocol = to_string(attrs[:protocol] || attrs["protocol"] || "routing")
    device_uid = to_string(attrs[:device_uid] || attrs["device_uid"] || "")

    neighbor =
      to_string(
        attrs[:neighbor_id] || attrs["neighbor_id"] || attrs[:remote_ip] || attrs["remote_ip"] ||
          ""
      )

    old_state = to_string(attrs[:old_state] || attrs["old_state"] || "unknown")
    new_state = to_string(attrs[:new_state] || attrs["new_state"] || "unknown")
    observed_at = attrs[:observed_at] || attrs["observed_at"] || DateTime.utc_now()

    severity_id =
      case String.downcase(new_state) do
        "down" -> 4
        "flapping" -> 3
        "up" -> 1
        "established" -> 1
        _ -> 2
      end

    %{
      "class_uid" => 4001,
      "category_uid" => 4,
      "type_uid" => 400_199,
      "severity_id" => severity_id,
      "status" => new_state,
      "time" => to_iso8601(observed_at),
      "message" =>
        "#{String.upcase(protocol)} state changed from #{old_state} to #{new_state} on #{device_uid} (neighbor #{neighbor})",
      "metadata" => %{
        "product" => %{"name" => "ServiceRadar", "vendor_name" => "Carver Automation"},
        "version" => "1.3.0"
      },
      "device" => %{"uid" => device_uid},
      "unmapped" => %{
        "protocol" => protocol,
        "neighbor" => neighbor,
        "old_state" => old_state,
        "new_state" => new_state,
        "interface_name" => attrs[:interface_name] || attrs["interface_name"],
        "level_or_area" => attrs[:level_or_area] || attrs["level_or_area"],
        "flaps_1h" => attrs[:flaps_1h] || attrs["flaps_1h"],
        "is_flapping" => attrs[:is_flapping] || attrs["is_flapping"] || false
      }
    }
  end

  defp publish_event(kind, payload, opts) do
    publish_fun = Keyword.get(opts, :publish, &JetStreamPublish.publish/3)
    msg_id = Keyword.get(opts, :msg_id, Ecto.UUID.generate())

    body_map =
      payload
      |> Map.put_new("observed_at", DateTime.to_iso8601(DateTime.utc_now()))
      |> Map.put_new("schema_version", "1.0")

    with {:ok, encoded} <- Jason.encode(body_map),
         :ok <- publish_fun.(subject(kind), encoded, msg_id: msg_id) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("routing telemetry publish failed", kind: kind, reason: inspect(reason))
        {:error, reason}
    end
  end

  defp to_iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_iso8601(value) when is_binary(value), do: value
  defp to_iso8601(_), do: DateTime.to_iso8601(DateTime.utc_now())
end
