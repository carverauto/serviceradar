defmodule ServiceRadar.Inventory.Changes.SyncSnmpInterfaceConfig do
  @moduledoc """
  Sync SNMP target/OID configs from interface settings selections.

  Every SNMP save gives each selected metric the OID its catalog names now. It adds a
  missing OID and moves a metric to a new one, such as its 64-bit counter, keeping the
  tuning. Only a changed selection removes the OIDs of deselected metrics. An OID that
  a counter not named for this interface already polls rejects the save, and so does a
  target that keeps conflicting definitions of one OID. A selection
  never owns a target: an existing one keeps its name, port and credentials and stays
  when its last OID is removed, since nothing records whether an operator configured it.
  A generated one names no credential, so the compiler resolves it.

  A caller that passes `metric_source` in the context has its save rejected when the
  interface is gone, has since moved to another collection source, or has lost the
  catalog that a changed, non-empty SNMP selection depends on.

  A save that changes an enabled selection or passes `metric_source` is checked and
  synced against one read of the interface, whatever discovery writes during the save.
  A changed selection is rejected before any OID is removed when none of its counters
  can be resolved or is already polled for this interface on its own target.

  A device without a profile, credential or host keeps its selection, and saving that
  selection again starts polling once they exist. Any other failure rejects the save.

  A batch passes `skip_snmp_config_invalidation` and requests one refresh itself. Its
  target and OID writes then send no refresh of their own, and the saved record names
  the written profile in its `snmp_config_profile_id` metadata so the batch can reach
  that profile's pollers even when the device's hosts no longer match the target.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  require Ash.Query
  require Logger

  @unconfigured [
    :interface_not_found,
    :no_default_profile,
    :missing_target_host,
    :missing_snmp_credentials
  ]

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> check_shown_source()
    |> Ash.Changeset.after_action(fn changeset, %InterfaceSettings{} = settings ->
      if InterfaceMetrics.selection_supplied?(changeset),
        do: sync(settings, changeset.context),
        else: {:ok, settings}
    end)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp check_shown_source(%{context: %{metric_source: expected}} = changeset),
    do: Ash.Changeset.before_action(changeset, &check_metric_source(&1, expected))

  defp check_shown_source(changeset), do: changeset

  defp check_metric_source(changeset, expected) do
    key = %{
      device_id: Ash.Changeset.get_attribute(changeset, :device_id),
      interface_uid: Ash.Changeset.get_attribute(changeset, :interface_uid)
    }

    with {:ok, interface} <-
           synced_interface(changeset.context, key,
             actor: SystemActor.system(:snmp_interface_config_sync)
           ),
         ^expected <- if(InterfaceMetrics.sysmon?(interface), do: :sysmon, else: :snmp),
         false <- catalog_lost?(changeset, interface) do
      Ash.Changeset.set_context(changeset, %{checked_interface: interface})
    else
      _ ->
        Ash.Changeset.add_error(changeset,
          field: :metrics_selected,
          message: "The metrics of this interface changed. Reload the page and try again."
        )
    end
  end

  defp catalog_lost?(changeset, interface) do
    changeset.context[:snmp_selection_changed?] == true and
      Ash.Changeset.get_attribute(changeset, :metrics_selected) != [] and
      InterfaceMetrics.catalog(interface.available_metrics) == []
  end

  defp skip_snmp_invalidation?(context) when is_map(context) do
    context[:skip_snmp_config_invalidation] == true or
      get_in(context, [:private, :skip_snmp_config_invalidation]) == true or
      get_in(context, [:shared, :skip_snmp_config_invalidation]) == true
  end

  defp skip_snmp_invalidation?(_context), do: false

  defp sync(%InterfaceSettings{} = settings, context) do
    skip_invalidation? = skip_snmp_invalidation?(context)
    nested = if skip_invalidation?, do: %{skip_snmp_config_invalidation: true}, else: %{}
    opts = [actor: SystemActor.system(:snmp_interface_config_sync), context: nested]

    with {:ok, interface} <- synced_interface(context, settings, opts),
         false <- InterfaceMetrics.sysmon?(interface) or agent_selection?(settings),
         desired = desired_oids(settings, interface),
         {:ok, profile_id} <- reconcile(context, settings, interface, desired, opts) do
      if !skip_invalidation?, do: ConfigServer.invalidate(:snmp, {:device, settings.device_id})
      {:ok, Ash.Resource.put_metadata(settings, :snmp_config_profile_id, profile_id)}
    else
      true ->
        # Chart choices for host counters must never create or prune SNMP targets.
        {:ok, settings}

      :unchanged ->
        {:ok, settings}

      {:error, reason} ->
        Logger.warning(
          "SNMP interface config sync failed for #{settings.device_id}/#{settings.interface_uid}: #{inspect(reason)}"
        )

        if reason in @unconfigured, do: {:ok, settings}, else: {:error, reason}
    end
  rescue
    error ->
      Logger.warning("SNMP interface config sync failed: #{inspect(error)}")
      {:error, error}
  end

  defp synced_interface(%{checked_interface: interface}, _settings, _opts), do: {:ok, interface}
  defp synced_interface(_context, settings, opts), do: load_interface(settings, opts)

  defp reconcile(%{snmp_selection_changed?: true}, settings, interface, desired, opts) do
    with :ok <- check_pollable(settings, interface, desired, opts),
         do: sync_polling(settings, interface, desired, opts)
  end

  defp reconcile(_context, settings, interface, desired, opts) do
    if Enum.empty?(selected_oid_names(settings)),
      do: :unchanged,
      else: reconcile_selected(settings, interface, desired, opts)
  end

  defp check_pollable(%{metrics_enabled: true} = settings, interface, desired, opts) do
    names = Enum.map(settings.metrics_selected, &metric_oid_name(&1, settings.interface_uid))

    if Enum.any?(desired, &(&1.name in names)) do
      :ok
    else
      with {:ok, profile} <- load_polling_profile(settings, opts),
           {:ok, host} <- resolve_target_host(interface, settings, opts),
           {:ok, target} <- find_target(profile.id, host, opts),
           {:ok, existing} <- load_target_oids(target.id, opts),
           true <- Enum.any?(existing, &(&1.name in names)) do
        :ok
      else
        {:error, reason} when reason != :not_found and reason not in @unconfigured ->
          {:error, reason}

        _ ->
          {:error, unresolved_selection()}
      end
    end
  end

  defp check_pollable(_settings, _interface, _desired, _opts), do: :ok

  defp reconcile_selected(settings, interface, desired, opts) do
    with {:ok, profile} <- load_polling_profile(settings, opts),
         {:ok, host} <- resolve_target_host(interface, settings, opts),
         {:ok, target} <- find_target(profile.id, host, opts),
         {:ok, existing} <- load_target_oids(target.id, opts) do
      case oid_changes(settings, target, existing, desired, []) do
        {:ok, []} ->
          :unchanged

        {:ok, changes} ->
          with :ok <- each_ok(changes, &write_oid(&1, target, opts)),
               do: {:ok, target.snmp_profile_id}

        error ->
          error
      end
    else
      {:error, :not_found} when desired == [] -> :unchanged
      {:error, :not_found} -> sync_polling(settings, interface, desired, opts)
      error -> error
    end
  end

  defp agent_selection?(%{metrics_selected: [_ | _] = names}),
    do: Enum.all?(names, &InterfaceMetrics.agent_counter?/1)

  defp agent_selection?(_settings), do: false

  defp sync_polling(settings, interface, [], opts), do: cleanup_target(settings, interface, opts)

  defp sync_polling(settings, interface, desired, opts) do
    with {:ok, profile} <- load_polling_profile(settings, opts),
         {:ok, host} <- resolve_target_host(interface, settings, opts),
         {:ok, target} <- get_or_create_target(settings, interface, profile, host, opts) do
      sync_target(settings, target, desired, opts)
    end
  end

  @doc false
  def load_interface(settings, opts) do
    query =
      Interface
      |> Ash.Query.for_read(:by_device_and_uid, %{
        device_id: settings.device_id,
        interface_uid: settings.interface_uid
      })
      |> Ash.Query.sort(timestamp: :desc)
      |> Ash.Query.limit(1)

    case Ash.read_one(query, opts) do
      {:ok, nil} -> {:error, :interface_not_found}
      {:ok, interface} -> {:ok, interface}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_polling_profile(settings, opts) do
    case CredentialResolver.describe_for_device(settings.device_id, opts[:actor]) do
      {:ok, %{profile: %SNMPProfile{} = profile}} -> {:ok, profile}
      {:ok, _description} -> {:error, :no_default_profile}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_or_create_target(settings, interface, profile, host, opts) do
    case find_target(profile.id, host, opts) do
      {:error, :not_found} -> create_target(settings, interface, profile, host, opts)
      result -> result
    end
  end

  defp cleanup_target(settings, interface, opts) do
    with {:ok, profile} <- load_polling_profile(settings, opts),
         {:ok, host} <- resolve_target_host(interface, settings, opts),
         {:ok, target} <- find_target(profile.id, host, opts) do
      sync_target(settings, target, [], opts)
    else
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_target(settings, target, desired, opts) do
    with :ok <- sync_target_oids(settings, target, desired, opts),
         do: {:ok, target.snmp_profile_id}
  end

  defp resolve_target_host(%{device_ip: ip}, _settings, _opts) when ip not in [nil, ""],
    do: {:ok, ip}

  defp resolve_target_host(_interface, settings, opts) do
    case Device.get_by_uid(settings.device_id, false, [not_found_error?: false] ++ opts) do
      {:ok, nil} -> {:error, :missing_target_host}
      {:ok, device} -> device_host(device.ip || device.hostname || device.name)
      {:error, reason} -> {:error, reason}
    end
  end

  defp device_host(host) when host in [nil, ""], do: {:error, :missing_target_host}
  defp device_host(host), do: {:ok, host}

  defp find_target(profile_id, host, opts) do
    query =
      SNMPTarget
      |> Ash.Query.filter(snmp_profile_id == ^profile_id and host == ^host)
      |> Ash.Query.load(:snmp_profile)

    case Ash.read_one(query, opts) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, target} -> {:ok, target}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_target(settings, interface, profile, host, opts) do
    case resolve_snmp_credential(settings, opts) do
      {:ok, nil} ->
        {:error, :missing_snmp_credentials}

      {:ok, _credential} ->
        attrs = %{
          name: interface_target_name(settings, interface, host),
          host: host,
          port: 161,
          snmp_profile_id: profile.id
        }

        SNMPTarget
        |> Ash.Changeset.for_create(:create, attrs, opts)
        |> Ash.create()

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_snmp_credential(settings, opts) do
    actor = Keyword.get(opts, :actor)

    case CredentialResolver.resolve_for_device(settings.device_id, actor) do
      {:ok, %{credential: nil}} ->
        Logger.debug("SNMP interface config sync: no credentials for #{settings.device_id}")
        {:ok, nil}

      {:ok, %{credential: credential}} ->
        {:ok, credential}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp interface_target_name(settings, interface, host) do
    base =
      host ||
        interface.device_ip ||
        settings.device_id ||
        interface.interface_uid ||
        "snmp_target"

    sanitized =
      base
      |> String.trim()
      |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")

    name = "snmp_" <> sanitized

    if String.length(name) > 128 do
      hash =
        :sha256
        |> :crypto.hash(base)
        |> Base.encode16(case: :lower)
        |> String.slice(0, 8)

      String.slice(name, 0, 119) <> "_" <> hash
    else
      name
    end
  end

  defp desired_oids(settings, interface) do
    metrics = normalize_metrics(interface.available_metrics)

    settings.metrics_selected
    |> normalize_selected(settings.metrics_enabled)
    |> Enum.map(&build_oid_config(&1, metrics, interface))
    |> Enum.reject(&is_nil/1)
  end

  defp sync_target_oids(settings, target, desired, opts) do
    # The async destroy notifier may run after the target itself is deleted.
    # Keep the known profile so those pollers receive the removal.
    opts = put_in(opts, [:context, :snmp_config_profile_id], target.snmp_profile_id)

    with {:ok, existing} <- load_target_oids(target.id, opts),
         deselected = deselected_oids(settings, existing),
         {:ok, changes} <- oid_changes(settings, target, existing, desired, deselected) do
      each_ok(changes, &write_oid(&1, target, opts))
    end
  end

  defp deselected_oids(settings, existing) do
    selected_names = selected_oid_names(settings)

    Enum.filter(
      existing,
      &(oid_for_interface?(&1, settings.interface_uid) and &1.name not in selected_names)
    )
  end

  defp selected_oid_names(settings) do
    settings.metrics_selected
    |> normalize_selected(settings.metrics_enabled)
    |> MapSet.new(&metric_oid_name(&1, settings.interface_uid))
  end

  defp oid_changes(settings, target, existing, desired, deselected) do
    desired_oids = MapSet.new(desired, & &1.oid)
    desired? = &(SNMPOIDConfig.canonical_oid(&1.oid) in desired_oids)
    {own, custom} = Enum.split_with(existing, &oid_for_interface?(&1, settings.interface_uid))

    changes = own_oid_changes(own, desired)
    updates = for {:update, oid, attrs} <- changes, do: {oid, attrs}
    replaced = Enum.map(updates, &elem(&1, 0)) ++ for({:destroy, oid} <- changes, do: oid)
    removed = deselected -- replaced
    updated = for {oid, attrs} <- updates, do: Map.merge(oid, attrs)
    retained = ((existing -- replaced) -- removed) ++ updated
    changes = Enum.map(removed, &{:destroy, &1}) ++ changes

    replaced_oids = MapSet.new(replaced, &SNMPOIDConfig.canonical_oid(&1.oid))

    sources =
      Enum.filter(
        existing -- Enum.reject(removed, desired?),
        &(SNMPOIDConfig.canonical_oid(&1.oid) in replaced_oids)
      )

    with false <- Enum.empty?(selected_oid_names(settings)),
         nil <- Enum.find(custom, desired?),
         {:ok, _oids} <- SNMPCompiler.compile_oids(sources),
         {:ok, _oids} <- SNMPCompiler.compile_oids(retained) do
      {:ok, changes}
    else
      true ->
        {:ok, changes}

      %SNMPOIDConfig{} = oid ->
        {:error,
         selection_error(
           "OID #{oid.oid} is already polled by the counter \"#{oid.name}\" on SNMP target " <>
             "\"#{target.name}\". Remove that counter, or leave this metric unselected."
         )}

      {:error, conflict} ->
        owner = "SNMP target \"#{target.name}\""
        {:error, selection_error(SNMPCompiler.ambiguous_oid_message(conflict, owner))}
    end
  end

  @doc false
  def unresolved_selection do
    selection_error(
      "None of the selected counters can be polled on this interface. Run interface discovery, then choose from the counters it lists."
    )
  end

  defp selection_error(message) do
    Ash.Error.Changes.InvalidAttribute.exception(field: :metrics_selected, message: message)
  end

  defp own_oid_changes(existing, desired) do
    wanted = MapSet.new(desired, &{&1.oid, &1.name})
    names = MapSet.new(desired, & &1.name)
    identity = &{SNMPOIDConfig.canonical_oid(&1.oid), &1.name}
    settled = Enum.filter(existing, &(identity.(&1) in wanted))
    settled_oids = MapSet.new(settled, &SNMPOIDConfig.canonical_oid(&1.oid))
    rows = Map.new(existing, &{SNMPOIDConfig.canonical_oid(&1.oid), &1})

    {present, absent} =
      desired
      |> Enum.reject(&(&1.oid in settled_oids))
      |> Enum.group_by(& &1.oid)
      |> Enum.split_with(fn {oid, _metrics} -> is_map_key(rows, oid) end)

    renames =
      Enum.map(present, fn {oid, [metric | _]} -> {:update, rows[oid], %{name: metric.name}} end)

    kept = settled ++ Enum.map(renames, &elem(&1, 1))
    superseded = Enum.filter(existing -- kept, &(&1.name in names))

    {moves, unused} =
      Enum.map_reduce(absent, superseded, fn {oid, [metric | _] = metrics}, rows ->
        case Enum.find(rows, fn row -> Enum.any?(metrics, &(&1.name == row.name)) end) do
          nil -> {{:create, metric}, rows}
          row -> {{:update, row, %{oid: oid}}, List.delete(rows, row)}
        end
      end)

    renames ++ moves ++ Enum.map(unused, &{:destroy, &1})
  end

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:error, reason} -> {:halt, {:error, reason}}
        _ok -> {:cont, :ok}
      end
    end)
  end

  defp normalize_selected(metrics, true) when is_list(metrics) do
    metrics
    |> Enum.map(&normalize_metric_name/1)
    |> expand_packet_metrics()
    |> Enum.uniq()
  end

  defp normalize_selected(_metrics, _enabled), do: []

  # Always include packet counters alongside byte counters so link PPS can be derived
  # without requiring manual per-interface metric selection in the UI.
  defp expand_packet_metrics(selected) when is_list(selected) do
    selected
    |> maybe_add_metric("ifInOctets", "ifInUcastPkts")
    |> maybe_add_metric("ifOutOctets", "ifOutUcastPkts")
    |> maybe_add_metric("ifHCInOctets", "ifHCInUcastPkts")
    |> maybe_add_metric("ifHCOutOctets", "ifHCOutUcastPkts")
  end

  defp maybe_add_metric(selected, source, target) do
    if source in selected and target not in selected do
      [target | selected]
    else
      selected
    end
  end

  defp normalize_metrics(metrics) do
    metrics
    |> InterfaceMetrics.catalog()
    |> Map.new(fn metric ->
      {normalize_metric_name(Map.get(metric, "name") || Map.get(metric, :name)), metric}
    end)
  end

  defp normalize_metric_name(metric) when is_atom(metric), do: Atom.to_string(metric)
  defp normalize_metric_name(metric) when is_binary(metric), do: metric
  defp normalize_metric_name(metric), do: to_string(metric)

  defp build_oid_config(metric_name, metrics, interface) do
    with metric when is_map(metric) <- Map.get(metrics, metric_name),
         if_index when is_integer(if_index) <- interface.if_index,
         oid when is_binary(oid) and oid != "" <- InterfaceMetrics.metric_oid(metric) do
      %{
        oid: SNMPOIDConfig.canonical_oid("#{String.trim(oid)}.#{if_index}"),
        name: metric_oid_name(metric_name, interface.interface_uid),
        data_type:
          normalize_data_type(Map.get(metric, "data_type") || Map.get(metric, :data_type)),
        scale: 1.0,
        delta: metric_delta?(metric)
      }
    else
      _ -> nil
    end
  end

  defp metric_oid_name(metric_name, interface_uid) do
    "#{metric_name}::#{interface_uid}"
  end

  defp metric_delta?(metric) do
    data_type = Map.get(metric, "data_type") || Map.get(metric, :data_type)
    normalize_data_type(data_type) == :counter
  end

  defp normalize_data_type(nil), do: :gauge

  defp normalize_data_type(type) when is_binary(type) do
    case String.downcase(type) do
      "counter" -> :counter
      "gauge" -> :gauge
      "boolean" -> :boolean
      "bytes" -> :bytes
      "string" -> :string
      "float" -> :float
      "timeticks" -> :timeticks
      _ -> :gauge
    end
  end

  defp normalize_data_type(type) when is_atom(type), do: type
  defp normalize_data_type(_), do: :gauge

  defp load_target_oids(target_id, opts) do
    SNMPOIDConfig
    |> Ash.Query.filter(snmp_target_id == ^target_id)
    |> Ash.read(opts)
  end

  defp write_oid({:create, attrs}, target, opts) do
    SNMPOIDConfig
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :snmp_target_id, target.id), opts)
    |> Ash.create()
  end

  defp write_oid({:update, oid, attrs}, _target, opts) do
    oid
    |> Ash.Changeset.for_update(:update, attrs, opts)
    |> Ash.update()
  end

  defp write_oid({:destroy, oid}, _target, opts), do: Ash.destroy(oid, opts)

  defp oid_for_interface?(oid, interface_uid) do
    String.ends_with?(oid.name || "", "::#{interface_uid}")
  end
end
