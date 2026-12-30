defmodule ServiceRadar.Gnmi.DesiredStateCompiler do
  @moduledoc """
  Compiles enabled `GnmiProfile` resources, per-device `GnmiDeviceOverride`
  records, and gNMI `InterfaceSettings` into target device desired-state
  documents (`serviceradar.gnmi.desired_target.v1`), issues/reuses scoped
  expiring `CredentialBrokerGrant` tokens (with proactive renewal at <= 50%
  remaining TTL), and publishes them to the `serviceradar-gnmi-desired` NATS
  KV bucket.

  Merge precedence for every device is deterministic:
  1. Highest-priority enabled `GnmiProfile` matching the device (optional)
  2. `GnmiDeviceOverride` for the device (optional — supports standalone mode,
     layered overrides, extra subscriptions/mappings, and pause via `enabled: false`)
  3. gNMI `InterfaceSettings` (`metric_source: :gnmi` or `gnmi:`-prefixed UID)
     when `interface_scope_mode == :selected`

  Raw device passwords and static secrets are NEVER placed in NATS KV entries
  or `GnmiTargetAssignment` rows. Collectors redeem `credential_grant.grant_id`
  into RAM via `serviceradar.control.gnmi.credentials.redeem`.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Gnmi.DesiredStateBucket
  alias ServiceRadar.Gnmi.GnmiDeviceOverride
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Repo
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher

  require Ash.Query
  require Logger

  @schema_v1 "serviceradar.gnmi.desired_target.v1"
  @pool_meta_schema_v1 "serviceradar.gnmi.pool_meta.v1"
  @redeem_subject "serviceradar.control.gnmi.credentials.redeem"
  @default_grant_ttl_seconds 3600
  @default_max_payload_bytes 900_000
  @device_page_size 500
  @ns_per_second 1_000_000_000

  @interface_counter_keys ~w(
    in_octets
    out_octets
    in_errors
    out_errors
    in_discards
    out_discards
  ) ++ ["fcs_errors"]

  @supported_counters @interface_counter_keys ++ ~w(mtu oper_status)

  @counter_metric_to_key %{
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

  @metric_name_to_counter %{
    "gnmi.interface.in_octets" => "in_octets",
    "gnmi.interface.out_octets" => "out_octets",
    "gnmi.interface.in_errors" => "in_errors",
    "gnmi.interface.out_errors" => "out_errors",
    "gnmi.interface.in_discards" => "in_discards",
    "gnmi.interface.out_discards" => "out_discards",
    "gnmi.interface.fcs_errors" => "fcs_errors",
    "gnmi.interface.mtu" => "mtu"
  }

  @type compile_summary :: %{
          published: non_neg_integer(),
          retired: non_neg_integer(),
          failed: non_neg_integer(),
          pools: [String.t()]
        }

  @type device_reconcile_summary :: %{
          status: :published | :paused | :retired,
          device_uid: String.t(),
          pool_id: String.t() | nil,
          revision: pos_integer() | nil,
          retired_pools: [String.t()]
        }

  @doc "Canonical selectable gNMI interface counter keys."
  @spec supported_counters() :: [String.t()]
  def supported_counters, do: @supported_counters

  @doc """
  Maps an `interface_uid` to its OpenConfig interface key by stripping at most
  one leading `"gnmi:"` prefix while preserving slashes and whitespace verbatim.
  """
  @spec interface_name_from_uid(String.t()) :: String.t()
  def interface_name_from_uid("gnmi:" <> rest), do: rest
  def interface_name_from_uid(other) when is_binary(other), do: other

  @doc """
  Compiles and publishes desired-state documents for all enabled `GnmiProfile`s
  and `GnmiDeviceOverride`s, persists `GnmiTargetAssignment` rows, and retires
  removed/disabled/paused targets.
  """
  @spec reconcile(keyword()) :: {:ok, compile_summary()} | {:error, term()}
  def reconcile(opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:gnmi_desired_state_compiler))
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    kv_ensure = Keyword.get(opts, :kv_ensure, &DesiredStateBucket.ensure/0)
    kv_put = Keyword.get(opts, :kv_put, &DesiredStateBucket.put/2)
    kv_delete = Keyword.get(opts, :kv_delete, &DesiredStateBucket.delete_key/1)
    kv_keys = Keyword.get(opts, :kv_keys, &DesiredStateBucket.keys/0)

    with :ok <- kv_ensure.(),
         {:ok, profiles} <- load_enabled_profiles(actor, opts),
         {:ok, overrides} <- load_overrides(actor, opts),
         {:ok, compiled} <-
           compile_profiles(profiles, actor, now, Keyword.put_new(opts, :overrides, overrides)) do
      publish_and_sync(compiled, actor, now, kv_put, kv_delete, kv_keys, opts)
    end
  end

  @doc """
  Incrementally compiles and publishes (or retires/pauses) desired state for a
  single `device_uid` without recompiling the fleet.

  Handles:
  - Standalone overrides (`profile == nil`)
  - Layered overrides on top of the highest-priority matching `GnmiProfile`
  - Keyed interface subscriptions when `interface_scope_mode == :selected`
  - Pausing (`enabled: false`) and reverting (override deleted)
  - Monotonic revisions across profile, override, and interface-settings edits
  - Stale KV key deletion and assignment retirement when `pool_id` changes
  - `pool.<pool_id>.meta` updates only when pool membership changes
  """
  @spec reconcile_device(String.t(), keyword()) ::
          {:ok, device_reconcile_summary()} | {:error, term()}
  def reconcile_device(device_uid, opts \\ []) when is_binary(device_uid) and device_uid != "" do
    actor = Keyword.get(opts, :actor, SystemActor.system(:gnmi_desired_state_compiler))
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    kv_ensure = Keyword.get(opts, :kv_ensure, &DesiredStateBucket.ensure/0)
    kv_put = Keyword.get(opts, :kv_put, &DesiredStateBucket.put/2)
    kv_delete = Keyword.get(opts, :kv_delete, &DesiredStateBucket.delete_key/1)
    bump_revision? = Keyword.get(opts, :bump_revision?, true)
    upsert_assignment = Keyword.get(opts, :upsert_assignment, &default_upsert_assignment/3)
    retire_assignment = Keyword.get(opts, :retire_assignment, &default_retire_assignment/3)

    with :ok <- kv_ensure.(),
         {:ok, device} <- load_single_device(device_uid, opts),
         {:ok, profiles} <- load_enabled_profiles(actor, opts),
         {:ok, override} <- load_override_for_device(device_uid, actor, opts),
         {:ok, iface_settings} <- load_interface_settings_for_device(device_uid, actor, opts),
         {:ok, existing_assignments} <- load_device_assignments(device_uid, actor, opts) do
      matched_profile = find_matching_profile(profiles, device, device_uid, actor, opts)

      case merge_effective_config(matched_profile, override, iface_settings,
             device_uid: device_uid
           ) do
        :none ->
          retired_pools =
            retire_device_assignments(
              existing_assignments,
              nil,
              device_uid,
              actor,
              now,
              kv_delete,
              retire_assignment
            )

          update_pool_metas(retired_pools, actor, now, kv_put, opts)

          {:ok,
           %{
             status: :retired,
             device_uid: device_uid,
             pool_id: nil,
             revision: nil,
             retired_pools: retired_pools
           }}

        {:paused, _meta} ->
          retired_pools =
            retire_device_assignments(
              existing_assignments,
              nil,
              device_uid,
              actor,
              now,
              kv_delete,
              retire_assignment
            )

          update_pool_metas(retired_pools, actor, now, kv_put, opts)

          {:ok,
           %{
             status: :paused,
             device_uid: device_uid,
             pool_id: nil,
             revision: nil,
             retired_pools: retired_pools
           }}

        {:ok, effective} ->
          revision = compute_device_revision(effective, existing_assignments, bump_revision?)

          compile_opts = Keyword.put(opts, :revision, revision)

          resolve_credential =
            Keyword.get(opts, :resolve_credential, &default_resolve_credential/4)

          issue_grant = Keyword.get(opts, :issue_grant, &default_issue_grant/4)
          ttl_seconds = Keyword.get(opts, :grant_ttl_seconds, @default_grant_ttl_seconds)

          with {:ok, entry} <-
                 build_merged_target_entry(
                   effective,
                   matched_profile,
                   override,
                   device,
                   actor,
                   now,
                   ttl_seconds,
                   resolve_credential,
                   issue_grant,
                   compile_opts
                 ),
               {:ok, json} <- encode_payload_checked(entry.payload, opts),
               {:ok, _assignment} <- upsert_assignment.(entry, now, actor),
               :ok <- kv_put.(entry.key, json) do
            previous_active_pools =
              existing_assignments
              |> Enum.filter(&active_assignment?/1)
              |> MapSet.new(& &1.pool_id)

            retired_pools =
              retire_device_assignments(
                existing_assignments,
                entry.pool_id,
                device_uid,
                actor,
                now,
                kv_delete,
                retire_assignment
              )

            joined? = not MapSet.member?(previous_active_pools, entry.pool_id)

            changed_pools =
              if joined? do
                Enum.uniq([entry.pool_id | retired_pools])
              else
                retired_pools
              end

            update_pool_metas(changed_pools, actor, now, kv_put, opts)

            {:ok,
             %{
               status: :published,
               device_uid: device_uid,
               pool_id: entry.pool_id,
               revision: entry.revision,
               retired_pools: retired_pools
             }}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Pure/injectable compilation of enabled profiles (and optional overrides and
  interface settings) against devices, returning compiled target payloads plus
  failures.

  Guarantees zero raw passwords or secret payloads in any compiled KV document.
  """
  @spec compile_profiles([map()], term(), DateTime.t(), keyword()) ::
          {:ok, %{targets: [map()], failures: [map()]}} | {:error, term()}
  def compile_profiles(profiles, actor, now \\ DateTime.utc_now(), opts \\ [])
      when is_list(profiles) do
    resolve_targets = Keyword.get(opts, :resolve_targets, &default_resolve_targets/3)
    resolve_credential = Keyword.get(opts, :resolve_credential, &default_resolve_credential/4)
    issue_grant = Keyword.get(opts, :issue_grant, &default_issue_grant/4)
    ttl_seconds = Keyword.get(opts, :grant_ttl_seconds, @default_grant_ttl_seconds)
    overrides = Keyword.get(opts, :overrides, [])
    iface_by_device = Keyword.get(opts, :interface_settings_by_device, %{})

    overrides_by_uid = Map.new(overrides, &{device_field(&1, :device_uid), &1})
    enabled_profiles = Enum.filter(profiles, &(Map.get(&1, :enabled, true) == true))

    {targets_by_device, failures, matched_uids} =
      Enum.reduce(enabled_profiles, {%{}, [], MapSet.new()}, fn profile, {seen, errs, matched} ->
        case resolve_targets.(profile, actor, opts) do
          {:ok, devices} ->
            Enum.reduce(devices, {seen, errs, matched}, fn device, {acc_seen, acc_errs, acc_m} ->
              device_uid = device_field(device, :uid)
              acc_m = MapSet.put(acc_m, device_uid)

              if Map.has_key?(acc_seen, device_uid) do
                {acc_seen, acc_errs, acc_m}
              else
                override = Map.get(overrides_by_uid, device_uid)
                iface_settings = lookup_interface_settings(iface_by_device, device_uid, actor)

                case merge_and_build_entry(
                       profile,
                       override,
                       iface_settings,
                       device,
                       actor,
                       now,
                       ttl_seconds,
                       resolve_credential,
                       issue_grant,
                       opts
                     ) do
                  {:ok, entry} ->
                    {Map.put(acc_seen, device_uid, entry), acc_errs, acc_m}

                  :skip ->
                    {acc_seen, acc_errs, acc_m}

                  {:error, reason} ->
                    {acc_seen, [%{profile: profile, device: device, reason: reason} | acc_errs],
                     acc_m}
                end
              end
            end)

          {:error, reason} ->
            Logger.warning(
              "DesiredStateCompiler: target resolution failed for profile #{profile.id}",
              reason: inspect(reason)
            )

            {seen, [%{profile: profile, device: nil, reason: reason} | errs], matched}
        end
      end)

    {targets_by_device, failures} =
      compile_standalone_overrides(
        overrides,
        matched_uids,
        targets_by_device,
        failures,
        iface_by_device,
        actor,
        now,
        ttl_seconds,
        resolve_credential,
        issue_grant,
        opts
      )

    targets =
      targets_by_device
      |> Map.values()
      |> Enum.sort_by(&{&1.pool_id, &1.device_uid})

    {:ok, %{targets: targets, failures: Enum.reverse(failures)}}
  end

  @doc """
  Deterministically merges:
  1. Optional matching `GnmiProfile`
  2. Optional `GnmiDeviceOverride`
  3. Optional gNMI `InterfaceSettings` rows

  Returns `:none`, `{:paused, meta}`, `{:ok, effective_config}`, or `{:error, reason}`.
  """
  @spec merge_effective_config(map() | nil, map() | nil, [map()], keyword()) ::
          :none | {:paused, map()} | {:ok, map()} | {:error, term()}
  def merge_effective_config(profile, override, interface_settings \\ [], opts \\ [])

  def merge_effective_config(nil, nil, _interface_settings, _opts), do: :none

  def merge_effective_config(profile, %{enabled: false} = override, _interface_settings, _opts) do
    {:paused, %{profile: profile, override: override, reason: :override_disabled}}
  end

  def merge_effective_config(profile, override, interface_settings, opts) do
    device_uid =
      Keyword.get(opts, :device_uid) ||
        (override && Map.get(override, :device_uid))

    pool_id =
      present_string(override && Map.get(override, :pool_id)) ||
        present_string(profile && Map.get(profile, :pool_id))

    if is_nil(pool_id) do
      {:error, :missing_pool_id}
    else
      sample_sec =
        override_val(override, :sample_interval_seconds) ||
          profile_val(profile, :sample_interval_seconds) || 10

      heartbeat_sec =
        override_val(override, :heartbeat_interval_seconds) ||
          profile_val(profile, :heartbeat_interval_seconds) || 60

      preset =
        override_val(override, :preset) ||
          profile_val(profile, :preset) || :standard_interface

      {base_subs, base_mappings} =
        base_subs_and_mappings(profile, override, preset, sample_sec, heartbeat_sec)

      base_subs =
        rewrite_subscription_intervals(
          base_subs,
          override_val(override, :sample_interval_seconds),
          override_val(override, :heartbeat_interval_seconds)
        )

      extra_subs =
        override
        |> override_list(:extra_subscriptions)
        |> default_subscription_intervals(
          sample_sec * @ns_per_second,
          heartbeat_sec * @ns_per_second
        )

      extra_mappings = override_list(override, :extra_metric_mappings)

      merged_subs = merge_subscriptions(base_subs, extra_subs)
      merged_mappings = merge_metric_mappings(base_mappings, extra_mappings)

      scope_mode = override_val(override, :interface_scope_mode) || :all

      {final_subs, final_mappings} =
        apply_interface_scope(
          scope_mode,
          merged_subs,
          merged_mappings,
          interface_settings,
          sample_sec,
          heartbeat_sec
        )

      if scope_mode == :selected and final_subs == [] do
        {:paused, %{profile: profile, override: override, reason: :no_enabled_interfaces}}
      else
        require_alpn_h2 =
          case override_val(override, :require_alpn_h2) do
            val when is_boolean(val) -> val
            _ -> profile_bool(profile, :require_alpn_h2, true)
          end

        base_revision =
          max(
            (profile_val(profile, :revision) || 0) + (override_val(override, :revision) || 0),
            1
          )

        payload_profile_id =
          cond do
            not is_nil(profile) -> to_string(Map.fetch!(profile, :id))
            not is_nil(override) -> "override:#{Map.fetch!(override, :id)}"
          end

        payload_profile_name =
          cond do
            not is_nil(profile) -> Map.fetch!(profile, :name)
            is_binary(device_uid) -> "device-override:#{device_uid}"
            true -> "device-override"
          end

        {:ok,
         %{
           id: payload_profile_id,
           name: payload_profile_name,
           profile_id: profile && Map.get(profile, :id),
           override_id: override && Map.get(override, :id),
           pool_id: pool_id,
           partition_id:
             present_string(override_val(override, :partition_id)) ||
               present_string(profile_val(profile, :partition_id)) || "default",
           port: override_val(override, :port) || profile_val(profile, :port) || 6030,
           connection_mode:
             override_val(override, :connection_mode) ||
               profile_val(profile, :connection_mode) || :dial_in,
           tls_mode:
             override_val(override, :tls_mode) ||
               profile_val(profile, :tls_mode) || :verified_tls,
           require_alpn_h2: require_alpn_h2,
           ca_pem_ref:
             present_string(override_val(override, :ca_pem_ref)) ||
               present_string(profile_val(profile, :ca_pem_ref)) || "platform-trust-roots",
           server_name_override:
             present_string(override_val(override, :server_name_override)) ||
               present_string(profile_val(profile, :server_name_override)),
           sample_interval_seconds: sample_sec,
           heartbeat_interval_seconds: heartbeat_sec,
           max_in_flight:
             override_val(override, :max_in_flight) ||
               profile_val(profile, :max_in_flight) || 4,
           preset: preset,
           interface_scope_mode: scope_mode,
           subscriptions: final_subs,
           metric_mappings: final_mappings,
           credential_secret_id: override_val(override, :credential_secret_id),
           credential_rule_id: override_val(override, :credential_rule_id),
           profile_credential_secret_id: profile_val(profile, :credential_secret_id),
           profile_credential_rule_id: profile_val(profile, :credential_rule_id),
           revision: base_revision
         }}
      end
    end
  end

  @doc "Builds a `serviceradar.gnmi.desired_target.v1` JSON map without any raw secret material."
  @spec build_desired_payload(map(), map(), map(), keyword()) :: map()
  def build_desired_payload(profile_or_effective, device, grant, opts \\ []) do
    host = target_host(device)
    port = Map.fetch!(profile_or_effective, :port)
    device_uid = device_field(device, :uid)
    pool_id = Map.fetch!(profile_or_effective, :pool_id)

    partition_id =
      device_field(device, :partition_id) || Map.get(profile_or_effective, :partition_id) ||
        "default"

    connection_mode = normalize_mode(Map.get(profile_or_effective, :connection_mode, :dial_in))
    revision = Keyword.get(opts, :revision) || Map.get(profile_or_effective, :revision, 1)

    %{
      "schema" => @schema_v1,
      "revision" => revision,
      "pool_id" => pool_id,
      "partition_id" => partition_id,
      "device_uid" => device_uid,
      "connection_mode" => connection_mode,
      "endpoint" => format_endpoint(host, port),
      "server_name" => server_name(profile_or_effective, device, host),
      "tunnel_target_id" => if(connection_mode == "dial_out_grpctunnel", do: device_uid),
      "tls" => %{
        "mode" => to_string(Map.get(profile_or_effective, :tls_mode, :verified_tls)),
        "ca_pem_ref" => Map.get(profile_or_effective, :ca_pem_ref, "platform-trust-roots"),
        "require_alpn_h2" => Map.get(profile_or_effective, :require_alpn_h2, true)
      },
      "profile" => %{
        "profile_id" => to_string(Map.fetch!(profile_or_effective, :id)),
        "name" => Map.fetch!(profile_or_effective, :name),
        "preset" => to_string(Map.get(profile_or_effective, :preset, :standard_interface)),
        "subscriptions" => effective_subscriptions(profile_or_effective),
        "metric_mappings" => effective_metric_mappings(profile_or_effective),
        "max_in_flight" => Map.get(profile_or_effective, :max_in_flight, 4)
      },
      "block_id" => DesiredStateBucket.block_for_key(device_uid),
      "enabled" => Keyword.get(opts, :enabled, true),
      "credential_grant" => %{
        "grant_id" => to_string(grant_field(grant, :id)),
        "secret_ref" => grant_field(grant, :secret_ref),
        "purpose" => grant_field(grant, :purpose) || "gnmi_subscribe",
        "expires_at" => iso8601(grant_field(grant, :expires_at)),
        "redeem_subject" => @redeem_subject
      }
    }
  end

  defp merge_and_build_entry(
         profile,
         override,
         iface_settings,
         device,
         actor,
         now,
         ttl_seconds,
         resolve_credential,
         issue_grant,
         opts
       ) do
    device_uid = device_field(device, :uid)

    case merge_effective_config(profile, override, iface_settings, device_uid: device_uid) do
      :none ->
        :skip

      {:paused, _meta} ->
        :skip

      {:ok, effective} ->
        build_merged_target_entry(
          effective,
          profile,
          override,
          device,
          actor,
          now,
          ttl_seconds,
          resolve_credential,
          issue_grant,
          opts
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp compile_standalone_overrides(
         [],
         _matched_uids,
         targets,
         failures,
         _iface_by_device,
         _actor,
         _now,
         _ttl,
         _resolve_cred,
         _issue_grant,
         _opts
       ) do
    {targets, failures}
  end

  defp compile_standalone_overrides(
         overrides,
         matched_uids,
         targets,
         failures,
         iface_by_device,
         actor,
         now,
         ttl_seconds,
         resolve_credential,
         issue_grant,
         opts
       ) do
    overrides
    |> Enum.reject(fn override ->
      uid = device_field(override, :device_uid)
      MapSet.member?(matched_uids, uid) or Map.get(override, :enabled, true) == false
    end)
    |> Enum.reduce({targets, failures}, fn override, {acc_seen, acc_errs} ->
      device_uid = device_field(override, :device_uid)

      with {:ok, device} <- load_single_device(device_uid, opts),
           iface_settings = lookup_interface_settings(iface_by_device, device_uid, actor),
           {:ok, entry} <-
             merge_and_build_entry(
               nil,
               override,
               iface_settings,
               device,
               actor,
               now,
               ttl_seconds,
               resolve_credential,
               issue_grant,
               opts
             ) do
        {Map.put(acc_seen, device_uid, entry), acc_errs}
      else
        :skip ->
          {acc_seen, acc_errs}

        {:error, reason} ->
          {acc_seen,
           [
             %{profile: nil, override: override, device: %{uid: device_uid}, reason: reason}
             | acc_errs
           ]}
      end
    end)
  end

  defp build_merged_target_entry(
         effective,
         profile,
         override,
         device,
         actor,
         now,
         ttl_seconds,
         resolve_credential,
         issue_grant,
         opts
       ) do
    host = target_host(device)
    device_uid = device_field(device, :uid)

    cond do
      is_nil(device_uid) or device_uid == "" ->
        {:error, :missing_device_uid}

      is_nil(host) or host == "" ->
        {:error, :missing_target_host}

      true ->
        endpoint = format_endpoint(host, effective.port)

        cred_context =
          effective
          |> Map.put(:profile, profile)
          |> Map.put(:override, override)

        with {:ok, %{secret_id: secret_id, rule_id: rule_id}} <-
               resolve_credential.(cred_context, device, actor, opts),
             {:ok, grant} <-
               issue_grant.(
                 %{
                   secret_id: secret_id,
                   credential_rule_id: rule_id,
                   grant_type: "gnmi_subscribe",
                   consumer_kind: :gnmi,
                   consumer_id: effective.pool_id,
                   purpose: "gnmi_subscribe",
                   target_kind: "device",
                   target_id: device_uid,
                   agent_id: effective.pool_id,
                   resolution_location: :control_plane,
                   allowed_hosts: [host],
                   allowed_ports: [effective.port],
                   ttl_seconds: ttl_seconds,
                   metadata:
                     maybe_put_metadata(
                       %{
                         "pool_id" => effective.pool_id,
                         "profile_id" => to_string(effective.id),
                         "endpoint" => endpoint
                       },
                       "override_id",
                       effective.override_id
                     )
                 },
                 actor,
                 now,
                 opts
               ) do
          revision = Keyword.get(opts, :revision) || effective.revision
          payload = build_desired_payload(effective, device, grant, revision: revision)
          key = DesiredStateBucket.target_key(effective.pool_id, device_uid)

          {:ok,
           %{
             key: key,
             pool_id: effective.pool_id,
             device_uid: device_uid,
             partition_id: payload["partition_id"],
             endpoint: endpoint,
             server_name: payload["server_name"],
             tunnel_target_id: payload["tunnel_target_id"],
             connection_mode: effective.connection_mode,
             block_id: payload["block_id"],
             revision: payload["revision"],
             profile_id: effective.profile_id,
             override_id: effective.override_id,
             secret_id: secret_id,
             grant: grant,
             payload: payload
           }}
        end
    end
  end

  defp base_subs_and_mappings(profile, override, preset, sample_sec, heartbeat_sec) do
    override_preset = override_val(override, :preset)

    cond do
      not is_nil(override_preset) ->
        defaults =
          Presets.for_preset(override_preset,
            sample_interval_seconds: sample_sec,
            heartbeat_interval_seconds: heartbeat_sec
          )

        {defaults.subscriptions, defaults.metric_mappings}

      not is_nil(profile) ->
        {effective_subscriptions(profile), effective_metric_mappings(profile)}

      true ->
        defaults =
          Presets.for_preset(preset,
            sample_interval_seconds: sample_sec,
            heartbeat_interval_seconds: heartbeat_sec
          )

        {defaults.subscriptions, defaults.metric_mappings}
    end
  end

  defp rewrite_subscription_intervals(subs, nil, nil), do: subs

  defp rewrite_subscription_intervals(subs, sample_sec, heartbeat_sec) do
    Enum.map(subs, fn sub ->
      mode = sub_field(sub, :mode)

      sub
      |> stringify_keys()
      |> maybe_rewrite_sample_ns(mode, sample_sec)
      |> maybe_rewrite_heartbeat_ns(heartbeat_sec)
    end)
  end

  defp maybe_rewrite_sample_ns(sub, "ON_CHANGE", _sample_sec) do
    Map.put(sub, "sample_interval_ns", 0)
  end

  defp maybe_rewrite_sample_ns(sub, _mode, sample_sec) when is_integer(sample_sec) do
    Map.put(sub, "sample_interval_ns", sample_sec * @ns_per_second)
  end

  defp maybe_rewrite_sample_ns(sub, _mode, _sample_sec), do: sub

  defp maybe_rewrite_heartbeat_ns(sub, heartbeat_sec) when is_integer(heartbeat_sec) do
    Map.put(sub, "heartbeat_interval_ns", heartbeat_sec * @ns_per_second)
  end

  defp maybe_rewrite_heartbeat_ns(sub, _heartbeat_sec), do: sub

  defp default_subscription_intervals(subs, sample_ns, heartbeat_ns) do
    Enum.map(subs, fn sub ->
      sub = stringify_keys(sub)
      mode = Map.get(sub, "mode")

      sub
      |> maybe_default_interval(
        "sample_interval_ns",
        if(mode == "ON_CHANGE", do: 0, else: sample_ns)
      )
      |> maybe_default_interval("heartbeat_interval_ns", heartbeat_ns)
    end)
  end

  defp maybe_default_interval(sub, key, default) do
    case Map.get(sub, key) do
      nil -> Map.put(sub, key, default)
      _ -> sub
    end
  end

  defp merge_subscriptions(base_subs, extra_subs) do
    normalized_base = Enum.map(base_subs, &stringify_keys/1)
    normalized_extra = Enum.map(extra_subs, &stringify_keys/1)

    extra_by_key = Map.new(normalized_extra, &{sub_dedup_key(&1), &1})

    updated_base =
      Enum.map(normalized_base, fn sub ->
        Map.get(extra_by_key, sub_dedup_key(sub), sub)
      end)

    base_keys = MapSet.new(updated_base, &sub_dedup_key/1)

    appended_extras =
      normalized_extra
      |> Enum.map(&sub_dedup_key/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(base_keys, &1))
      |> Enum.map(&Map.fetch!(extra_by_key, &1))

    updated_base ++ appended_extras
  end

  defp sub_dedup_key(sub) do
    path = sub |> Map.get("path", "") |> to_string() |> String.trim()
    mode = sub |> Map.get("mode", "SAMPLE") |> to_string() |> String.trim()
    {path, mode}
  end

  defp merge_metric_mappings(base_mappings, extra_mappings) do
    normalized_base = Enum.map(base_mappings, &stringify_keys/1)
    normalized_extra = Enum.map(extra_mappings, &stringify_keys/1)

    extra_by_pattern = Map.new(normalized_extra, &{mapping_dedup_key(&1), &1})

    updated_base =
      Enum.map(normalized_base, fn mapping ->
        Map.get(extra_by_pattern, mapping_dedup_key(mapping), mapping)
      end)

    base_keys = MapSet.new(updated_base, &mapping_dedup_key/1)

    appended_extras =
      normalized_extra
      |> Enum.map(&mapping_dedup_key/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(base_keys, &1))
      |> Enum.map(&Map.fetch!(extra_by_pattern, &1))

    updated_base ++ appended_extras
  end

  defp mapping_dedup_key(mapping) do
    mapping |> Map.get("gnmi_path_pattern", "") |> to_string() |> String.trim()
  end

  defp apply_interface_scope(:all, subs, mappings, _iface_settings, _sample_sec, _heartbeat_sec) do
    {subs, mappings}
  end

  defp apply_interface_scope(:selected, subs, mappings, iface_settings, sample_sec, heartbeat_sec) do
    {wildcard_subs, other_subs} = Enum.split_with(subs, &wildcard_interface_sub?/1)

    {counters_sample_ns, counters_hb_ns} =
      wildcard_interval(
        wildcard_subs,
        "counters",
        sample_sec * @ns_per_second,
        heartbeat_sec * @ns_per_second
      )

    {mtu_sample_ns, mtu_hb_ns} =
      wildcard_interval(
        wildcard_subs,
        "mtu",
        sample_sec * @ns_per_second,
        heartbeat_sec * @ns_per_second
      )

    {_oper_sample_ns, oper_hb_ns} =
      wildcard_interval(
        wildcard_subs,
        "oper-status",
        0,
        heartbeat_sec * @ns_per_second
      )

    enabled_ifaces =
      iface_settings
      |> List.wrap()
      |> Enum.filter(&gnmi_interface_setting?/1)
      |> Enum.filter(&(Map.get(&1, :metrics_enabled) == true))
      |> Enum.map(fn row ->
        uid = Map.get(row, :interface_uid) || Map.get(row, "interface_uid") || ""

        counters =
          normalize_selected_counters(
            Map.get(row, :metrics_selected) || Map.get(row, "metrics_selected")
          )

        {interface_name_from_uid(uid), counters}
      end)
      |> Enum.filter(fn {name, counters} -> name != "" and counters != [] end)
      |> Enum.sort_by(fn {name, _counters} -> name end)

    keyed_subs =
      Enum.flat_map(enabled_ifaces, fn {if_name, counters} ->
        counter_set = MapSet.new(counters)
        want_counters? = Enum.any?(@interface_counter_keys, &MapSet.member?(counter_set, &1))
        want_mtu? = MapSet.member?(counter_set, "mtu")
        want_oper? = MapSet.member?(counter_set, "oper_status")

        []
        |> maybe_append_sub(want_counters?, %{
          "path" => "/interfaces/interface[name=#{if_name}]/state/counters",
          "mode" => "SAMPLE",
          "sample_interval_ns" => counters_sample_ns,
          "heartbeat_interval_ns" => counters_hb_ns
        })
        |> maybe_append_sub(want_mtu?, %{
          "path" => "/interfaces/interface[name=#{if_name}]/state/mtu",
          "mode" => "SAMPLE",
          "sample_interval_ns" => mtu_sample_ns,
          "heartbeat_interval_ns" => mtu_hb_ns
        })
        |> maybe_append_sub(want_oper?, %{
          "path" => "/interfaces/interface[name=#{if_name}]/state/oper-status",
          "mode" => "ON_CHANGE",
          "sample_interval_ns" => 0,
          "heartbeat_interval_ns" => oper_hb_ns
        })
        |> Enum.reverse()
      end)

    selected_union =
      enabled_ifaces
      |> Enum.flat_map(fn {_name, counters} -> counters end)
      |> MapSet.new()

    filtered_mappings =
      Enum.filter(mappings, &keep_mapping_for_selected_counters?(&1, selected_union))

    {merge_subscriptions(other_subs, keyed_subs), filtered_mappings}
  end

  defp maybe_append_sub(acc, true, sub), do: [sub | acc]
  defp maybe_append_sub(acc, false, _sub), do: acc

  defp wildcard_interface_sub?(sub) do
    path =
      sub
      |> sub_field(:path)
      |> to_string()
      |> strip_openconfig_origin()

    String.starts_with?(path, "/interfaces/interface[name=*]/state/")
  end

  defp wildcard_interval(wildcard_subs, leaf, default_sample_ns, default_hb_ns) do
    match =
      Enum.find(wildcard_subs, fn sub ->
        path = sub |> sub_field(:path) |> to_string() |> strip_openconfig_origin()
        String.starts_with?(path, "/interfaces/interface[name=*]/state/#{leaf}")
      end)

    case match do
      nil ->
        {default_sample_ns, default_hb_ns}

      sub ->
        sample =
          Map.get(sub, "sample_interval_ns") || Map.get(sub, :sample_interval_ns) ||
            default_sample_ns

        hb =
          Map.get(sub, "heartbeat_interval_ns") || Map.get(sub, :heartbeat_interval_ns) ||
            default_hb_ns

        {sample, hb}
    end
  end

  defp strip_openconfig_origin("openconfig:" <> rest), do: rest
  defp strip_openconfig_origin(path), do: path

  defp gnmi_interface_setting?(row) when is_map(row) do
    source = Map.get(row, :metric_source) || Map.get(row, "metric_source")
    uid = Map.get(row, :interface_uid) || Map.get(row, "interface_uid") || ""
    source in [:gnmi, "gnmi"] or (is_binary(uid) and String.starts_with?(uid, "gnmi:"))
  end

  defp gnmi_interface_setting?(_), do: false

  defp normalize_selected_counters(list) when is_list(list) do
    list
    |> Enum.map(fn item ->
      key = item |> to_string() |> String.trim()
      Map.get(@counter_metric_to_key, key)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_selected_counters(_), do: []

  defp keep_mapping_for_selected_counters?(mapping, selected_union) do
    pattern =
      mapping
      |> Map.get("gnmi_path_pattern", Map.get(mapping, :gnmi_path_pattern, ""))
      |> to_string()
      |> strip_openconfig_origin()

    if String.starts_with?(pattern, "/interfaces/interface/state/") do
      metric_name = Map.get(mapping, "metric_name") || Map.get(mapping, :metric_name)
      event_kind = Map.get(mapping, "event_kind") || Map.get(mapping, :event_kind)

      cond do
        event_kind == "interface_oper_status" ->
          MapSet.member?(selected_union, "oper_status")

        is_binary(metric_name) ->
          case Map.get(@metric_name_to_counter, metric_name) do
            nil -> MapSet.size(selected_union) > 0
            counter -> MapSet.member?(selected_union, counter)
          end

        true ->
          MapSet.size(selected_union) > 0
      end
    else
      true
    end
  end

  defp compute_device_revision(effective, existing_assignments, bump_revision?) do
    base_rev = max(effective.revision || 1, 1)

    max_existing =
      existing_assignments
      |> Enum.map(&(Map.get(&1, :revision) || 0))
      |> Enum.max(fn -> 0 end)

    if bump_revision? and existing_assignments != [] do
      max(base_rev, max_existing + 1)
    else
      max(base_rev, max_existing)
    end
  end

  defp retire_device_assignments(
         existing_assignments,
         keep_pool_id,
         device_uid,
         actor,
         now,
         kv_delete,
         retire_assignment
       ) do
    stale =
      Enum.reject(existing_assignments, fn assignment ->
        not is_nil(keep_pool_id) and assignment.pool_id == keep_pool_id
      end)

    stale
    |> Enum.filter(&active_assignment?/1)
    |> Enum.reduce([], fn assignment, acc_pools ->
      key = DesiredStateBucket.target_key(assignment.pool_id, device_uid)
      _ = kv_delete.(key)
      _ = retire_assignment.(assignment, now, actor)
      [assignment.pool_id | acc_pools]
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp active_assignment?(assignment) do
    Map.get(assignment, :enabled, false) == true and
      Map.get(assignment, :sync_status) not in [:disabled]
  end

  defp update_pool_metas([], _actor, _now, _kv_put, _opts), do: :ok

  defp update_pool_metas(pool_ids, actor, now, kv_put, opts) do
    count_fun = Keyword.get(opts, :pool_active_count, &default_pool_active_count/2)

    Enum.each(pool_ids, fn pool_id ->
      count = count_fun.(pool_id, actor)

      meta =
        Jason.encode!(%{
          "schema" => @pool_meta_schema_v1,
          "pool_id" => pool_id,
          "active_targets" => count,
          "updated_at" => DateTime.to_iso8601(now)
        })

      _ = kv_put.(DesiredStateBucket.pool_meta_key(pool_id), meta)
    end)
  end

  defp default_pool_active_count(pool_id, actor) do
    GnmiTargetAssignment
    |> Ash.Query.for_read(:for_pool, %{pool_id: pool_id}, actor: actor)
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, list} -> length(list)
      _ -> 0
    end
  end

  defp encode_payload_checked(payload, opts) do
    max_bytes = Keyword.get(opts, :max_payload_bytes, @default_max_payload_bytes)
    json = Jason.encode!(payload)

    if byte_size(json) > max_bytes do
      {:error, :desired_target_payload_too_large}
    else
      {:ok, json}
    end
  end

  defp publish_and_sync(compiled, actor, now, kv_put, kv_delete, kv_keys, opts) do
    upsert_assignment = Keyword.get(opts, :upsert_assignment, &default_upsert_assignment/3)
    retire_assignment = Keyword.get(opts, :retire_assignment, &default_retire_assignment/3)

    {published_count, publish_failures, pool_counts} =
      Enum.reduce(compiled.targets, {0, 0, %{}}, fn entry, {pub_acc, fail_acc, pools_acc} ->
        case encode_payload_checked(entry.payload, opts) do
          {:ok, json} ->
            case upsert_assignment.(entry, now, actor) do
              {:ok, _assignment} ->
                case kv_put.(entry.key, json) do
                  :ok ->
                    {pub_acc + 1, fail_acc, Map.update(pools_acc, entry.pool_id, 1, &(&1 + 1))}

                  {:error, reason} ->
                    Logger.warning("DesiredStateCompiler: KV put failed for #{entry.key}",
                      reason: inspect(reason)
                    )

                    {pub_acc, fail_acc + 1, pools_acc}
                end

              {:error, reason} ->
                Logger.warning("DesiredStateCompiler: assignment upsert failed for #{entry.key}",
                  reason: inspect(reason)
                )

                {pub_acc, fail_acc + 1, pools_acc}
            end

          {:error, reason} ->
            Logger.warning("DesiredStateCompiler: payload too large for #{entry.key}",
              reason: inspect(reason)
            )

            {pub_acc, fail_acc + 1, pools_acc}
        end
      end)

    Enum.each(compiled.failures, fn
      %{profile: profile, device: %{} = device, reason: reason} when not is_nil(profile) ->
        record_failure_assignment(profile, device, reason, now, actor, opts)

      _ ->
        :ok
    end)

    Enum.each(pool_counts, fn {pool_id, count} ->
      meta =
        Jason.encode!(%{
          "schema" => @pool_meta_schema_v1,
          "pool_id" => pool_id,
          "active_targets" => count,
          "updated_at" => DateTime.to_iso8601(now)
        })

      _ = kv_put.(DesiredStateBucket.pool_meta_key(pool_id), meta)
    end)

    retired_count =
      retire_stale_targets(
        compiled.targets,
        actor,
        now,
        kv_keys,
        kv_delete,
        retire_assignment,
        opts
      )

    {:ok,
     %{
       published: published_count,
       retired: retired_count,
       failed: length(compiled.failures) + publish_failures,
       pools: pool_counts |> Map.keys() |> Enum.sort()
     }}
  end

  defp retire_stale_targets(
         active_targets,
         actor,
         now,
         kv_keys,
         kv_delete,
         retire_assignment,
         opts
       ) do
    active_keys = MapSet.new(active_targets, & &1.key)
    active_pairs = MapSet.new(active_targets, &{&1.pool_id, &1.device_uid})

    kv_retired =
      case kv_keys.() do
        {:ok, keys} ->
          keys
          |> Enum.filter(&target_kv_key?/1)
          |> Enum.reject(&MapSet.member?(active_keys, &1))
          |> Enum.count(fn stale_key -> kv_delete.(stale_key) == :ok end)

        _ ->
          0
      end

    list_assignments = Keyword.get(opts, :list_assignments, &default_list_active_assignments/1)

    db_retired =
      case list_assignments.(actor) do
        {:ok, assignments} ->
          assignments
          |> Enum.reject(&MapSet.member?(active_pairs, {&1.pool_id, &1.device_uid}))
          |> Enum.count(fn assignment -> retire_assignment.(assignment, now, actor) == :ok end)

        _ ->
          0
      end

    max(kv_retired, db_retired)
  end

  defp find_matching_profile(profiles, device, device_uid, actor, opts) do
    resolve_targets = Keyword.get(opts, :resolve_targets)

    profiles
    |> Enum.filter(&(Map.get(&1, :enabled, true) == true))
    |> Enum.find(fn profile ->
      if is_function(resolve_targets, 3) do
        case resolve_targets.(profile, actor, opts) do
          {:ok, devices} -> Enum.any?(devices, &(device_field(&1, :uid) == device_uid))
          _ -> false
        end
      else
        profile_matches_device?(profile, device, device_uid, actor)
      end
    end)
  end

  defp profile_matches_device?(profile, _device, device_uid, actor) do
    query_str = String.trim(profile.target_query || "in:devices")

    if query_str == "in:devices" do
      true
    else
      with {:ok, ast} <- SRQLAst.parse(query_str),
           filters = SRQLDeviceMatcher.extract_filters(ast),
           {:ok, matched} <- SRQLDeviceMatcher.matching_uids(filters, [device_uid], actor, []) do
        MapSet.member?(matched, device_uid)
      else
        _ -> false
      end
    end
  end

  defp load_enabled_profiles(actor, opts) do
    case Keyword.get(opts, :profiles) do
      profiles when is_list(profiles) ->
        {:ok, profiles}

      nil ->
        GnmiProfile
        |> Ash.Query.for_read(:enabled_profiles, %{}, actor: actor)
        |> Ash.read(actor: actor)
    end
  end

  defp load_overrides(actor, opts) do
    case Keyword.get(opts, :overrides) do
      overrides when is_list(overrides) ->
        {:ok, overrides}

      nil ->
        if Process.whereis(Repo) do
          GnmiDeviceOverride
          |> Ash.Query.for_read(:read, %{}, actor: actor)
          |> Ash.read(actor: actor)
        else
          {:ok, []}
        end
    end
  end

  defp load_override_for_device(device_uid, actor, opts) do
    case Keyword.fetch(opts, :override) do
      {:ok, override} ->
        {:ok, override}

      :error ->
        if Process.whereis(Repo) do
          GnmiDeviceOverride.get_by_device_uid(device_uid,
            actor: actor,
            not_found_error?: false
          )
        else
          {:ok, nil}
        end
    end
  end

  defp load_interface_settings_for_device(device_uid, actor, opts) do
    case Keyword.fetch(opts, :interface_settings) do
      {:ok, list} when is_list(list) ->
        {:ok, list}

      :error ->
        if Process.whereis(Repo) do
          InterfaceSettings
          |> Ash.Query.for_read(:by_device, %{device_id: device_uid}, actor: actor)
          |> Ash.read(actor: actor)
        else
          {:ok, []}
        end
    end
  end

  defp lookup_interface_settings(iface_by_device, device_uid, actor) do
    case Map.fetch(iface_by_device, device_uid) do
      {:ok, list} when is_list(list) ->
        list

      :error ->
        if Process.whereis(Repo) do
          InterfaceSettings
          |> Ash.Query.for_read(:by_device, %{device_id: device_uid}, actor: actor)
          |> Ash.read(actor: actor)
          |> case do
            {:ok, list} -> list
            _ -> []
          end
        else
          []
        end
    end
  end

  defp load_device_assignments(device_uid, actor, opts) do
    case Keyword.get(opts, :list_device_assignments) do
      fun when is_function(fun, 2) ->
        fun.(device_uid, actor)

      nil ->
        GnmiTargetAssignment.list_for_device(device_uid, actor: actor)
    end
  end

  defp load_single_device(device_uid, opts) do
    case Keyword.fetch(opts, :device) do
      {:ok, %{} = device} ->
        {:ok, device}

      {:ok, nil} ->
        {:error, :device_not_found}

      :error ->
        if Process.whereis(Repo) do
          device =
            Repo.one(
              from(d in Device,
                where: d.uid == ^device_uid and is_nil(d.deleted_at),
                limit: 1,
                select: %{
                  uid: d.uid,
                  ip: d.ip,
                  hostname: d.hostname,
                  name: d.name,
                  partition_id: fragment("COALESCE(?->>'partition', 'default')", d.metadata)
                }
              )
            )

          if device, do: {:ok, device}, else: {:error, :device_not_found}
        else
          {:error, :repo_unavailable}
        end
    end
  end

  defp default_resolve_targets(profile, actor, _opts) do
    query_str = String.trim(profile.target_query || "in:devices")

    with {:ok, ast} <- SRQLAst.parse(query_str) do
      filters = SRQLDeviceMatcher.extract_filters(ast)
      load_matching_devices(filters, actor)
    end
  end

  defp load_matching_devices(filters, actor) do
    if Process.whereis(Repo) do
      candidate_uids =
        Repo.all(
          from(d in Device,
            where: is_nil(d.deleted_at) and d.is_available != false,
            select: d.uid,
            limit: ^@device_page_size
          )
        )

      case candidate_uids do
        [] ->
          {:ok, []}

        uids ->
          with {:ok, matched_set} <-
                 SRQLDeviceMatcher.matching_uids(filters, uids, actor,
                   log_prefix: "GnmiDesiredStateCompiler"
                 ) do
            matched_list = MapSet.to_list(matched_set)

            devices =
              Repo.all(
                from(d in Device,
                  where: d.uid in ^matched_list and is_nil(d.deleted_at),
                  select: %{
                    uid: d.uid,
                    ip: d.ip,
                    hostname: d.hostname,
                    name: d.name,
                    partition_id: fragment("COALESCE(?->>'partition', 'default')", d.metadata)
                  }
                )
              )

            {:ok, devices}
          end
      end
    else
      {:error, :repo_unavailable}
    end
  end

  defp default_resolve_credential(cred_context, device, actor, _opts) do
    override_secret = Map.get(cred_context, :credential_secret_id)
    override_rule = Map.get(cred_context, :credential_rule_id)
    profile_secret = Map.get(cred_context, :profile_credential_secret_id)
    profile_rule = Map.get(cred_context, :profile_credential_rule_id)

    cond do
      is_binary(override_secret) ->
        {:ok, %{secret_id: override_secret, rule_id: override_rule}}

      is_binary(override_rule) ->
        lookup_enabled_rule(override_rule, actor)

      is_binary(profile_secret) ->
        {:ok, %{secret_id: profile_secret, rule_id: profile_rule}}

      is_binary(profile_rule) ->
        lookup_enabled_rule(profile_rule, actor)

      true ->
        resolve_rule_for_device(cred_context, device, actor)
    end
  end

  defp lookup_enabled_rule(rule_id, actor) do
    case NetworkCredentialRule.get_by_id(rule_id, actor: actor) do
      {:ok, %{enabled: true, secret_id: secret_id, id: id}} ->
        {:ok, %{secret_id: secret_id, rule_id: id}}

      _ ->
        {:error, :credential_rule_unavailable}
    end
  end

  defp resolve_rule_for_device(profile_or_effective, device, actor) do
    device_uid = device_field(device, :uid)

    partition_id =
      device_field(device, :partition_id) || profile_or_effective.partition_id || "default"

    scopes = [
      {:device, device_uid},
      {:pool, profile_or_effective.pool_id},
      {:partition, partition_id}
    ]

    rules =
      scopes
      |> Enum.flat_map(fn {scope_type, scope_value} ->
        case NetworkCredentialRule.list_enabled_for_scope("gnmi", scope_type, scope_value,
               actor: actor
             ) do
          {:ok, list} -> list
          _ -> []
        end
      end)
      |> Enum.sort_by(&{&1.priority, &1.inserted_at})

    matched =
      Enum.find(rules, fn rule ->
        rule_matches_device?(rule, device_uid, actor)
      end)

    case matched do
      %{secret_id: secret_id, id: rule_id} ->
        {:ok, %{secret_id: secret_id, rule_id: rule_id}}

      nil ->
        {:error, :missing_gnmi_credential}
    end
  end

  defp rule_matches_device?(rule, device_uid, actor) do
    query = String.trim(rule.target_query || "in:devices")

    if query == "in:devices" do
      true
    else
      with {:ok, ast} <- SRQLAst.parse(query),
           filters = SRQLDeviceMatcher.extract_filters(ast),
           {:ok, matched} <- SRQLDeviceMatcher.matching_uids(filters, [device_uid], actor, []) do
        MapSet.member?(matched, device_uid)
      else
        _ -> false
      end
    end
  end

  defp default_issue_grant(grant_attrs, actor, now, opts) do
    ttl = Keyword.get(opts, :grant_ttl_seconds, @default_grant_ttl_seconds)
    # Proactive renewal: renew when <= 50% TTL remains
    min_remaining = max(div(ttl, 2), 1)

    CredentialBrokerGrant.reuse_or_issue(grant_attrs,
      actor: actor,
      now: now,
      min_remaining_seconds: min_remaining
    )
  end

  defp default_upsert_assignment(entry, now, actor) do
    case reconcile_existing_assignment(entry, now, actor) do
      {:ok, [updated]} ->
        {:ok, updated}

      {:ok, []} ->
        insert_or_reconcile_assignment(entry, now, actor)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reconcile_existing_assignment(entry, now, actor) do
    attrs = %{
      profile_id: entry.profile_id,
      override_id: entry.override_id,
      partition_id: entry.partition_id,
      endpoint: entry.endpoint,
      server_name: entry.server_name,
      tunnel_target_id: entry.tunnel_target_id,
      connection_mode: entry.connection_mode,
      block_id: entry.block_id,
      revision: entry.revision,
      credential_secret_id: entry.secret_id,
      credential_grant_id: grant_field(entry.grant, :id),
      grant_expires_at: grant_field(entry.grant, :expires_at),
      reconciled_at: now
    }

    GnmiTargetAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(pool_id == ^entry.pool_id and device_uid == ^entry.device_uid)
    |> Ash.bulk_update(:reconcile_compiled, attrs,
      actor: actor,
      strategy: :atomic,
      return_records?: true,
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success, records: records} ->
        {:ok, records}

      %Ash.BulkResult{errors: errors} ->
        {:error, errors}
    end
  end

  defp insert_or_reconcile_assignment(entry, now, actor) do
    grant_id = grant_field(entry.grant, :id)

    attrs = %{
      profile_id: entry.profile_id,
      override_id: entry.override_id,
      device_uid: entry.device_uid,
      pool_id: entry.pool_id,
      partition_id: entry.partition_id,
      endpoint: entry.endpoint,
      server_name: entry.server_name,
      tunnel_target_id: entry.tunnel_target_id,
      connection_mode: entry.connection_mode,
      block_id: entry.block_id,
      revision: entry.revision,
      enabled: true,
      credential_secret_id: entry.secret_id,
      credential_grant_id: grant_id,
      grant_expires_at: grant_field(entry.grant, :expires_at),
      sync_status: :pending,
      last_update_at: now,
      redacted_error: nil
    }

    case GnmiTargetAssignment.insert_compiled_if_absent(attrs, actor: actor) do
      {:ok, inserted} ->
        same_timestamp? =
          match?(%DateTime{}, inserted.last_update_at) and
            DateTime.compare(inserted.last_update_at, now) == :eq

        if same_timestamp? and inserted.profile_id == entry.profile_id and
             inserted.override_id == entry.override_id and
             inserted.credential_grant_id == grant_id do
          {:ok, inserted}
        else
          case reconcile_existing_assignment(entry, now, actor) do
            {:ok, [updated]} -> {:ok, updated}
            {:ok, []} -> {:ok, inserted}
            {:error, reason} -> {:error, reason}
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record_failure_assignment(profile, device, reason, now, actor, opts) do
    if Keyword.get(opts, :persist_failures?, true) and Process.whereis(Repo) do
      device_uid = device_field(device, :uid)
      host = target_host(device) || "unknown"
      endpoint = format_endpoint(host, profile.port)

      if is_binary(device_uid) and device_uid != "" do
        _ =
          GnmiTargetAssignment.upsert_compiled(
            %{
              profile_id: profile.id,
              device_uid: device_uid,
              pool_id: profile.pool_id,
              partition_id:
                device_field(device, :partition_id) || profile.partition_id || "default",
              endpoint: endpoint,
              server_name: server_name(profile, device, host),
              connection_mode: profile.connection_mode,
              block_id: DesiredStateBucket.block_for_key(device_uid),
              revision: profile.revision,
              enabled: true,
              sync_status: :failed,
              last_update_at: now,
              redacted_error: format_redacted_error(reason)
            },
            actor: actor
          )
      end
    end
  end

  defp default_list_active_assignments(actor) do
    GnmiTargetAssignment
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: actor)
  end

  defp default_retire_assignment(assignment, now, actor) do
    assignment
    |> Ash.Changeset.for_update(
      :record_sync_status,
      %{enabled: false, sync_status: :disabled, last_update_at: now},
      actor: actor
    )
    |> Ash.update(actor: actor)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp effective_subscriptions(profile) do
    subs = Map.get(profile, :subscriptions) || []

    if subs == [] do
      Presets.for_preset(
        Map.get(profile, :preset, :standard_interface),
        sample_interval_seconds: Map.get(profile, :sample_interval_seconds, 10),
        heartbeat_interval_seconds: Map.get(profile, :heartbeat_interval_seconds, 60)
      ).subscriptions
    else
      subs
    end
  end

  defp effective_metric_mappings(profile) do
    mappings = Map.get(profile, :metric_mappings) || []

    if mappings == [] do
      Presets.for_preset(Map.get(profile, :preset, :standard_interface)).metric_mappings
    else
      mappings
    end
  end

  defp target_kv_key?(key) when is_binary(key) do
    String.starts_with?(key, "pool.") and String.contains?(key, ".target.")
  end

  defp target_host(device) do
    ip = device_field(device, :ip)
    hostname = device_field(device, :hostname)

    cond do
      is_binary(ip) and String.trim(ip) != "" -> String.trim(ip)
      is_binary(hostname) and String.trim(hostname) != "" -> String.trim(hostname)
      true -> nil
    end
  end

  defp format_endpoint(host, port) do
    if String.contains?(host, ":") and not String.starts_with?(host, "[") do
      "[#{host}]:#{port}"
    else
      "#{host}:#{port}"
    end
  end

  defp server_name(profile, device, host) do
    override = Map.get(profile, :server_name_override)
    hostname = device_field(device, :hostname)

    cond do
      is_binary(override) and String.trim(override) != "" -> String.trim(override)
      is_binary(hostname) and String.trim(hostname) != "" -> String.trim(hostname)
      true -> host
    end
  end

  defp normalize_mode(mode) when is_atom(mode), do: Atom.to_string(mode)
  defp normalize_mode(mode) when is_binary(mode), do: mode
  defp normalize_mode(_), do: "dial_in"

  defp override_val(nil, _key), do: nil
  defp override_val(override, key), do: Map.get(override, key)

  defp override_list(nil, _key), do: []
  defp override_list(override, key), do: List.wrap(Map.get(override, key))

  defp profile_val(nil, _key), do: nil
  defp profile_val(profile, key), do: Map.get(profile, key)

  defp profile_bool(nil, _key, default), do: default

  defp profile_bool(profile, key, default) do
    case Map.get(profile, key) do
      val when is_boolean(val) -> val
      _ -> default
    end
  end

  defp sub_field(sub, key) when is_map(sub) do
    Map.get(sub, Atom.to_string(key)) || Map.get(sub, key)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_), do: nil

  defp maybe_put_metadata(map, _key, nil), do: map
  defp maybe_put_metadata(map, key, value), do: Map.put(map, key, to_string(value))

  defp device_field(device, key) when is_map(device) do
    Map.get(device, key) || Map.get(device, Atom.to_string(key))
  end

  defp grant_field(grant, key) when is_map(grant) do
    Map.get(grant, key) || Map.get(grant, Atom.to_string(key))
  end

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso8601(val) when is_binary(val), do: val
  defp iso8601(_), do: nil

  defp format_redacted_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_redacted_error({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp format_redacted_error(_), do: "desired_state_compile_failed"
end
