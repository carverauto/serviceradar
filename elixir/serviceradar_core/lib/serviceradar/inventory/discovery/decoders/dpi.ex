defmodule ServiceRadar.Inventory.Discovery.Decoders.Dpi do
  @moduledoc """
  Decodes a `serviceradar.netprobe.dpi.v1` payload into device observations.

  Ported from `go/pkg/agent/netprobe/translator.go`
  (`DpiEventToDiscoveredDevice`), whose output is pinned as golden fixtures so
  this port can be SHOWN to be behavior-preserving.

  Registered `:enrichment_only`, and more emphatically than the fingerprint
  schema: a DPI event's natural subject is a 5-tuple, not a device, so the
  address below is a CHOICE between two endpoints rather than an observation of
  one thing. Allowing that choice to create devices would mint one per arbitrary
  internet peer.

  Unlike the fingerprint decoder, `profile_id` and `interface` are written even
  when empty -- the Go translator builds them into the literal map with no
  delete-if-empty pass. Reproduced rather than tidied.

  Emits OBSERVATIONS ONLY; identity is stamped by `DiscoveryIngestor`. See the
  Fingerprint decoder for why `_alias_collector_ip` is deliberately not emitted.
  """

  alias Serviceradar.Agent.Netprobe.V1.DpiEvent
  alias Serviceradar.Agent.Netprobe.V1.DpiEventBatch
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Inventory.Discovery.Decoders.Timestamps

  @source "passive-netprobe"
  @base "dpi"
  @gnmi_candidate_protocol "gnmi.candidate"
  @gnmi_ports [6030, 9339, 57_400, 50_051]

  @type observation :: %{optional(String.t()) => term()}
  @type stats :: %{atom() => non_neg_integer()}

  @spec decode(binary(), keyword()) :: {:ok, [observation()], stats()} | {:error, term()}
  def decode(payload, opts \\ [])

  def decode(payload, opts) when is_binary(payload) and is_list(opts) do
    case safe_decode(payload) do
      {:ok, %DpiEventBatch{events: events, subject_ips: subject_ips}} ->
        {observations, stats} = translate(events, subject_ips || [], opts)
        {:ok, observations, stats}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def decode(_payload, _opts), do: {:error, :invalid_payload}

  defp safe_decode(payload) do
    {:ok, DpiEventBatch.decode(payload)}
  rescue
    error -> {:error, {:decode_failed, Exception.message(error)}}
  end

  defp translate(events, subject_ips, opts) do
    events
    |> Enum.with_index()
    |> Enum.reduce(
      {[], %{events: 0, observations: 0, skipped_no_protocol: 0, skipped_no_ip: 0}},
      fn
        {event, index}, {acc, stats} ->
          stats = Map.update!(stats, :events, &(&1 + 1))

          case observation(event, Enum.at(subject_ips, index), opts) do
            {:ok, observation} ->
              {[observation | acc], Map.update!(stats, :observations, &(&1 + 1))}

            {:skip, reason} ->
              {acc, Map.update(stats, reason, 1, &(&1 + 1))}
          end
      end
    )
    |> then(fn {acc, stats} -> {Enum.reverse(acc), stats} end)
  end

  defp observation(%DpiEvent{} = event, chosen_subject, opts) do
    protocol = event.protocol |> trim() |> String.downcase()
    ip = subject_ip(event, chosen_subject, protocol)

    cond do
      protocol == "" ->
        {:skip, :skipped_no_protocol}

      ip == "" ->
        {:skip, :skipped_no_ip}

      true ->
        if protocol == @gnmi_candidate_protocol do
          maybe_publish_gnmi_candidate_ocsf(event, ip, opts)
        end

        {:ok, %{"ip" => ip, "metadata" => metadata(event, ip, protocol)}}
    end
  end

  defp observation(_event, _chosen_subject, _opts), do: {:skip, :skipped_no_protocol}

  # For `gnmi.candidate`, the dissector matches a TCP TLS ClientHello sent from
  # a client to a gNMI server port, so the destination endpoint is always the
  # candidate network device -- even when an older netprobe binary populated
  # `subject_ips` with the originating collector/source address.
  defp subject_ip(%DpiEvent{} = event, chosen_subject, @gnmi_candidate_protocol) do
    case trim(event.destination_ip) do
      "" -> subject_ip(event, chosen_subject, nil)
      destination -> destination
    end
  end

  # A DPI event has two endpoints and the device is a choice between them. The
  # collector's own address wins when it is EITHER one -- and only netprobe can
  # apply that rule, because only netprobe knows its own address. So it makes the
  # choice and sends it in `subject_ips`, positionally aligned with `events`.
  #
  # The fallback is source-then-destination, which is what core can work out
  # alone. It is reached when the producer is too old to send a subject, or sent
  # an empty one -- and it is WRONG whenever the collector was the destination,
  # which is precisely why the choice moved to the producer.
  defp subject_ip(%DpiEvent{} = event, chosen_subject, _protocol) do
    case trim(chosen_subject) do
      "" ->
        case trim(event.source_ip) do
          "" -> trim(event.destination_ip)
          source -> source
        end

      chosen ->
        chosen
    end
  end

  defp metadata(%DpiEvent{} = event, ip, protocol) do
    observed_at = event.observed_at_unix_nano || 0
    observed_text = Timestamps.rfc3339_nano(observed_at)

    base =
      put_observed_at(
        %{
          "#{@base}.source" => @source,
          "#{@base}.profile_id" => trim(event.profile_id),
          "#{@base}.interface" => trim(event.interface_name),
          "#{@base}.protocol" => protocol,
          "#{@base}.#{protocol}.count" => "1",
          "#{@base}.#{protocol}.confidence" => confidence(event.confidence),
          "_alias_last_seen_ip" => ip
        },
        ip,
        protocol,
        observed_at,
        observed_text
      )

    if protocol == @gnmi_candidate_protocol do
      Map.put(base, "gnmi_candidate", gnmi_candidate_metadata(event, observed_text))
    else
      base
    end
  end

  @doc """
  Builds an OCSF v1.7.0 Network Activity Scan (`category_uid: 4`,
  `class_uid: 4001`, `activity_id: 99`, `type_uid: 400199`) event map for a
  passive DPI `gnmi.candidate` detection.
  """
  @spec build_gnmi_candidate_ocsf_event(DpiEvent.t(), String.t()) :: map()
  def build_gnmi_candidate_ocsf_event(%DpiEvent{} = event, subject_ip)
      when is_binary(subject_ip) do
    port = candidate_port(event)
    time = event_time(event.observed_at_unix_nano)

    observables = maybe_add_port_observable([OCSF.ip_observable(subject_ip)], port)

    %{
      time: time,
      category_uid: OCSF.category_network_activity(),
      class_uid: OCSF.class_network_activity(),
      activity_id: OCSF.activity_network_scan(),
      type_uid: OCSF.type_uid(OCSF.class_network_activity(), OCSF.activity_network_scan()),
      activity_name: OCSF.network_activity_name(OCSF.activity_network_scan()),
      severity_id: OCSF.severity_informational(),
      severity: "Informational",
      status_id: OCSF.status_success(),
      status: "Success",
      message:
        "Passive DPI detected gNMI TLS/ALPN h2 candidate on #{subject_ip}#{if port, do: ":#{port}", else: ""}",
      metadata: OCSF.build_metadata(product_name: "netprobe-dpi"),
      device: OCSF.build_device(ip: subject_ip),
      src_endpoint:
        OCSF.build_endpoint(
          ip: blank_to_nil(trim(event.source_ip)),
          port: positive_port(event.source_port)
        ),
      dst_endpoint:
        OCSF.build_endpoint(
          ip: blank_to_nil(trim(event.destination_ip)),
          port: positive_port(event.destination_port)
        ),
      observables: observables,
      log_name: @gnmi_candidate_protocol,
      log_provider: "netprobe-dpi",
      unmapped: %{
        "protocol" => @gnmi_candidate_protocol,
        "dissector_id" => blank_to_nil(trim(event.dissector_id)),
        "confidence" => confidence(event.confidence),
        "port" => port
      }
    }
  end

  defp maybe_publish_gnmi_candidate_ocsf(event, ip, opts) do
    attrs = build_gnmi_candidate_ocsf_event(event, ip)

    case Keyword.get(opts, :ocsf_publisher) do
      fun when is_function(fun, 1) ->
        fun.(attrs)

      _ ->
        if Keyword.has_key?(opts, :publish) or Process.whereis(ServiceRadar.Repo) != nil do
          pub_opts =
            [family: :inventory]
            |> maybe_opt(:publish, Keyword.get(opts, :publish))
            |> maybe_opt(:suppress?, Keyword.get(opts, :suppress?))

          OcsfEventPublisher.publish(attrs, pub_opts)
        end
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp gnmi_candidate_metadata(%DpiEvent{} = event, observed_text) do
    %{
      "detected" => true,
      "protocol" => @gnmi_candidate_protocol,
      "confidence" => confidence(event.confidence),
      "dissector_id" => blank_to_nil(trim(event.dissector_id)),
      "port" => candidate_port(event),
      "transport_protocol" => blank_to_nil(trim(event.transport_protocol)),
      "observed_at" => blank_to_nil(observed_text)
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp candidate_port(%DpiEvent{destination_port: dport, source_port: sport}) do
    cond do
      is_integer(dport) and dport in @gnmi_ports -> dport
      is_integer(sport) and sport in @gnmi_ports -> sport
      is_integer(dport) and dport > 0 -> dport
      is_integer(sport) and sport > 0 -> sport
      true -> nil
    end
  end

  defp positive_port(port) when is_integer(port) and port > 0, do: port
  defp positive_port(_), do: nil

  defp maybe_add_port_observable(list, port) when is_integer(port) and port > 0 do
    list ++ [OCSF.port_observable(port)]
  end

  defp maybe_add_port_observable(list, _), do: list

  defp event_time(ns) when is_integer(ns) and ns > 0 do
    case DateTime.from_unix(ns, :nanosecond) do
      {:ok, dt} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp event_time(_), do: DateTime.utc_now()

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val), do: val

  defp maybe_opt(opts, _key, nil), do: opts
  defp maybe_opt(opts, key, val), do: Keyword.put(opts, key, val)

  defp put_observed_at(metadata, ip, _protocol, observed_at, _text) when observed_at <= 0,
    do: Map.put(metadata, "ip_alias:" <> ip, "")

  defp put_observed_at(metadata, ip, protocol, _observed_at, text) do
    metadata
    |> Map.put("#{@base}.#{protocol}.last_observed_at", text)
    |> Map.put("#{@base}.observed_at", text)
    |> Map.put("_alias_last_seen_at", text)
    |> Map.put("ip_alias:" <> ip, text)
  end

  defp confidence(nil), do: "0.000"
  defp confidence(value), do: :erlang.float_to_binary(value * 1.0, decimals: 3)

  defp trim(nil), do: ""
  defp trim(value), do: value |> to_string() |> String.trim()
end
