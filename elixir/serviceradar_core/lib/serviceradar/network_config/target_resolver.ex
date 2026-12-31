defmodule ServiceRadar.NetworkConfig.TargetResolver do
  @moduledoc """
  Resolves NCM target devices from inventory (`ServiceRadar.Inventory.Device`)
  or SRQL target queries (`ServiceRadar.Plugins.SRQLInputResolver`) and resolves
  the assigned, enabled, approved `ncm` native add-on instance
  (`ServiceRadar.Plugins.AddonAssignment`) for dispatch and origin attestation.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.SRQLInputResolver

  require Ash.Query

  @addon_id "ncm"

  @doc "Resolve a single device by canonical UID from inventory."
  @spec resolve_device(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def resolve_device(device_uid, overrides \\ %{}, opts \\ [])
      when is_binary(device_uid) and is_map(overrides) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_target_resolver))
    device_loader = Keyword.get(opts, :device_loader, &load_device/2)

    with {:ok, device} <- device_loader.(device_uid, actor) do
      host =
        non_blank(Map.get(overrides, :host) || Map.get(overrides, "host")) ||
          non_blank(device_field(device, :ip)) ||
          non_blank(device_field(device, :hostname))

      vendor_syntax =
        non_blank(Map.get(overrides, :vendor_syntax) || Map.get(overrides, "vendor_syntax")) ||
          non_blank(get_in(device_field(device, :metadata) || %{}, ["ncm_vendor_syntax"])) ||
          non_blank(get_in(device_field(device, :metadata) || %{}, ["vendor_syntax"]))

      cond do
        is_nil(host) ->
          {:error, {:missing_device_host, device_uid}}

        not ChasmCompiler.supported_vendor?(vendor_syntax) ->
          {:error, {:unsupported_vendor_syntax, vendor_syntax}}

        true ->
          {:ok,
           %{
             device_uid: device_uid,
             host: host,
             vendor_syntax: String.downcase(String.trim(vendor_syntax)),
             agent_id:
               non_blank(Map.get(overrides, :agent_id) || Map.get(overrides, "agent_id")) ||
                 non_blank(device_field(device, :agent_id)),
             gateway_id: non_blank(device_field(device, :gateway_id)),
             partition: non_blank(device_field(device, :partition))
           }}
      end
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
        rows
        |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
          uid = non_blank(row["uid"] || row["device_uid"] || row[:uid] || row[:device_uid])
          host = non_blank(row["ip"] || row["hostname"] || row[:ip] || row[:hostname])

          vendor =
            non_blank(get_in(row["metadata"] || %{}, ["ncm_vendor_syntax"])) ||
              non_blank(row["vendor_syntax"] || row[:vendor_syntax]) ||
              non_blank(default_vendor_syntax)

          cond do
            is_nil(uid) or is_nil(host) ->
              {:cont, {:ok, acc}}

            not ChasmCompiler.supported_vendor?(vendor) ->
              {:halt, {:error, {:unsupported_vendor_syntax, vendor}}}

            true ->
              target = %{
                device_uid: uid,
                host: host,
                vendor_syntax: String.downcase(String.trim(vendor)),
                agent_id: non_blank(row["agent_id"] || row[:agent_id]),
                gateway_id: non_blank(row["gateway_id"] || row[:gateway_id]),
                partition: non_blank(row["partition"] || row[:partition])
              }

              {:cont, {:ok, [target | acc]}}
          end
        end)

      case targets do
        {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq_by(& &1.device_uid)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Resolve the enabled, approved `ncm` `AddonAssignment` for a target device or
  explicit `{agent_id, addon_instance}`. Fails closed when no assignment exists.
  """
  @spec resolve_addon_assignment(map(), keyword()) ::
          {:ok,
           %{
             agent_id: String.t(),
             addon_instance: String.t(),
             envelope_key_b64: String.t() | nil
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
        with {:ok, assignments} <- load_ncm_assignments(preferred_agent, actor) do
          match =
            Enum.find(assignments, fn a ->
              approved_ncm?(a) and
                (is_nil(preferred_agent) or a.agent_uid == preferred_agent) and
                (is_nil(preferred_instance) or to_string(a.id) == preferred_instance)
            end)

          case match do
            %AddonAssignment{} = assignment ->
              {:ok,
               %{
                 agent_id: assignment.agent_uid,
                 addon_instance: to_string(assignment.id),
                 envelope_key_b64:
                   non_blank(get_in(assignment.params || %{}, ["envelope_key_b64"]))
               }}

            nil ->
              {:error, :no_ncm_addon_assignment}
          end
        end
    end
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
      {:error, %Ash.Error.Unknown{}} = err -> err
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

  defp load_ncm_assignments(nil, actor) do
    AddonAssignment
    |> Ash.Query.filter(enabled == true and addon_id == ^@addon_id)
    |> Ash.Query.load([:addon_package])
    |> Ash.read(actor: actor)
  end

  defp load_ncm_assignments(agent_uid, actor) do
    AddonAssignment
    |> Ash.Query.for_read(:by_agent, %{agent_uid: agent_uid}, actor: actor)
    |> Ash.Query.filter(enabled == true and addon_id == ^@addon_id)
    |> Ash.Query.load([:addon_package])
    |> Ash.read()
  end

  defp approved_ncm?(%AddonAssignment{
         enabled: true,
         addon_package: %{addon_id: @addon_id, status: :approved}
       }),
       do: true

  defp approved_ncm?(_), do: false

  defp device_field(device, key) when is_struct(device), do: Map.get(device, key)

  defp device_field(device, key) when is_map(device),
    do: Map.get(device, key) || Map.get(device, Atom.to_string(key))

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil
end
