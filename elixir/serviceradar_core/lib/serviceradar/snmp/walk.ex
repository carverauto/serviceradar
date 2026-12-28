defmodule ServiceRadar.SNMP.Walk do
  @moduledoc """
  Shared API-first domain service for on-demand SNMP walks against managed devices.

  Both HTTP/JSON controllers (`ServiceRadarWebNGWeb.Api.SnmpWalkController`) and
  the MIB Browser LiveView (`DiagnosticsLive.Mibs`) call this module so RBAC,
  credential resolution, validation, redaction, and OID translation share one
  boundary.

  Credentials are resolved exclusively from CNPG via
  `ServiceRadar.SNMPProfiles.CredentialResolver` (device overrides, credential
  rules, and SNMP profiles). Raw plaintext community strings and SNMPv3
  passwords are never accepted from callers and are stripped from persisted
  `agent_commands` rows by `ServiceRadar.Edge.AgentCommandRecordPolicy`.
  """

  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadar.SNMP.MibTranslator
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.ProtocolFormatter

  require Ash.Expr
  require Ash.Query

  @command_type "snmp.walk"
  @run_permission "snmp.walk.run"

  @default_port 161
  @default_max_varbinds 250
  @min_max_varbinds 1
  @max_max_varbinds 1_000
  @default_timeout_seconds 10
  @min_timeout_seconds 1
  @max_timeout_seconds 30
  @default_max_repetitions 25
  @default_device_limit 25
  @max_device_limit 50

  @raw_secret_keys ~w(community auth_password priv_password v3_auth)
  @snmp_community_oids ["1.3.6.1.6.3.18.1.4.0", ".1.3.6.1.6.3.18.1.4.0"]
  @oid_pattern ~r/\A\.?[0-9]+(?:\.[0-9]+)*\z/

  @doc "Permission key required to run or inspect on-demand SNMP walks."
  @spec run_permission() :: String.t()
  def run_permission, do: @run_permission

  @doc "Agent command type dispatched for on-demand SNMP walks."
  @spec command_type() :: String.t()
  def command_type, do: @command_type

  @doc """
  Authorizes, resolves CNPG SNMP credentials, and dispatches an `snmp.walk`
  command to the device's managing agent.
  """
  @spec start_walk(term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def start_walk(scope, params, opts \\ []) when is_map(params) do
    with :ok <- authorize(scope),
         :ok <- reject_raw_credentials(params),
         {:ok, device_uid} <- validate_device_uid(params["device_uid"]),
         {:ok, root_oid} <- validate_oid(params["oid"] || params["root_oid"]),
         {:ok, max_varbinds} <-
           parse_clamped_int(
             params["max_varbinds"],
             @default_max_varbinds,
             @min_max_varbinds,
             @max_max_varbinds,
             :invalid_max_varbinds
           ),
         {:ok, timeout_seconds} <-
           parse_clamped_int(
             params["timeout_seconds"],
             @default_timeout_seconds,
             @min_timeout_seconds,
             @max_timeout_seconds,
             :invalid_timeout_seconds
           ),
         {:ok, device} <- load_device(scope, device_uid, opts),
         {:ok, target_ip} <- validate_device_ip(device),
         {:ok, agent_id} <- resolve_agent_id(device),
         {:ok, resolution} <- resolve_credentials(device, agent_id, opts),
         {:ok, credential_payload, version} <- build_credential_payload(resolution.credential) do
      port = resolve_port(resolution.profile)

      audit_payload = %{
        "device_uid" => device.uid,
        "target_ip" => target_ip,
        "port" => port,
        "version" => version,
        "root_oid" => root_oid,
        "max_varbinds" => max_varbinds,
        "timeout_seconds" => timeout_seconds,
        "max_repetitions" => @default_max_repetitions,
        "credential_source" => to_string(resolution.source),
        "profile_name" => resolution.profile && Map.get(resolution.profile, :name)
      }

      transmit_payload = Map.merge(audit_payload, credential_payload)
      context = %{"device_uid" => device.uid, "root_oid" => root_oid, "target_ip" => target_ip}
      command_bus = Keyword.get(opts, :command_bus, AgentCommandBus)

      dispatch_opts = [
        transmit_payload: transmit_payload,
        actor: scope_user(scope),
        ttl_seconds: timeout_seconds + 15,
        required_partition: device.partition,
        context: context
      ]

      case command_bus.dispatch(agent_id, @command_type, audit_payload, dispatch_opts) do
        {:ok, command_id} ->
          {:ok,
           %{
             command_id: to_string(command_id),
             status: "queued",
             device_uid: device.uid,
             target_ip: target_ip,
             agent_id: agent_id,
             root_oid: root_oid,
             version: version,
             max_varbinds: max_varbinds,
             timeout_seconds: timeout_seconds,
             credential_source: to_string(resolution.source)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Reads an `snmp.walk` command result and translates returned varbinds through
  the active MIB catalog with secret redaction enforced.
  """
  @spec get_walk(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_walk(scope, command_id, opts \\ []) do
    with :ok <- authorize(scope),
         {:ok, uuid} <- validate_command_id(command_id),
         {:ok, command} <- load_command(scope, uuid, opts),
         true <- command.command_type == @command_type do
      lookup_fn = Keyword.get(opts, :lookup, &MibCatalogLoader.lookup_oid/1)
      result = command.result_payload || %{}
      payload = command.payload || %{}
      context = command.context || %{}
      raw_varbinds = List.wrap(Map.get(result, "varbinds") || Map.get(result, :varbinds))
      varbinds = translate_varbinds(raw_varbinds, lookup_fn)

      error =
        command.failure_reason ||
          case command.status do
            status when status in [:failed, :expired, :offline, :canceled] ->
              command.message || Atom.to_string(status)

            _ ->
              nil
          end

      {:ok,
       %{
         command_id: to_string(command.id),
         status: Atom.to_string(command.status),
         device_uid: context["device_uid"] || payload["device_uid"],
         target_ip: result["target_ip"] || payload["target_ip"] || context["target_ip"],
         root_oid: result["root_oid"] || payload["root_oid"] || context["root_oid"],
         version: result["version"] || payload["version"],
         duration_ms: result["duration_ms"],
         truncated: result["truncated"] == true,
         varbind_count: result["varbind_count"] || length(varbinds),
         error: error,
         varbinds: varbinds
       }}

      # --- Authorization & validation --------------------------------------------
    else
      false -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  Searches managed devices that have an IP address and annotates each with its
  metadata-only SNMP credential status (no secret decryption or audit spam).
  """
  @spec list_walkable_devices(term(), String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_walkable_devices(scope, query \\ "", opts \\ []) do
    with :ok <- authorize(scope) do
      trimmed = query |> to_string() |> String.trim()
      limit = opts |> Keyword.get(:limit, @default_device_limit) |> clamp_limit()
      lister = Keyword.get(opts, :device_lister, &default_list_devices/3)
      describer = Keyword.get(opts, :credential_describer, &default_describe_credentials/1)

      with {:ok, devices} <- lister.(scope, trimmed, limit) do
        entries =
          Enum.map(devices, fn device ->
            desc = describer.(device.uid)
            profile_name = desc.profile && Map.get(desc.profile, :name)

            %{
              uid: device.uid,
              hostname: device.hostname || device.name || device.uid,
              ip: device.ip,
              partition: device.partition || "default",
              agent_id: device.agent_id || device.availability_source_agent_id,
              credential_configured?: desc.credential_configured? == true,
              snmp_version: desc.version && Atom.to_string(desc.version),
              credential_source: to_string(desc.source || :none),
              profile_name: profile_name
            }
          end)

        {:ok, entries}
      end
    end
  end

  defp authorize(scope) do
    actor = extract_actor(scope)

    cond do
      is_nil(actor) -> {:error, :unauthorized}
      Map.get(actor, :role) == :system -> :ok
      RBAC.has_permission?(actor, @run_permission) -> :ok
      true -> {:error, :forbidden}
    end
  end

  defp extract_actor(%{user: user}) when not is_nil(user), do: user
  defp extract_actor(%{} = actor) when is_map_key(actor, :role), do: actor
  defp extract_actor(_), do: nil

  defp scope_user(scope), do: extract_actor(scope)

  defp reject_raw_credentials(params) do
    present? =
      Enum.any?(@raw_secret_keys, fn key ->
        Map.has_key?(params, key) and not is_nil(params[key]) and params[key] != ""
      end)

    if present?, do: {:error, :raw_credentials_not_allowed}, else: :ok
  end

  # --- Device & credential loading -------------------------------------------

  defp validate_device_uid(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :missing_device_uid}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_device_uid(_), do: {:error, :missing_device_uid}

  @doc "Validates and normalizes a dotted-decimal numeric OID (without leading dot)."
  @spec validate_oid(term()) :: {:ok, String.t()} | {:error, :invalid_oid}
  def validate_oid(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and Regex.match?(@oid_pattern, trimmed) do
      {:ok, String.trim_leading(trimmed, ".")}
    else
      {:error, :invalid_oid}
    end
  end

  def validate_oid(_), do: {:error, :invalid_oid}

  defp validate_command_id(value) when is_binary(value) do
    case Ecto.UUID.cast(String.trim(value)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_command_id}
    end
  end

  defp validate_command_id(_), do: {:error, :invalid_command_id}

  defp parse_clamped_int(value, default, _min, _max, _err) when value in [nil, ""],
    do: {:ok, default}

  defp parse_clamped_int(value, _default, min_val, max_val, _err) when is_integer(value) do
    {:ok, value |> max(min_val) |> min(max_val)}
  end

  defp parse_clamped_int(value, default, min_val, max_val, err) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parse_clamped_int(parsed, default, min_val, max_val, err)
      _ -> {:error, err}
    end
  end

  defp parse_clamped_int(_value, _default, _min, _max, err), do: {:error, err}

  defp clamp_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_device_limit)
  defp clamp_limit(_), do: @default_device_limit

  defp load_device(scope, device_uid, opts) do
    loader = Keyword.get(opts, :device_loader, &default_load_device/2)

    case loader.(scope, device_uid) do
      {:ok, %{} = device} -> {:ok, device}
      {:ok, nil} -> {:error, :device_not_found}
      {:error, _} = err -> err
    end
  end

  defp default_load_device(scope, device_uid) do
    case Device.get_by_uid(device_uid, false, scope: scope) do
      {:ok, device} -> {:ok, device}
      {:error, %NotFound{}} -> {:error, :device_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_device_ip(%{ip: ip}) when is_binary(ip) do
    case String.trim(ip) do
      "" -> {:error, :missing_device_ip}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_device_ip(_), do: {:error, :missing_device_ip}

  defp resolve_agent_id(device) do
    candidate = Map.get(device, :agent_id) || Map.get(device, :availability_source_agent_id)

    case candidate do
      id when is_binary(id) ->
        case String.trim(id) do
          "" -> {:error, :no_agent_for_device}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :no_agent_for_device}
    end
  end

  defp resolve_credentials(device, agent_id, opts) do
    resolver = Keyword.get(opts, :credential_resolver, &default_resolve_credentials/2)

    case resolver.(device, agent_id) do
      {:ok, %{credential: nil}} -> {:error, :no_snmp_credentials}
      {:ok, %{credential: %{} = _cred} = res} -> {:ok, res}
      {:error, _} = err -> err
    end
  end

  defp default_resolve_credentials(device, agent_id) do
    CredentialResolver.resolve_for_device(
      device.uid,
      SystemActor.system(:snmp_walk),
      agent_id: agent_id,
      partition: device.partition
    )
  end

  defp build_credential_payload(%{version: :v3} = cred) do
    username = cred[:username] |> to_string() |> String.trim()
    level = ProtocolFormatter.security_level(cred[:security_level])

    cond do
      username == "" ->
        {:error, :incomplete_snmpv3_credentials}

      is_nil(level) ->
        {:error, :incomplete_snmpv3_credentials}

      level == "authNoPriv" and blank?(cred[:auth_password]) ->
        {:error, :incomplete_snmpv3_credentials}

      level == "authPriv" and (blank?(cred[:auth_password]) or blank?(cred[:priv_password])) ->
        {:error, :incomplete_snmpv3_credentials}

      true ->
        v3_auth =
          %{
            "username" => username,
            "security_level" => level
          }

          # --- Varbind translation ---------------------------------------------------

          |> maybe_put("auth_protocol", ProtocolFormatter.auth_protocol(cred[:auth_protocol]))
          |> maybe_put("auth_password", cred[:auth_password])
          |> maybe_put("priv_protocol", ProtocolFormatter.priv_protocol(cred[:priv_protocol]))
          |> maybe_put("priv_password", cred[:priv_password])

        {:ok, %{"v3_auth" => v3_auth}, "v3"}
    end
  end

  defp build_credential_payload(%{version: version} = cred) when version in [:v1, :v2c] do
    community = cred[:community]

    if is_binary(community) and String.trim(community) != "" do
      {:ok, %{"community" => community}, ProtocolFormatter.version(version)}
    else
      {:error, :no_snmp_credentials}
    end
  end

  defp build_credential_payload(_), do: {:error, :no_snmp_credentials}

  defp resolve_port(%{port: port}) when is_integer(port) and port > 0 and port <= 65_535, do: port
  defp resolve_port(_), do: @default_port

  defp load_command(scope, uuid, opts) do
    loader = Keyword.get(opts, :command_loader, &default_load_command/2)

    case loader.(scope, uuid) do
      {:ok, %{} = cmd} -> {:ok, cmd}
      {:ok, nil} -> {:error, :not_found}
      {:error, %NotFound{}} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  defp default_load_command(scope, uuid) do
    AgentCommand.get_by_id(uuid, scope: scope)
  end

  defp default_list_devices(scope, query, limit) do
    base =
      Device
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.filter(is_nil(deleted_at) and not is_nil(ip) and ip != "")
      |> Ash.Query.sort(hostname: :asc, ip: :asc)
      |> Ash.Query.limit(limit)

    filtered =
      if query == "" do
        base
      else
        pattern = "%#{query}%"

        Ash.Query.filter(
          base,
          ilike(hostname, ^pattern) or ilike(ip, ^pattern) or ilike(uid, ^pattern)
        )
      end

    filtered |> Ash.read(scope: scope) |> Page.unwrap()
  end

  defp default_describe_credentials(device_uid) do
    case CredentialResolver.describe_for_device(device_uid, SystemActor.system(:snmp_walk)) do
      {:ok, desc} -> desc
      _ -> %{source: :none, profile: nil, version: nil, credential_configured?: false}
    end
  end

  defp translate_varbinds(varbinds, lookup_fn) do
    Enum.map(varbinds, fn vb -> translate_single_varbind(vb, lookup_fn) end)
  end

  defp translate_single_varbind(vb, lookup_fn) do
    raw_oid = (vb["oid"] || vb[:oid] || "") |> to_string() |> String.trim()
    oid = String.trim_leading(raw_oid, ".")
    type = to_string(vb["type"] || vb[:type] || "")
    raw_value = vb["value"] || vb[:value]
    community? = raw_oid in @snmp_community_oids or oid in @snmp_community_oids

    entry = safe_lookup(lookup_fn, oid)
    instance = extract_instance(entry)

    {safe_raw, display} =
      if community? do
        {SecretRedaction.redacted(), SecretRedaction.redacted()}
      else
        {to_string_value(raw_value), MibTranslator.display_value(raw_value, entry)}
      end

    %{
      oid: oid,
      module: entry && Map.get(entry, :module),
      name: entry && Map.get(entry, :name),
      instance: instance,
      type: type,
      raw_value: safe_raw,
      display_value: display,
      units: entry && Map.get(entry, :units),
      resolved: not is_nil(entry)
    }
  end

  defp safe_lookup(_lookup_fn, ""), do: nil

  defp safe_lookup(lookup_fn, oid) do
    case lookup_fn.(oid) do
      {:ok, %{} = entry} -> entry
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp extract_instance(%{instance: arcs}) when is_list(arcs) and arcs != [],
    do: Enum.join(arcs, ".")

  defp extract_instance(_), do: nil

  defp to_string_value(nil), do: ""
  defp to_string_value(value) when is_binary(value), do: value
  defp to_string_value(value), do: to_string(value)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp blank?(nil), do: true
  defp blank?(v) when is_binary(v), do: String.trim(v) == ""
  defp blank?(_), do: false
end
