defmodule ServiceRadarWebNG.Gnmi.DeviceCollection do
  @moduledoc """
  Shared API-first domain service for per-device and per-interface gNMI
  collection controls.

  Backs both `ServiceRadarWebNGWeb.Api.DeviceGnmiController` and the Device
  Details / Interface Details LiveViews so authorization (`scope:`), raw
  credential rejection, `:all` -> `:selected` interface scope seeding,
  targeted incremental desired-state reconciliation, and OCSF `1008` auditing
  live in one boundary.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.Gnmi.CapabilitySuggestions
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.DesiredStateSync
  alias ServiceRadar.Gnmi.GnmiDeviceOverride
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Repo
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Gnmi
  alias ServiceRadarWebNG.RBAC

  require Logger

  @manage_permission "settings.networks.manage"
  @read_permissions ["settings.networks.manage", "devices.view"]
  @interface_update_permissions ["devices.update", "settings.networks.manage"]

  @forbidden_raw_fields ~w(username password secret private_key client_key)

  @counter_aliases %{
    "in_octets" => "in_octets",
    "out_octets" => "out_octets",
    "in_errors" => "in_errors",
    "out_errors" => "out_errors",
    "in_discards" => "in_discards",
    "out_discards" => "out_discards",
    "fcs_errors" => "fcs_errors",
    "mtu" => "mtu",
    "oper_status" => "oper_status",
    "gnmi.interface.in_octets" => "in_octets",
    "gnmi.interface.out_octets" => "out_octets",
    "gnmi.interface.in_errors" => "in_errors",
    "gnmi.interface.out_errors" => "out_errors",
    "gnmi.interface.in_discards" => "in_discards",
    "gnmi.interface.out_discards" => "out_discards",
    "gnmi.interface.fcs_errors" => "fcs_errors",
    "gnmi.interface.mtu" => "mtu"
  }

  @counter_to_metric %{
    "in_octets" => "gnmi.interface.in_octets",
    "out_octets" => "gnmi.interface.out_octets",
    "in_errors" => "gnmi.interface.in_errors",
    "out_errors" => "gnmi.interface.out_errors",
    "in_discards" => "gnmi.interface.in_discards",
    "out_discards" => "gnmi.interface.out_discards",
    "fcs_errors" => "gnmi.interface.fcs_errors",
    "mtu" => "gnmi.interface.mtu"
  }

  @counter_labels %{
    "in_octets" => "RX Octets",
    "out_octets" => "TX Octets",
    "in_errors" => "RX Errors",
    "out_errors" => "TX Errors",
    "in_discards" => "RX Discards",
    "out_discards" => "TX Discards",
    "fcs_errors" => "FCS Errors",
    "mtu" => "MTU",
    "oper_status" => "Oper Status"
  }

  @override_overrideable_fields [
    :enabled,
    :preset,
    :pool_id,
    :partition_id,
    :port,
    :connection_mode,
    :tls_mode,
    :require_alpn_h2,
    :ca_pem_ref,
    :server_name_override,
    :sample_interval_seconds,
    :heartbeat_interval_seconds,
    :max_in_flight,
    :extra_subscriptions,
    :extra_metric_mappings,
    :interface_scope_mode,
    :credential_secret_id,
    :credential_rule_id
  ]

  @doc "Canonical selectable gNMI interface counter keys."
  @spec supported_counters() :: [String.t()]
  def supported_counters, do: DesiredStateCompiler.supported_counters()

  @doc "Default counter selection when enabling gNMI collection on an interface."
  @spec default_counters() :: [String.t()]
  def default_counters, do: supported_counters()

  @doc "Human-readable label for a canonical gNMI interface counter key."
  @spec counter_label(String.t()) :: String.t()
  def counter_label(counter), do: Map.get(@counter_labels, counter, counter)

  @doc "Maps a canonical counter key to its `gnmi.interface.*` metric name when numeric."
  @spec counter_to_metric_name(String.t()) :: String.t() | nil
  def counter_to_metric_name(counter), do: Map.get(@counter_to_metric, counter)

  @doc "Forbidden inline credential field names rejected on all mutations."
  @spec forbidden_raw_fields() :: [String.t()]
  def forbidden_raw_fields, do: @forbidden_raw_fields

  @doc "Returns true when `params` (or any nested map/list) carries raw inline credentials."
  @spec has_raw_credentials?(term()) :: boolean()
  def has_raw_credentials?(%{} = map) do
    Enum.any?(map, fn {k, v} ->
      key = normalize_key(k)

      if key in @forbidden_raw_fields do
        raw_credential_value_present?(v)
      else
        has_raw_credentials?(v)
      end
    end)
  end

  def has_raw_credentials?(list) when is_list(list), do: Enum.any?(list, &has_raw_credentials?/1)
  def has_raw_credentials?(_), do: false

  @doc """
  Normalizes a list of canonical counter keys or `gnmi.interface.*` metric
  names into deduplicated canonical counter keys.
  """
  @spec normalize_counters(term()) :: {:ok, [String.t()]} | {:error, {:invalid_counters, [String.t()]}}
  def normalize_counters(counters) when is_list(counters) do
    {valid, invalid} =
      Enum.reduce(counters, {[], []}, fn item, {ok_acc, bad_acc} ->
        raw = item |> to_string() |> String.trim()

        case Map.fetch(@counter_aliases, raw) do
          {:ok, canonical} -> {[canonical | ok_acc], bad_acc}
          :error -> {ok_acc, [raw | bad_acc]}
        end
      end)

    case Enum.reverse(invalid) do
      [] -> {:ok, valid |> Enum.reverse() |> Enum.uniq()}
      bad -> {:error, {:invalid_counters, bad}}
    end
  end

  def normalize_counters(_), do: {:error, {:invalid_counters, ["must be a list of counter names"]}}

  @doc """
  Returns the effective per-device gNMI collection view including matched
  fleet profile, device override, compiled effective config, per-interface gNMI
  settings, cached capabilities, capability-aware quick-picks, target
  assignments, and resolved credential source.
  """
  @spec get_collection(Scope.t() | nil, String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def get_collection(scope, device_uid, opts \\ []) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions),
         :ok <- validate_device_uid(device_uid) do
      build_collection_view(scope, device_uid, opts)
    end
  end

  @doc """
  Creates or updates a device's `GnmiDeviceOverride` (standalone or layered on
  top of a matching fleet `GnmiProfile`), emits an OCSF `1008` audit event, and
  triggers an immediate targeted single-device reconcile.
  """
  @spec upsert_override(Scope.t() | nil, String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def upsert_override(scope, device_uid, attrs, opts \\ []) when is_map(attrs) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission),
         :ok <- validate_device_uid(device_uid),
         :ok <- reject_raw_credentials(attrs),
         {:ok, normalized} <- normalize_override_attrs(attrs) do
      result = persist_override(scope, device_uid, normalized, opts)

      case result do
        {:ok, {action, override, sync_result}} ->
          emit_audit(scope, action, "gnmi_device_override", override.id, :success, %{
            device_uid: device_uid,
            mode: override.mode,
            enabled: override.enabled,
            interface_scope_mode: override.interface_scope_mode
          })

          {:ok, view} = build_collection_view(scope, device_uid, Keyword.put(opts, :sync, sync_result))
          {:ok, view}

        {:error, reason} = error ->
          emit_audit(scope, :update, "gnmi_device_override", device_uid, :failure, %{
            device_uid: device_uid,
            reason: audit_reason(reason)
          })

          error
      end
    end
  end

  @doc """
  Deletes a device's `GnmiDeviceOverride` (reverting to a matching fleet
  `GnmiProfile` or retiring the target), emits an OCSF `1008` audit event, and
  triggers an immediate targeted single-device reconcile.
  """
  @spec delete_override(Scope.t() | nil, String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def delete_override(scope, device_uid, opts \\ []) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission),
         :ok <- validate_device_uid(device_uid) do
      case load_override(scope, device_uid) do
        {:ok, nil} ->
          {:error, :not_found}

        {:ok, override} ->
          case override
               |> Ash.Changeset.for_destroy(:destroy, %{},
                 scope: scope,
                 context: %{skip_desired_state_sync: true}
               )
               |> Ash.destroy(scope: scope) do
            :ok ->
              sync_result = reconcile_device(device_uid, opts)

              emit_audit(scope, :delete, "gnmi_device_override", override.id, :success, %{
                device_uid: device_uid
              })

              {:ok, view} = build_collection_view(scope, device_uid, Keyword.put(opts, :sync, sync_result))
              {:ok, view}

            {:error, reason} = error ->
              emit_audit(scope, :delete, "gnmi_device_override", override.id, :failure, %{
                device_uid: device_uid,
                reason: audit_reason(reason)
              })

              error
          end

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Updates gNMI collection settings (`enabled`, `counters`) for a single
  interface on `device_uid`.

  Automatically seeds and switches `interface_scope_mode` from `:all` to
  `:selected` when an operator disables an interface or narrows its counter set
  so unrelated ports remain collected.
  """
  @spec update_interface(Scope.t() | nil, String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_interface(scope, device_uid, interface_uid, params, opts \\ []) when is_map(params) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @interface_update_permissions),
         :ok <- validate_device_uid(device_uid),
         :ok <- validate_interface_uid(interface_uid),
         :ok <- reject_raw_credentials(params),
         {:ok, enabled, counters} <- normalize_interface_params(params, scope, device_uid, interface_uid) do
      case apply_interface_updates(scope, device_uid, [interface_uid], enabled, counters, opts) do
        {:ok, sync_result} ->
          emit_audit(scope, :update, "gnmi_interface_collection", "#{device_uid}/#{interface_uid}", :success, %{
            device_uid: device_uid,
            interface_uid: interface_uid,
            enabled: enabled,
            counters: counters
          })

          {:ok, view} = build_collection_view(scope, device_uid, Keyword.put(opts, :sync, sync_result))
          {:ok, view}

        {:error, reason} = error ->
          emit_audit(scope, :update, "gnmi_interface_collection", "#{device_uid}/#{interface_uid}", :failure, %{
            device_uid: device_uid,
            interface_uid: interface_uid,
            reason: audit_reason(reason)
          })

          error
      end
    end
  end

  @doc """
  Updates gNMI collection settings (`enabled`, optional `counters`) for multiple
  interfaces on `device_uid` in one batch and triggers `reconcile_device/1` once.
  """
  @spec bulk_update_interfaces(Scope.t() | nil, String.t(), [String.t()], map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def bulk_update_interfaces(scope, device_uid, interface_uids, params, opts \\ []) when is_map(params) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @interface_update_permissions),
         :ok <- validate_device_uid(device_uid),
         :ok <- reject_raw_credentials(params),
         {:ok, normalized_uids} <- normalize_interface_uids(interface_uids),
         {:ok, enabled, counters} <- normalize_bulk_interface_params(params) do
      case apply_interface_updates(scope, device_uid, normalized_uids, enabled, counters, opts) do
        {:ok, sync_result} ->
          emit_audit(scope, :bulk_update, "gnmi_interface_collection", device_uid, :success, %{
            device_uid: device_uid,
            count: length(normalized_uids),
            enabled: enabled,
            interface_uids: normalized_uids
          })

          {:ok, view} = build_collection_view(scope, device_uid, Keyword.put(opts, :sync, sync_result))
          {:ok, view}

        {:error, reason} = error ->
          emit_audit(scope, :bulk_update, "gnmi_interface_collection", device_uid, :failure, %{
            device_uid: device_uid,
            count: length(normalized_uids),
            reason: audit_reason(reason)
          })

          error
      end
    end
  end

  @doc """
  Loads lightweight override/profile/suggestions context for Device Details
  without failing when no override exists.
  """
  @spec load_device_context(Scope.t() | nil, String.t(), map() | nil) :: map()
  def load_device_context(scope, device_uid, device_row \\ nil) do
    assignments = Gnmi.assignments_for_device(scope, device_uid)
    primary = List.first(assignments)
    capabilities = primary && primary.capabilities_cache
    candidate = get_in(device_row || %{}, ["metadata", "gnmi_candidate"])

    override =
      case load_override(scope, device_uid) do
        {:ok, row} -> row
        _ -> nil
      end

    matched_profile = find_matching_profile(scope, device_uid, device_row)
    iface_settings = load_gnmi_interface_settings(scope, device_uid)

    effective_config =
      case DesiredStateCompiler.merge_effective_config(
             matched_profile,
             override,
             iface_settings,
             device_uid: device_uid
           ) do
        {:ok, eff} -> eff
        _ -> nil
      end

    %{
      candidate: if(is_map(candidate) and candidate["detected"] == true, do: candidate),
      assignment: primary,
      assignments: assignments,
      capabilities: capabilities,
      capability_suggestions: CapabilitySuggestions.from_capabilities(capabilities),
      matched_profile: matched_profile,
      override: override,
      effective_config: effective_config,
      interface_scope_mode: (override && override.interface_scope_mode) || :all,
      credential_source: resolve_credential_source(matched_profile, override)
    }
  rescue
    _ ->
      %{
        candidate: nil,
        assignment: nil,
        assignments: [],
        capabilities: nil,
        capability_suggestions: [],
        matched_profile: nil,
        override: nil,
        effective_config: nil,
        interface_scope_mode: :all,
        credential_source: :none
      }
  end

  @doc """
  Resolves a descriptive credential custody label from the effective profile
  and override (never exposes secret values).
  """
  @spec resolve_credential_source(map() | nil, map() | nil) :: atom()
  def resolve_credential_source(profile, override) do
    cond do
      present_id?(override, :credential_secret_id) -> :override_secret
      present_id?(override, :credential_rule_id) -> :override_rule
      present_id?(profile, :credential_secret_id) -> :profile_secret
      present_id?(profile, :credential_rule_id) -> :profile_rule
      not is_nil(profile) or not is_nil(override) -> :rule_matching
      true -> :none
    end
  end

  defp build_collection_view(scope, device_uid, opts) do
    device = load_device(device_uid)
    assignments = Gnmi.assignments_for_device(scope, device_uid)
    primary = List.first(assignments)
    capabilities = (primary && primary.capabilities_cache) || %{}

    override =
      case load_override(scope, device_uid) do
        {:ok, row} -> row
        _ -> nil
      end

    matched_profile = find_matching_profile(scope, device_uid, device)
    iface_settings = load_gnmi_interface_settings(scope, device_uid)

    effective_result =
      DesiredStateCompiler.merge_effective_config(matched_profile, override, iface_settings, device_uid: device_uid)

    {status, effective_config, pause_reason} =
      case effective_result do
        {:ok, eff} -> {:active, eff, nil}
        {:paused, %{reason: reason}} -> {:paused, nil, reason}
        :none -> {:inactive, nil, nil}
        {:error, reason} -> {:error, nil, reason}
      end

    scope_mode = (override && override.interface_scope_mode) || :all
    interfaces = shape_interfaces(iface_settings, scope_mode, Keyword.get(opts, :interfaces, []))

    {:ok,
     %{
       device_uid: device_uid,
       hostname: (device && (non_blank(device.hostname) || non_blank(device.ip))) || device_uid,
       status: status,
       pause_reason: pause_reason,
       matched_profile: matched_profile,
       override: override,
       effective_config: effective_config,
       interface_scope_mode: scope_mode,
       interfaces: interfaces,
       capabilities: capabilities,
       capability_suggestions: CapabilitySuggestions.from_capabilities(capabilities),
       assignments: assignments,
       credential_source: resolve_credential_source(matched_profile, override),
       sync: Keyword.get(opts, :sync)
     }}
  end

  defp persist_override(scope, device_uid, attrs, opts) do
    matched_profile = find_matching_profile(scope, device_uid, load_device(device_uid))

    case load_override(scope, device_uid) do
      {:ok, nil} ->
        mode = attrs[:mode] || if(matched_profile, do: :override, else: :standalone)

        create_attrs =
          attrs
          |> Map.put(:device_uid, device_uid)
          |> Map.put(:mode, mode)
          |> maybe_default_pool_id(mode, matched_profile, scope, device_uid)

        case GnmiDeviceOverride
             |> Ash.Changeset.for_create(:create, create_attrs,
               scope: scope,
               context: %{skip_desired_state_sync: true}
             )
             |> Ash.create(scope: scope) do
          {:ok, override} ->
            sync_result = reconcile_device(device_uid, opts)
            action = if override.enabled == false, do: :pause, else: :create
            {:ok, {action, override, sync_result}}

          error ->
            error
        end

      {:ok, existing} ->
        mode =
          attrs[:mode] ||
            existing.mode ||
            if(matched_profile, do: :override, else: :standalone)

        update_attrs = Map.put(attrs, :mode, mode)

        case existing
             |> Ash.Changeset.for_update(:update, update_attrs,
               scope: scope,
               context: %{skip_desired_state_sync: true}
             )
             |> Ash.update(scope: scope) do
          {:ok, override} ->
            sync_result = reconcile_device(device_uid, opts)

            action =
              cond do
                existing.enabled == true and override.enabled == false -> :pause
                existing.enabled == false and override.enabled == true -> :resume
                true -> :update
              end

            {:ok, {action, override, sync_result}}

          error ->
            error
        end

      {:error, _} = error ->
        error
    end
  end

  defp apply_interface_updates(scope, device_uid, target_uids, enabled, counters, opts) do
    existing_settings = load_gnmi_interface_settings(scope, device_uid)
    existing_by_uid = Map.new(existing_settings, &{&1.interface_uid, &1})

    override =
      case load_override(scope, device_uid) do
        {:ok, row} -> row
        _ -> nil
      end

    current_scope_mode = (override && override.interface_scope_mode) || :all
    narrowing? = not enabled or (is_list(counters) and Enum.sort(counters) != Enum.sort(default_counters()))

    with :ok <-
           maybe_seed_selected_scope(
             scope,
             device_uid,
             override,
             current_scope_mode,
             narrowing?,
             target_uids,
             existing_by_uid,
             opts
           ),
         :ok <-
           upsert_target_interface_settings(
             scope,
             device_uid,
             target_uids,
             enabled,
             counters,
             existing_by_uid
           ) do
      {:ok, reconcile_device(device_uid, opts)}
    end
  end

  defp maybe_seed_selected_scope(
         _scope,
         _device_uid,
         _override,
         :selected,
         _narrowing?,
         _target_uids,
         _existing_by_uid,
         _opts
       ), do: :ok

  defp maybe_seed_selected_scope(_scope, _device_uid, _override, :all, false, _target_uids, _existing_by_uid, _opts),
    do: :ok

  defp maybe_seed_selected_scope(scope, device_uid, override, :all, true, target_uids, existing_by_uid, opts) do
    known_uids =
      opts
      |> Keyword.get(:known_interface_uids, [])
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))
      |> Kernel.++(Map.keys(existing_by_uid))
      |> Enum.uniq()

    target_set = MapSet.new(target_uids)
    seed_uids = Enum.reject(known_uids, &(MapSet.member?(target_set, &1) or Map.has_key?(existing_by_uid, &1)))

    with :ok <- seed_enabled_interfaces(scope, device_uid, seed_uids) do
      transition_override_to_selected(scope, device_uid, override)
    end
  end

  defp seed_enabled_interfaces(_scope, _device_uid, []), do: :ok

  defp seed_enabled_interfaces(scope, device_uid, seed_uids) do
    defaults = default_counters()

    Enum.reduce_while(seed_uids, :ok, fn uid, :ok ->
      attrs = %{
        metrics_enabled: true,
        metrics_selected: defaults,
        metric_source: :gnmi
      }

      case InterfaceSettings.upsert(device_uid, uid, attrs,
             scope: scope,
             context: %{metric_source: :gnmi, skip_snmp_config_invalidation: true}
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # When an operator with `devices.update` toggles a single interface while in
  # `:all` mode, only flip `interface_scope_mode: :selected` using a scoped
  # system actor — never widen transport/credential/subscription edits.
  defp transition_override_to_selected(scope, device_uid, nil) do
    matched_profile = find_matching_profile(scope, device_uid, load_device(device_uid))
    mode = if matched_profile, do: :override, else: :standalone
    actor = SystemActor.system(:gnmi_interface_scope_transition)

    attrs =
      maybe_default_pool_id(
        %{device_uid: device_uid, mode: mode, enabled: true, interface_scope_mode: :selected},
        mode,
        matched_profile,
        scope,
        device_uid
      )

    GnmiDeviceOverride
    |> Ash.Changeset.for_create(:create, attrs,
      actor: actor,
      context: %{skip_desired_state_sync: true}
    )
    |> Ash.create(actor: actor)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp transition_override_to_selected(_scope, _device_uid, override) do
    actor = SystemActor.system(:gnmi_interface_scope_transition)

    override
    |> Ash.Changeset.for_update(:update, %{interface_scope_mode: :selected},
      actor: actor,
      context: %{skip_desired_state_sync: true}
    )
    |> Ash.update(actor: actor)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp upsert_target_interface_settings(scope, device_uid, target_uids, enabled, counters, existing_by_uid) do
    Enum.reduce_while(target_uids, :ok, fn uid, :ok ->
      attrs =
        if enabled do
          resolved_counters =
            case counters do
              list when is_list(list) and list != [] ->
                list

              _ ->
                case Map.get(existing_by_uid, uid) do
                  nil -> default_counters()
                  existing -> extract_counters_from_setting(existing)
                end
            end

          %{
            metrics_enabled: true,
            metrics_selected: resolved_counters,
            metric_source: :gnmi
          }
        else
          %{
            metrics_enabled: false,
            metrics_selected: [],
            metric_source: :gnmi
          }
        end

      case InterfaceSettings.upsert(device_uid, uid, attrs,
             scope: scope,
             context: %{metric_source: :gnmi, skip_snmp_config_invalidation: true}
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp shape_interfaces(iface_settings, scope_mode, provided_interfaces) do
    by_uid = Map.new(iface_settings, &{&1.interface_uid, &1})

    provided_uids =
      provided_interfaces
      |> Enum.map(&Map.get(&1, "interface_uid"))
      |> Enum.filter(&is_binary/1)

    all_uids =
      (provided_uids ++ Map.keys(by_uid))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(all_uids, fn uid ->
      case Map.get(by_uid, uid) do
        nil ->
          %{
            interface_uid: uid,
            interface_name: DesiredStateCompiler.interface_name_from_uid(uid),
            enabled: scope_mode == :all,
            counters: default_counters(),
            source: :default
          }

        setting ->
          raw_counters =
            case normalize_counters(setting.metrics_selected || []) do
              {:ok, list} -> list
              _ -> []
            end

          enabled? = setting.metrics_enabled == true and raw_counters != []
          counters = if raw_counters == [], do: default_counters(), else: raw_counters

          %{
            interface_uid: uid,
            interface_name: DesiredStateCompiler.interface_name_from_uid(uid),
            enabled: enabled?,
            counters: counters,
            source: :override
          }
      end
    end)
  end

  defp extract_counters_from_setting(setting) do
    case normalize_counters(setting.metrics_selected || []) do
      {:ok, []} -> default_counters()
      {:ok, list} -> list
      _ -> default_counters()
    end
  end

  defp load_override(scope, device_uid) do
    if Process.whereis(Repo) do
      GnmiDeviceOverride
      |> Ash.Query.for_read(:by_device_uid, %{device_uid: device_uid}, scope: scope)
      |> Ash.read_one(scope: scope, not_found_error?: false)
    else
      {:ok, nil}
    end
  end

  defp load_gnmi_interface_settings(scope, device_uid) do
    if Process.whereis(Repo) do
      case InterfaceSettings.list_by_device(device_uid, scope: scope) do
        {:ok, rows} ->
          Enum.filter(rows, fn row ->
            row.metric_source == :gnmi or
              (is_binary(row.interface_uid) and String.starts_with?(row.interface_uid, "gnmi:"))
          end)

        _ ->
          []
      end
    else
      []
    end
  end

  defp find_matching_profile(scope, device_uid, device) do
    with true <- is_pid(Process.whereis(Repo)),
         {:ok, profiles} <- Gnmi.list_profiles(scope) do
      enabled =
        profiles
        |> Enum.filter(&(&1.enabled == true))
        |> Enum.sort_by(fn p -> {p.priority || 100, p.inserted_at} end)

      Enum.find(enabled, fn profile ->
        profile_matches_device?(profile, device_uid, device, scope)
      end)
    else
      _ -> nil
    end
  end

  defp profile_matches_device?(%GnmiProfile{target_query: query}, device_uid, _device, scope) do
    normalized =
      case String.trim(to_string(query || "")) do
        "" -> "in:devices"
        "in:" <> _ = q -> q
        q -> "in:devices " <> q
      end

    with {:ok, ast} <- SRQLAst.parse(normalized),
         filters = SRQLDeviceMatcher.extract_filters(ast),
         {:ok, matched} <-
           SRQLDeviceMatcher.matching_uids(filters, [device_uid], scope, log_prefix: "GnmiDeviceCollection") do
      MapSet.member?(matched, device_uid)
    else
      _ -> false
    end
  end

  defp load_device(device_uid) do
    if Process.whereis(Repo) do
      Repo.one(
        from(d in Device,
          where: d.uid == ^device_uid and is_nil(d.deleted_at),
          limit: 1,
          select: %{uid: d.uid, hostname: d.hostname, ip: d.ip, metadata: d.metadata}
        )
      )
    end
  rescue
    _ -> nil
  end

  defp maybe_default_pool_id(attrs, :standalone, nil, scope, device_uid) do
    if is_binary(attrs[:pool_id]) and String.trim(attrs[:pool_id]) != "" do
      attrs
    else
      pool =
        scope
        |> Gnmi.assignments_for_device(device_uid)
        |> List.first()
        |> case do
          %{pool_id: p} when is_binary(p) and p != "" -> p
          _ -> List.first(Gnmi.known_pools(scope)) || "pool-core-01"
        end

      Map.put(attrs, :pool_id, pool)
    end
  end

  defp maybe_default_pool_id(attrs, _mode, _profile, _scope, _device_uid), do: attrs

  defp reconcile_device(device_uid, opts) do
    case Keyword.get(opts, :reconcile_fn) do
      fun when is_function(fun, 1) ->
        fun.(device_uid)

      _ ->
        case DesiredStateSync.whereis() do
          pid when is_pid(pid) ->
            DesiredStateSync.reconcile_device(device_uid)

          nil ->
            self_node = Node.self()

            case find_coordinator() do
              node when is_atom(node) and node != self_node ->
                rpc_reconcile_device(node, device_uid)

              _ ->
                {:ok, :deferred}
            end
        end
    end
  end

  defp rpc_reconcile_device(node, device_uid) do
    case :rpc.call(node, DesiredStateSync, :reconcile_device, [device_uid], 15_000) do
      {:badrpc, reason} ->
        Logger.warning("Remote gNMI device reconcile failed",
          device_uid: device_uid,
          node: node,
          reason: inspect(reason)
        )

        {:ok, :deferred}

      other ->
        other
    end
  end

  defp find_coordinator do
    ClusterStatus.find_coordinator()
  rescue
    _ -> nil
  end

  defp emit_audit(scope, action, resource_type, resource_id, status, details) do
    AuditWriter.write_async(
      actor: scope && scope.user,
      action: action,
      resource_type: resource_type,
      resource_id: to_string(resource_id),
      status: status,
      details: details
    )
  end

  defp normalize_override_attrs(params) do
    with {:ok, mode} <- optional_enum(params, "mode", %{"override" => :override, "standalone" => :standalone}),
         {:ok, preset} <-
           optional_enum(params, "preset", %{
             "standard_interface" => :standard_interface,
             "spectrum_x_roce" => :spectrum_x_roce,
             "arista_sonic_optics" => :arista_sonic_optics,
             "routing_control_plane" => :routing_control_plane,
             "custom" => :custom
           }),
         {:ok, connection_mode} <-
           optional_enum(params, "connection_mode", %{
             "dial_in" => :dial_in,
             "dial_out_grpctunnel" => :dial_out_grpctunnel
           }),
         {:ok, tls_mode} <-
           optional_enum(params, "tls_mode", %{
             "verified_tls" => :verified_tls,
             "mtls" => :mtls,
             "skip_verify" => :skip_verify
           }),
         {:ok, scope_mode} <-
           optional_enum(params, "interface_scope_mode", %{
             "all" => :all,
             "selected" => :selected
           }),
         {:ok, port} <- optional_integer(params, "port", 1, 65_535),
         {:ok, sample_interval} <- optional_integer(params, "sample_interval_seconds", 1, 3_600),
         {:ok, heartbeat_interval} <- optional_integer(params, "heartbeat_interval_seconds", 1, 86_400),
         {:ok, max_in_flight} <- optional_integer(params, "max_in_flight", 1, 256),
         {:ok, enabled} <- optional_boolean(params, "enabled"),
         {:ok, require_alpn_h2} <- optional_boolean(params, "require_alpn_h2"),
         {:ok, extra_subscriptions} <- optional_map_list(params, "extra_subscriptions"),
         {:ok, extra_metric_mappings} <- optional_map_list(params, "extra_metric_mappings"),
         {:ok, credential_secret_id} <- optional_uuid(params, "credential_secret_id"),
         {:ok, credential_rule_id} <- optional_uuid(params, "credential_rule_id") do
      parsed = %{
        mode: mode,
        enabled: enabled,
        preset: preset,
        pool_id: optional_string(params, "pool_id"),
        partition_id: optional_string(params, "partition_id"),
        port: port,
        connection_mode: connection_mode,
        tls_mode: tls_mode,
        require_alpn_h2: require_alpn_h2,
        ca_pem_ref: optional_string(params, "ca_pem_ref"),
        server_name_override: optional_string(params, "server_name_override"),
        sample_interval_seconds: sample_interval,
        heartbeat_interval_seconds: heartbeat_interval,
        max_in_flight: max_in_flight,
        extra_subscriptions: extra_subscriptions,
        extra_metric_mappings: extra_metric_mappings,
        interface_scope_mode: scope_mode,
        credential_secret_id: credential_secret_id,
        credential_rule_id: credential_rule_id
      }

      attrs =
        Enum.reduce([:mode | @override_overrideable_fields], %{}, fn key, acc ->
          if has_param_key?(params, key) do
            Map.put(acc, key, Map.get(parsed, key))
          else
            acc
          end
        end)

      {:ok, attrs}
    end
  end

  defp normalize_interface_params(params, scope, device_uid, interface_uid) do
    with {:ok, enabled} <- require_boolean(params, "enabled"),
         {:ok, counters} <- optional_counters(params) do
      cond do
        not enabled ->
          {:ok, false, []}

        counters == [] ->
          {:error, {:invalid_request, "at least one counter is required when enabling gNMI on an interface"}}

        is_list(counters) ->
          {:ok, true, counters}

        true ->
          existing_counters =
            case InterfaceSettings.get_by_interface(device_uid, interface_uid,
                   scope: scope,
                   not_found_error?: false
                 ) do
              {:ok, %{} = setting} -> extract_counters_from_setting(setting)
              _ -> default_counters()
            end

          {:ok, true, existing_counters}
      end
    end
  end

  defp normalize_bulk_interface_params(params) do
    with {:ok, enabled} <- require_boolean(params, "enabled"),
         {:ok, counters} <- optional_counters(params) do
      cond do
        not enabled ->
          {:ok, false, []}

        counters == [] ->
          {:error, {:invalid_request, "at least one counter is required when enabling gNMI interfaces"}}

        true ->
          {:ok, true, counters}
      end
    end
  end

  defp optional_counters(params) do
    case fetch_param(params, "counters") do
      :missing ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, list} when is_list(list) ->
        case normalize_counters(list) do
          {:ok, valid} ->
            {:ok, valid}

          {:error, {:invalid_counters, bad}} ->
            {:error, {:invalid_request, "invalid gNMI counter(s): #{Enum.join(bad, ", ")}"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "counters must be an array of counter names"}}
    end
  end

  defp normalize_interface_uids(uids) when is_list(uids) do
    cleaned =
      uids
      |> Enum.map(fn
        uid when is_binary(uid) -> uid
        _ -> ""
      end)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.uniq()

    if cleaned == [] do
      {:error, {:invalid_request, "interface_uids must be a non-empty array of strings"}}
    else
      {:ok, cleaned}
    end
  end

  defp normalize_interface_uids(_),
    do: {:error, {:invalid_request, "interface_uids must be a non-empty array of strings"}}

  defp validate_device_uid(uid) when is_binary(uid) do
    if String.trim(uid) == "" do
      {:error, {:invalid_request, "device_uid is required"}}
    else
      :ok
    end
  end

  defp validate_device_uid(_), do: {:error, {:invalid_request, "device_uid is required"}}

  defp validate_interface_uid(uid) when is_binary(uid) do
    if String.trim(uid) == "" do
      {:error, {:invalid_request, "interface_uid is required"}}
    else
      :ok
    end
  end

  defp validate_interface_uid(_), do: {:error, {:invalid_request, "interface_uid is required"}}

  defp reject_raw_credentials(params) do
    if has_raw_credentials?(params) do
      {:error, :raw_credentials_not_allowed}
    else
      :ok
    end
  end

  defp raw_credential_value_present?(nil), do: false
  defp raw_credential_value_present?(val) when is_binary(val), do: String.trim(val) != ""
  defp raw_credential_value_present?(_), do: true

  defp require_authenticated(%Scope{user: user}) when not is_nil(user), do: :ok
  defp require_authenticated(_), do: {:error, :unauthorized}

  defp require_permission(scope, permission) do
    if RBAC.can?(scope, permission), do: :ok, else: {:error, :forbidden}
  end

  defp require_any_permission(scope, permissions) do
    if Enum.any?(permissions, &RBAC.can?(scope, &1)), do: :ok, else: {:error, :forbidden}
  end

  defp optional_enum(params, key, mapping) do
    case fetch_param(params, key) do
      :missing ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, ""} ->
        {:ok, nil}

      {:ok, val} when is_atom(val) ->
        if val in Map.values(mapping),
          do: {:ok, val},
          else: {:error, {:invalid_request, "invalid #{key}"}}

      {:ok, val} when is_binary(val) ->
        case Map.fetch(mapping, String.trim(val)) do
          {:ok, atom} -> {:ok, atom}
          :error -> {:error, {:invalid_request, "invalid #{key}"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "invalid #{key}"}}
    end
  end

  defp optional_integer(params, key, min_val, max_val) do
    case fetch_param(params, key) do
      :missing ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, ""} ->
        {:ok, nil}

      {:ok, val} when is_integer(val) and val >= min_val and val <= max_val ->
        {:ok, val}

      {:ok, val} when is_binary(val) ->
        case Integer.parse(String.trim(val)) do
          {parsed, ""} when parsed >= min_val and parsed <= max_val -> {:ok, parsed}
          _ -> {:error, {:invalid_request, "#{key} must be an integer between #{min_val} and #{max_val}"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "#{key} must be an integer between #{min_val} and #{max_val}"}}
    end
  end

  defp optional_boolean(params, key) do
    case fetch_param(params, key) do
      :missing -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, ""} -> {:ok, nil}
      {:ok, val} when is_boolean(val) -> {:ok, val}
      {:ok, "true"} -> {:ok, true}
      {:ok, "false"} -> {:ok, false}
      {:ok, _} -> {:error, {:invalid_request, "#{key} must be a boolean"}}
    end
  end

  defp require_boolean(params, key) do
    case fetch_param(params, key) do
      {:ok, val} when is_boolean(val) -> {:ok, val}
      {:ok, "true"} -> {:ok, true}
      {:ok, "false"} -> {:ok, false}
      _ -> {:error, {:invalid_request, "#{key} must be a boolean"}}
    end
  end

  defp optional_string(params, key) do
    case fetch_param(params, key) do
      {:ok, val} when is_binary(val) -> non_blank(val)
      _ -> nil
    end
  end

  defp optional_uuid(params, key) do
    case fetch_param(params, key) do
      :missing ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, ""} ->
        {:ok, nil}

      {:ok, val} when is_binary(val) ->
        trimmed = String.trim(val)

        case Ecto.UUID.cast(trimmed) do
          {:ok, uuid} -> {:ok, uuid}
          :error -> {:error, {:invalid_request, "#{key} must be a valid UUID"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "#{key} must be a valid UUID"}}
    end
  end

  defp optional_map_list(params, key) do
    case fetch_param(params, key) do
      :missing ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, []}

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_map/1) do
          {:ok, list}
        else
          {:error, {:invalid_request, "#{key} must be a list of objects"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "#{key} must be an array"}}
    end
  end

  defp fetch_param(params, key) do
    atom_key =
      try do
        String.to_existing_atom(key)
      rescue
        ArgumentError -> nil
      end

    cond do
      Map.has_key?(params, key) -> {:ok, Map.get(params, key)}
      atom_key && Map.has_key?(params, atom_key) -> {:ok, Map.get(params, atom_key)}
      true -> :missing
    end
  end

  defp has_param_key?(params, key) when is_atom(key) do
    Map.has_key?(params, key) or Map.has_key?(params, Atom.to_string(key))
  end

  defp normalize_key(k) when is_atom(k), do: k |> Atom.to_string() |> String.downcase()
  defp normalize_key(k) when is_binary(k), do: String.downcase(String.trim(k))
  defp normalize_key(k), do: k |> to_string() |> String.downcase()

  defp present_id?(nil, _field), do: false

  defp present_id?(map, field) when is_map(map) do
    case Map.get(map, field) do
      id when is_binary(id) -> String.trim(id) != ""
      _ -> false
    end
  end

  defp audit_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp audit_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp audit_reason(_), do: "failed"

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_), do: nil
end
