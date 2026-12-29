defmodule ServiceRadar.Gnmi.CapabilitiesProbe do
  @moduledoc """
  Shared API-first domain service for one-click / targeted gNMI `Capabilities`
  probing.

  Dispatches a NATS request-reply probe to `serviceradar.control.gnmi.probe.<pool_id>`
  so an enrolled collector in the target pool executes the unary gNMI
  `Capabilities` RPC, emits an OCSF v1.7.0 Scan Activity event (`category_uid: 6`,
  `class_uid: 6007`, `activity_id: 2` Completed or `6` Error), and caches the
  discovered capability summary on `GnmiTargetAssignment` when present.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.Repo

  @probe_subject_prefix "serviceradar.control.gnmi.probe."
  @probe_reply_subject_prefix "serviceradar.control.gnmi.probe_replies."
  @default_timeout_ms 10_000
  @log_provider "gnmi-capabilities"
  @log_name "gnmi.capabilities.probe"

  @type probe_result :: %{
          supported: boolean(),
          has_proto: boolean(),
          openconfig_interfaces_supported: boolean(),
          supported_models: [map()],
          gnmi_version: String.t() | nil,
          latency_ms: non_neg_integer() | nil,
          error_code: String.t() | nil,
          error_detail: String.t() | nil
        }

  @doc "NATS request-reply subject for probing through `pool_id`."
  @spec subject_for_pool(String.t()) :: String.t()
  def subject_for_pool(pool_id) when is_binary(pool_id) do
    @probe_subject_prefix <> String.trim(pool_id)
  end

  @doc "Dedicated NATS reply subject for a capabilities probe targeting `pool_id`."
  @spec reply_subject_for_pool(String.t()) :: String.t()
  def reply_subject_for_pool(pool_id) when is_binary(pool_id) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    @probe_reply_subject_prefix <> String.trim(pool_id) <> "." <> token
  end

  @doc """
  Executes a gNMI `Capabilities` probe over NATS request-reply and emits an
  OCSF `6007` (`category_uid: 6`) Scan Activity event.
  """
  @spec probe(map(), keyword()) :: {:ok, probe_result()} | {:error, term()}
  def probe(params, opts \\ []) when is_map(params) do
    pool_id = param(params, :pool_id)
    endpoint = param(params, :endpoint)
    device_uid = param(params, :device_uid)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    request_fun = Keyword.get(opts, :request, &default_nats_request/3)
    emit_ocsf = Keyword.get(opts, :publish_ocsf, &default_publish_ocsf/2)
    cache_fun = Keyword.get(opts, :cache_capabilities, &default_cache_capabilities/4)
    actor = Keyword.get(opts, :actor, SystemActor.system(:gnmi_capabilities_probe))

    cond do
      not present?(pool_id) ->
        {:error, :missing_pool_id}

      not present?(endpoint) ->
        {:error, :missing_endpoint}

      true ->
        subject = subject_for_pool(pool_id)
        reply_to = reply_subject_for_pool(pool_id)
        started_ms = System.monotonic_time(:millisecond)

        payload =
          %{
            "schema" => "serviceradar.gnmi.capabilities_probe_request.v1",
            "pool_id" => pool_id,
            "endpoint" => endpoint,
            "device_uid" => device_uid,
            "tls_mode" => param(params, :tls_mode) || "verified_tls",
            "server_name" => param(params, :server_name),
            "credential_grant_id" => param(params, :credential_grant_id)
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        case request_fun.(subject, Jason.encode!(payload),
               receive_timeout: timeout_ms,
               reply_to: reply_to
             ) do
          {:ok, %{body: body}} ->
            elapsed = max(System.monotonic_time(:millisecond) - started_ms, 0)

            handle_probe_reply(
              body,
              pool_id,
              endpoint,
              device_uid,
              elapsed,
              emit_ocsf,
              cache_fun,
              actor,
              opts
            )

          {:error, reason} ->
            elapsed = max(System.monotonic_time(:millisecond) - started_ms, 0)

            report = %{
              supported: false,
              has_proto: false,
              openconfig_interfaces_supported: false,
              supported_models: [],
              gnmi_version: nil,
              latency_ms: elapsed,
              error_code: "probe_transport_error",
              error_detail: format_error(reason)
            }

            _ = emit_ocsf.(build_ocsf_event(pool_id, endpoint, device_uid, report), opts)
            {:error, reason}
        end
    end
  end

  @doc """
  Builds an OCSF v1.7.0 Scan Activity (`category_uid: 6`, `class_uid: 6007`)
  event map for a capabilities probe result.
  """
  @spec build_ocsf_event(String.t(), String.t(), String.t() | nil, probe_result()) :: map()
  def build_ocsf_event(pool_id, endpoint, device_uid, report) do
    success? = report.supported == true and is_nil(report.error_code)

    activity_id =
      if success?,
        do: OCSF.activity_scan_completed(),
        else: OCSF.activity_scan_error()

    {host, port} = split_endpoint(endpoint)

    observables =
      []
      |> maybe_add_host_observable(host)
      |> maybe_add_port_observable(port)

    device =
      []
      |> maybe_kw(:uid, device_uid)
      |> maybe_kw(:ip, if(ip_address?(host), do: host))
      |> maybe_kw(:hostname, if(ip_address?(host), do: nil, else: host))
      |> OCSF.build_device()

    %{
      time: DateTime.utc_now(),
      category_uid: OCSF.category_application_activity(),
      class_uid: OCSF.class_scan_activity(),
      activity_id: activity_id,
      type_uid: OCSF.type_uid(OCSF.class_scan_activity(), activity_id),
      activity_name: OCSF.scan_activity_name(activity_id),
      severity_id: if(success?, do: OCSF.severity_informational(), else: OCSF.severity_medium()),
      severity: if(success?, do: "Informational", else: "Medium"),
      status_id: if(success?, do: OCSF.status_success(), else: OCSF.status_failure()),
      status: if(success?, do: "Success", else: "Failure"),
      status_code: report.error_code,
      status_detail: report.error_detail,
      message:
        if(success?,
          do: "gNMI Capabilities probe succeeded for #{endpoint}",
          else: "gNMI Capabilities probe failed for #{endpoint}"
        ),
      metadata: OCSF.build_metadata(product_name: @log_provider),
      device: device,
      dst_endpoint:
        OCSF.build_endpoint(
          ip: if(ip_address?(host), do: host),
          hostname: if(not ip_address?(host), do: host),
          port: port
        ),
      observables: observables,
      log_name: @log_name,
      log_provider: @log_provider,
      unmapped: %{
        "pool_id" => pool_id,
        "endpoint" => endpoint,
        "supported" => report.supported,
        "has_proto" => report.has_proto,
        "openconfig_interfaces_supported" => report.openconfig_interfaces_supported,
        "gnmi_version" => report.gnmi_version,
        "latency_ms" => report.latency_ms,
        "supported_models_count" => length(report.supported_models || [])
      }
    }
  end

  defp handle_probe_reply(
         body,
         pool_id,
         endpoint,
         device_uid,
         elapsed,
         emit_ocsf,
         cache_fun,
         actor,
         opts
       ) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) ->
        report = %{
          supported: decoded["supported"] == true,
          has_proto: decoded["has_proto"] == true,
          openconfig_interfaces_supported: decoded["openconfig_interfaces_supported"] == true,
          supported_models: List.wrap(decoded["supported_models"]),
          gnmi_version: decoded["gnmi_version"],
          latency_ms: decoded["latency_ms"] || elapsed,
          error_code: decoded["error_code"],
          error_detail: decoded["error_detail"]
        }

        _ = emit_ocsf.(build_ocsf_event(pool_id, endpoint, device_uid, report), opts)

        if is_binary(device_uid) and device_uid != "" do
          _ = cache_fun.(pool_id, device_uid, report, actor)
        end

        {:ok, report}

      _ ->
        {:error, :invalid_probe_reply}
    end
  end

  defp default_nats_request(subject, payload, request_opts) do
    timeout_ms = Keyword.get(request_opts, :receive_timeout, @default_timeout_ms)
    reply_to = Keyword.fetch!(request_opts, :reply_to)

    with {:ok, conn} <- Connection.get(),
         {:ok, sid} <- Gnat.sub(conn, self(), reply_to) do
      try do
        with :ok <- Gnat.pub(conn, subject, payload, reply_to: reply_to) do
          receive do
            {:msg, %{topic: ^reply_to, body: body}} -> {:ok, %{body: body}}
          after
            timeout_ms -> {:error, :timeout}
          end
        end
      after
        Gnat.unsub(conn, sid)
      end
    end
  catch
    :exit, _ -> {:error, :disconnected}
  end

  defp default_publish_ocsf(attrs, opts) do
    pub_opts =
      [family: :observability]
      |> maybe_opt(:publish, Keyword.get(opts, :publish))
      |> maybe_opt(:suppress?, Keyword.get(opts, :suppress?))

    OcsfEventPublisher.publish(attrs, pub_opts)
  end

  defp default_cache_capabilities(pool_id, device_uid, report, actor) do
    if Process.whereis(Repo) do
      case GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid,
             actor: actor,
             not_found_error?: false
           ) do
        {:ok, %GnmiTargetAssignment{} = assignment} ->
          cache_map = %{
            "supported" => report.supported,
            "has_proto" => report.has_proto,
            "openconfig_interfaces_supported" => report.openconfig_interfaces_supported,
            "gnmi_version" => report.gnmi_version,
            "supported_models" => report.supported_models,
            "latency_ms" => report.latency_ms,
            "error_code" => report.error_code,
            "probed_at" => DateTime.to_iso8601(DateTime.utc_now())
          }

          assignment
          |> Ash.Changeset.for_update(:cache_capabilities, %{capabilities_cache: cache_map},
            actor: actor
          )
          |> Ash.update(actor: actor)

        _ ->
          :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  end

  defp split_endpoint(endpoint) when is_binary(endpoint) do
    case Regex.run(~r/\A\[([^\]]+)\]:(\d+)\z/, endpoint) do
      [_, host, port_str] ->
        {host, String.to_integer(port_str)}

      nil ->
        case String.split(endpoint, ":", parts: 2) do
          [host, port_str] ->
            case Integer.parse(port_str) do
              {port, ""} -> {host, port}
              _ -> {endpoint, nil}
            end

          _ ->
            {endpoint, nil}
        end
    end
  end

  defp ip_address?(nil), do: false

  defp ip_address?(host) do
    match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))
  end

  defp maybe_add_host_observable(list, nil), do: list
  defp maybe_add_host_observable(list, ""), do: list

  defp maybe_add_host_observable(list, host) do
    if ip_address?(host) do
      [OCSF.ip_observable(host) | list]
    else
      [OCSF.hostname_observable(host) | list]
    end
  end

  defp maybe_add_port_observable(list, port) when is_integer(port) and port > 0 do
    [OCSF.port_observable(port) | list]
  end

  defp maybe_add_port_observable(list, _), do: list

  defp maybe_kw(kw, _key, nil), do: kw
  defp maybe_kw(kw, _key, ""), do: kw
  defp maybe_kw(kw, key, val), do: Keyword.put(kw, key, val)

  defp maybe_opt(opts, _key, nil), do: opts
  defp maybe_opt(opts, key, val), do: Keyword.put(opts, key, val)

  defp param(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      val when is_binary(val) -> String.trim(val)
      val when is_atom(val) and not is_nil(val) -> Atom.to_string(val)
      _ -> nil
    end
  end

  defp present?(val) when is_binary(val), do: val != ""
  defp present?(_), do: false

  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
