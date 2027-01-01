defmodule ServiceRadar.NetworkConfig.TargetResolver do
  @moduledoc """
  Resolves NCM target devices from inventory (`ServiceRadar.Inventory.Device`)
  or SRQL target queries (`ServiceRadar.Plugins.SRQLInputResolver`) and resolves
  the assigned, enabled, approved `ncm` native add-on instance
  (`ServiceRadar.Plugins.AddonAssignment`) for dispatch and origin attestation.
  """

  alias Ash.Error.Unknown
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.EnvelopeKey
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.SRQLInputResolver

  require Ash.Query

  @addon_id "ncm"

  @doc "Resolve a single device strictly from canonical inventory fields."
  @spec resolve_device(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def resolve_device(device_uid, opts \\ []) when is_binary(device_uid) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_target_resolver))
    device_loader = Keyword.get(opts, :device_loader, &load_device/2)

    with {:ok, device} <- device_loader.(device_uid, actor) do
      normalize_inventory_row(device, nil, device_uid)
    end
  end

  @doc "Resolve an SRQL `in:devices ...` query into deduplicated NCM target maps."
  @spec resolve_target_query(String.t(), String.t() | nil, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def resolve_target_query(target_query, default_vendor_syntax, opts \\ [])
      when is_binary(target_query) do
    resolver = Keyword.get(opts, :srql_resolver, SRQLInputResolver)

    with {:ok, [%{rows: rows}]} <-
           resolver.resolve([%{name: "targets", entity: "devices", query: target_query}], opts) do
      targets =
        Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
          case normalize_inventory_row(row, default_vendor_syntax, nil) do
            {:ok, target} -> {:cont, {:ok, [target | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      case targets do
        {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq_by(& &1.device_uid)}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Normalize one device struct or SRQL row into canonical NCM target attributes."
  @spec normalize_inventory_row(map(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def normalize_inventory_row(row, default_vendor_syntax \\ nil, fallback_uid \\ nil)
      when is_map(row) do
    metadata =
      case device_field(row, :metadata) do
        m when is_map(m) -> m
        _ -> %{}
      end

    uid =
      non_blank(device_field(row, :uid)) ||
        non_blank(device_field(row, :device_uid)) ||
        non_blank(fallback_uid)

    host =
      non_blank(device_field(row, :ip)) ||
        non_blank(device_field(row, :hostname))

    vendor_syntax =
      non_blank(Map.get(metadata, "ncm_vendor_syntax") || Map.get(metadata, :ncm_vendor_syntax)) ||
        non_blank(Map.get(metadata, "vendor_syntax") || Map.get(metadata, :vendor_syntax)) ||
        non_blank(device_field(row, :vendor_syntax)) ||
        non_blank(default_vendor_syntax)

    pool_id =
      non_blank(device_field(row, :pool_id)) ||
        non_blank(Map.get(metadata, "pool_id") || Map.get(metadata, :pool_id))

    cond do
      is_nil(uid) ->
        {:error, :invalid_target}

      is_nil(host) ->
        {:error, {:missing_device_host, uid}}

      not ChasmCompiler.supported_vendor?(vendor_syntax) ->
        {:error, {:unsupported_vendor_syntax, vendor_syntax}}

      true ->
        {:ok,
         %{
           device_uid: uid,
           host: host,
           vendor_syntax: String.downcase(String.trim(vendor_syntax)),
           agent_id: non_blank(device_field(row, :agent_id)),
           gateway_id: non_blank(device_field(row, :gateway_id)),
           partition: non_blank(device_field(row, :partition)),
           pool_id: pool_id
         }}
    end
  end

  @doc """
  Resolve the enabled, approved `ncm` `AddonAssignment` for a target device's
  authorized agent or explicit `{agent_id, addon_instance}`. Fails closed when
  neither an agent nor an instance is authorized or no matching assignment exists.
  """
  @spec resolve_addon_assignment(map(), keyword()) ::
          {:ok,
           %{
             agent_id: String.t(),
             addon_instance: String.t(),
             envelope_key_b64: String.t()
           }}
          | {:error, term()}
  def resolve_addon_assignment(ctx, opts \\ []) when is_map(ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_target_resolver))
    preferred_agent = non_blank(Map.get(ctx, :agent_id))
    preferred_instance = non_blank(Map.get(ctx, :addon_instance))

    case Keyword.get(opts, :assignment_resolver) do
      fun when is_function(fun, 1) ->
        fun.(ctx)

      nil ->
        resolve_authorized_assignment(preferred_agent, preferred_instance, actor)
    end
  end

  defp resolve_authorized_assignment(nil, nil, _actor), do: {:error, :missing_target_agent}

  defp resolve_authorized_assignment(preferred_agent, preferred_instance, actor)
       when is_binary(preferred_instance) do
    with {:ok, uuid} <- Ecto.UUID.cast(preferred_instance),
         {:ok, %AddonAssignment{} = assignment} <-
           Ash.get(AddonAssignment, uuid, actor: actor, load: [:addon_package]),
         true <- approved_ncm?(assignment),
         true <- is_nil(preferred_agent) or assignment.agent_uid == preferred_agent do
      {:ok, assignment_payload(assignment)}
    else
      {:error, %Unknown{}} = err -> err
      _ -> {:error, :no_ncm_addon_assignment}
    end
  end

  defp resolve_authorized_assignment(preferred_agent, nil, actor)
       when is_binary(preferred_agent) do
    with {:ok, assignments} <- load_ncm_assignments(preferred_agent, actor) do
      case Enum.find(assignments, &approved_ncm?/1) do
        %AddonAssignment{} = assignment -> {:ok, assignment_payload(assignment)}
        nil -> {:error, :no_ncm_addon_assignment}
      end
    end
  end

  defp assignment_payload(%AddonAssignment{} = assignment) do
    instance_id = to_string(assignment.id)

    envelope_key_b64 =
      non_blank(get_in(assignment.params || %{}, ["envelope_key_b64"])) ||
        EnvelopeKey.current_key_b64(assignment.agent_uid, instance_id)

    %{
      agent_id: assignment.agent_uid,
      addon_instance: instance_id,
      envelope_key_b64: envelope_key_b64
    }
  end

  @doc "Verify that `{agent_id, addon_instance}` belongs to an enabled, approved `ncm` assignment."
  @spec verify_attested_assignment(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def verify_attested_assignment(agent_id, addon_instance, opts \\ [])
      when is_binary(agent_id) and is_binary(addon_instance) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_relay_consumer))

    with {:ok, uuid} <- Ecto.UUID.cast(addon_instance),
         {:ok, %AddonAssignment{enabled: true, agent_uid: ^agent_id} = assignment} <-
           Ash.get(AddonAssignment, uuid, actor: actor, load: [:addon_package]),
         true <- approved_ncm?(assignment) do
      :ok
    else
      {:error, %Unknown{}} = err -> err
      _ -> {:error, :unassigned_addon_origin}
    end
  end

  defp load_device(device_uid, actor) do
    Device
    |> Ash.Query.filter(uid == ^device_uid)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> {:error, {:device_not_found, device_uid}}
      {:ok, device} -> {:ok, device}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_ncm_assignments(agent_uid, actor) when is_binary(agent_uid) do
    AddonAssignment
    |> Ash.Query.for_read(:by_agent, %{agent_uid: agent_uid}, actor: actor)
    |> Ash.Query.filter(enabled == true and addon_id == ^@addon_id)
    |> Ash.Query.load([:addon_package])
    |> Ash.read()
  end

  defp approved_ncm?(%AddonAssignment{
         enabled: true,
         addon_package: %{addon_id: @addon_id, status: :approved}
       }), do: true

  defp approved_ncm?(_), do: false

  defp device_field(device, key) when is_struct(device), do: Map.get(device, key)

  defp device_field(device, key) when is_map(device) do
    case Map.fetch(device, key) do
      {:ok, val} -> val
      :error -> Map.get(device, Atom.to_string(key))
    end
  end

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil
end
