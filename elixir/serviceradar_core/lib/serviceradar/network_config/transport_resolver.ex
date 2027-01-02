defmodule ServiceRadar.NetworkConfig.TransportResolver do
  @moduledoc """
  Deterministic transport resolver for NCM profiles (`ssh | telnet | gnmi | auto`)
  and `dual` mixed-fleet executions.

  Enforces independent control-plane configuration eligibility (`read_verified`
  for reads; `write_enabled` for writes), verified `CapabilityResponse`
  (canonical encoding + matching origin/model), and dedicated `gnmi_config`
  CNPG credentials. Explicit `gnmi` fails fast; `auto` falls back to Chasm
  `ssh` only when an SSH credential rule matches.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.CredentialResolver.Gnmi, as: GnmiCreds
  alias ServiceRadar.NetworkConfig.DeviceGnmiCapability
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.TransportResolver.Eligibility

  require Ash.Query

  @type resolution :: %{
          transport: String.t(),
          config_format: String.t(),
          port: pos_integer(),
          reason: atom(),
          yang_models: [map()],
          gnmi_version: String.t() | nil
        }

  @default_gnmi_ports %{
    "arista_eos" => 6030,
    "nokia_srl" => 9339,
    "sonic" => 9339,
    "cisco_iosxr" => 57_400
  }

  @write_operations MapSet.new(["script", "restore", "gnmi_set", "rollback"])

  @spec default_gnmi_port(String.t() | nil) :: pos_integer()
  def default_gnmi_port(vendor_syntax) when is_binary(vendor_syntax) do
    Map.get(@default_gnmi_ports, String.downcase(String.trim(vendor_syntax)), 9339)
  end

  def default_gnmi_port(_), do: 9339

  @spec resolve(map(), keyword()) :: {:ok, resolution()} | {:error, term()}
  def resolve(target_ctx, opts \\ []) when is_map(target_ctx) do
    requested = Map.get(target_ctx, :requested_transport) || "auto"
    encoding = Map.get(target_ctx, :gnmi_encoding) || "json_ietf"

    case requested do
      "ssh" ->
        {:ok, ssh_resolution(target_ctx, :explicit_ssh)}

      "telnet" ->
        {:ok,
         %{
           transport: "telnet",
           config_format: "cli_text",
           port: Map.get(target_ctx, :port) || 23,
           reason: :explicit_telnet,
           yang_models: [],
           gnmi_version: nil
         }}

      "gnmi" ->
        resolve_explicit_gnmi(target_ctx, encoding, opts)

      "auto" ->
        resolve_auto(target_ctx, encoding, opts)

      other ->
        {:error, {:unsupported_transport, other}}
    end
  end

  @doc "Return true when device DPI metadata advertises a `gnmi.candidate` signal."
  @spec dpi_gnmi_candidate?(map() | nil) :: boolean()
  def dpi_gnmi_candidate?(%{"dpi" => %{"gnmi.candidate" => entry}}) when is_map(entry), do: true
  def dpi_gnmi_candidate?(%{dpi: %{"gnmi.candidate" => entry}}) when is_map(entry), do: true
  def dpi_gnmi_candidate?(%{"gnmi_candidate" => %{"detected" => true}}), do: true
  def dpi_gnmi_candidate?(%{"dpi.protocol" => "gnmi.candidate"}), do: true
  def dpi_gnmi_candidate?(_), do: false

  @doc "Parse TCP port from a `host:port` or `[ipv6]:port` endpoint string."
  @spec parse_endpoint_port(String.t() | nil) :: pos_integer() | nil
  defdelegate parse_endpoint_port(endpoint), to: Eligibility

  @doc "Parse normalized host from a `host:port` or `[ipv6]:port` endpoint string."
  @spec parse_endpoint_host(String.t() | nil) :: String.t() | nil
  defdelegate parse_endpoint_host(endpoint), to: Eligibility

  defp resolve_explicit_gnmi(target_ctx, encoding, opts) do
    caps = fetch_capabilities(target_ctx, opts)

    case evaluate_gnmi_eligibility(target_ctx, encoding, caps, opts) do
      {:ok, verified_caps} ->
        {:ok, gnmi_resolution(target_ctx, encoding, verified_caps, :explicit_gnmi)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_auto(target_ctx, encoding, opts) do
    caps = fetch_capabilities(target_ctx, opts)

    case evaluate_gnmi_eligibility(target_ctx, encoding, caps, opts) do
      {:ok, verified_caps} ->
        {:ok, gnmi_resolution(target_ctx, encoding, verified_caps, :auto_verified_gnmi)}

      {:error, gnmi_reason} ->
        if has_ssh_credentials?(target_ctx, opts) do
          needs_probe? =
            dpi_gnmi_candidate?(Map.get(target_ctx, :device_metadata)) and
              unprobed_capabilities?(caps) and
              gnmi_reason != :gnmi_startup_config_unsupported

          reason = if needs_probe?, do: :auto_fallback_ssh_needs_probe, else: :auto_fallback_ssh
          {:ok, ssh_resolution(target_ctx, reason)}
        else
          fallback_err =
            if gnmi_reason == :gnmi_write_not_eligible,
              do: :gnmi_write_not_eligible,
              else: :gnmi_eligibility_unknown

          {:error, fallback_err}
        end
    end
  end

  defp evaluate_gnmi_eligibility(target_ctx, encoding, caps, opts) do
    write_op? = write_operation?(target_ctx)
    scope_targets = required_scope_targets(target_ctx)
    norm_encoding = encoding |> to_string() |> String.trim() |> String.downcase()

    cond do
      Map.get(target_ctx, :config_kind) == "startup" ->
        {:error, :gnmi_startup_config_unsupported}

      not encoding_allowed_for_operation?(target_ctx, norm_encoding) ->
        {:error, {:gnmi_encoding_not_supported, encoding}}

      not is_map(caps) ->
        case verify_gnmi_credentials(target_ctx, caps, opts) do
          :ok -> {:error, :gnmi_capabilities_missing}
          {:error, reason} -> {:error, reason}
        end

      true ->
        with :ok <- verify_gnmi_credentials(target_ctx, caps, opts) do
          cond do
            not probe_succeeded?(caps) ->
              {:error, :gnmi_probe_failed}

            not supports_encoding?(caps, norm_encoding) ->
              {:error, {:gnmi_encoding_not_supported, encoding}}

            not Eligibility.read_verified?(caps) ->
              {:error, :gnmi_read_not_verified}

            write_op? and not Eligibility.write_eligible?(target_ctx, caps, opts) ->
              {:error, :gnmi_write_not_eligible}

            true ->
              with :ok <- Eligibility.verify_endpoint_binding(target_ctx, caps) do
                Eligibility.verify_scope_targets_against_caps(caps, scope_targets)
              end
          end
        end
    end
  end

  defp unprobed_capabilities?(nil), do: true

  defp unprobed_capabilities?(caps) when is_map(caps) do
    status = Eligibility.cap_get(caps, :probe_status)
    status == "unprobed" or (status in [nil, ""] and map_size(caps) == 0)
  end

  defp unprobed_capabilities?(_), do: true

  defp encoding_allowed_for_operation?(_target_ctx, norm_encoding),
    do: norm_encoding == "json_ietf"

  defp ssh_resolution(target_ctx, reason) do
    %{
      transport: "ssh",
      config_format: "cli_text",
      port: Map.get(target_ctx, :port) || 22,
      reason: reason,
      yang_models: [],
      gnmi_version: nil
    }
  end

  defp gnmi_resolution(target_ctx, _encoding, caps, reason) do
    port = effective_gnmi_port(target_ctx, caps)

    %{
      transport: "gnmi",
      config_format: "yang_json_ietf",
      port: port,
      reason: reason,
      yang_models:
        Eligibility.normalize_models(Eligibility.cap_get(caps, :supported_models) || []),
      gnmi_version: Eligibility.cap_get(caps, :gnmi_version)
    }
  end

  defp effective_gnmi_port(target_ctx, caps) do
    Map.get(target_ctx, :gnmi_port) ||
      (is_map(caps) && Eligibility.cap_get(caps, :port)) ||
      (is_map(caps) && parse_endpoint_port(Eligibility.cap_get(caps, :endpoint))) ||
      default_gnmi_port(Map.get(target_ctx, :vendor_syntax))
  end

  defp fetch_capabilities(target_ctx, opts) do
    case Keyword.get(opts, :capabilities_lookup) do
      fun when is_function(fun, 1) ->
        fun.(Map.get(target_ctx, :device_uid))

      nil ->
        Map.get(target_ctx, :capabilities) || load_cached_capabilities(target_ctx, opts)
    end
  end

  defp load_cached_capabilities(target_ctx, opts) do
    device_uid = Map.get(target_ctx, :device_uid)
    actor = Keyword.get(opts, :capability_actor, SystemActor.system(:ncm_transport_resolver))

    if is_binary(device_uid) and device_uid != "" do
      load_ncm_capability(device_uid, actor) || load_telemetry_capability(device_uid, actor)
    end
  rescue
    _ -> nil
  end

  defp load_ncm_capability(device_uid, actor) do
    case DeviceGnmiCapability.get_by_device(device_uid, actor: actor) do
      {:ok, %DeviceGnmiCapability{} = cap} ->
        verified_ok? = cap.probe_status == "succeeded" and cap.read_verified == true

        %{
          "probe_status" => cap.probe_status,
          "supported" => cap.probe_status == "succeeded",
          "gnmi_version" => cap.gnmi_version,
          "supported_encodings" => cap.supported_encodings || [],
          "supported_models" => cap.supported_models || [],
          "config_eligibility" =>
            if(verified_ok?, do: cap.config_eligibility, else: "unverified"),
          "read_verified" => verified_ok?,
          "write_enabled" => verified_ok? and cap.write_enabled == true,
          "verified_origin" => cap.verified_origin,
          "verified_paths" => cap.verified_paths || [],
          "endpoint" => cap.endpoint,
          "port" => cap.port || parse_endpoint_port(cap.endpoint)
        }

      _ ->
        nil
    end
  end

  defp load_telemetry_capability(device_uid, actor) do
    case GnmiTargetAssignment
         |> Ash.Query.filter(device_uid == ^device_uid and enabled == true)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [assignment | _]} ->
        cache = Map.get(assignment, :capabilities_cache)

        if is_map(cache) and map_size(cache) > 0 do
          cache
          |> Map.put_new("endpoint", assignment.endpoint)
          |> Map.put_new("port", parse_endpoint_port(assignment.endpoint))
        end

      _ ->
        nil
    end
  end

  defp verify_gnmi_credentials(target_ctx, caps, opts) do
    case Keyword.get(opts, :gnmi_credential_check) do
      fun when is_function(fun, 1) ->
        case fun.(target_ctx) do
          true ->
            :ok

          :ok ->
            :ok

          {:ok, creds} when is_map(creds) ->
            target_ctx
            |> Map.get(:gnmi_tls_mode)
            |> GnmiCreds.resolve_tls_mode(creds)
            |> ok_only()

          {:error, reason} ->
            {:error, reason}

          _ ->
            {:error, :no_matching_gnmi_config_credential}
        end

      nil ->
        op = gnmi_operation_for(target_ctx)

        ctx =
          target_ctx
          |> Map.put(:provider, "gnmi")
          |> Map.put(:purpose, "gnmi_config")
          |> Map.put(:operation, op)
          |> Map.put(:port, effective_gnmi_port(target_ctx, caps))

        with {:ok, creds} <- CredentialResolver.resolve_for_target(ctx, opts),
             {:ok, _tls_mode} <-
               GnmiCreds.resolve_tls_mode(Map.get(target_ctx, :gnmi_tls_mode), creds) do
          :ok
        else
          {:error, :missing_gnmi_client_certificate} ->
            {:error, :missing_gnmi_client_certificate}

          {:error, :missing_gnmi_credentials} ->
            {:error, :missing_gnmi_credentials}

          {:error, {:invalid_gnmi_tls_mode, _} = err} ->
            {:error, err}

          {:error, _} ->
            {:error, :no_matching_gnmi_config_credential}
        end
    end
  end

  defp ok_only({:ok, _}), do: :ok
  defp ok_only(err), do: err

  defp has_ssh_credentials?(target_ctx, opts) do
    case Keyword.get(opts, :ssh_credential_check) do
      fun when is_function(fun, 1) ->
        fun.(target_ctx)

      nil ->
        op = cli_operation_for(target_ctx)

        ctx =
          target_ctx
          |> Map.put(:provider, "ncm")
          |> Map.put(:transport, "ssh")
          |> Map.put(:operation, op)
          |> Map.put(:port, Map.get(target_ctx, :port) || 22)

        match?({:ok, _}, CredentialResolver.resolve_for_target(ctx, opts))
    end
  end

  defp gnmi_operation_for(target_ctx) do
    case to_string(Map.get(target_ctx, :operation) || "backup") do
      op when op in ["gnmi_capabilities", "gnmi_get", "gnmi_set"] -> op
      op when op in ["script", "restore", "rollback"] -> "gnmi_set"
      _ -> "gnmi_get"
    end
  end

  defp cli_operation_for(target_ctx) do
    case to_string(Map.get(target_ctx, :operation) || "backup") do
      op when op in ["backup", "diagnostic", "script", "rollback"] -> op
      "restore" -> "rollback"
      "gnmi_set" -> "script"
      "gnmi_get" -> "backup"
      _ -> "backup"
    end
  end

  defp write_operation?(target_ctx) do
    op = to_string(Map.get(target_ctx, :operation) || "backup")
    MapSet.member?(@write_operations, op)
  end

  defp probe_succeeded?(caps) do
    status = Eligibility.cap_get(caps, :probe_status)
    supported = Eligibility.cap_get(caps, :supported)
    err = Eligibility.cap_get(caps, :error_code)

    cond do
      is_binary(status) and status != "" -> status == "succeeded"
      supported == false -> false
      is_binary(err) and err != "" -> false
      true -> true
    end
  end

  defp supports_encoding?(caps, encoding) do
    target = encoding |> to_string() |> String.trim() |> String.upcase()
    encodings = Eligibility.cap_get(caps, :supported_encodings) || []

    Enum.any?(encodings, fn e ->
      e |> to_string() |> String.trim() |> String.upcase() == target
    end)
  end

  defp required_scope_targets(target_ctx) do
    default_origin = GnmiPath.fetch_origin(target_ctx, :gnmi_origin, "openconfig")

    case Map.get(target_ctx, :gnmi_scope_targets) do
      [_ | _] = list ->
        Enum.map(list, fn
          %{"path" => p} = m ->
            %{origin: GnmiPath.fetch_origin(m, "origin", default_origin), path: p}

          %{path: p} = m ->
            %{origin: GnmiPath.fetch_origin(m, :origin, default_origin), path: p}

          p when is_binary(p) ->
            %{origin: default_origin, path: p}
        end)

      _ ->
        [%{origin: default_origin, path: "/"}]
    end
  end
end
