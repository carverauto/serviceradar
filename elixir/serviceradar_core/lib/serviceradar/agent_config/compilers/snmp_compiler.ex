defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompiler do
  @moduledoc """
  Compiler for SNMP configurations.

  Transforms SNMPProfile Ash resources into agent-consumable SNMP
  configuration format using SRQL-based targeting.

  ## New Architecture (v2)

  SNMP profiles now use SRQL queries to dynamically target devices from inventory:
  1. Execute target_query (SRQL) to find matching interfaces/devices
  2. Load OIDs from profile's oid_template_ids
  3. For agent-specific compiles, group query and explicit targets by polling
     host and select an owner with `target_owner_agent/3`.
  4. Resolve credentials and build configs for the selected targets.

  ## Resolution Order

  When resolving which profile applies to a device:
  1. SRQL targeting profiles (ordered by priority, highest first)
  2. Default profile (fallback)

  ## Output Format

  The default `:legacy` config contains the SNMP payload below plus a deterministic
  `config_hash` computed by `config_hash/1`, including for disabled configs.
  The hash is internal cache/version metadata and is not a proto SNMPConfig field.

  Compilation accepts `:format` (or its alias `:snmp_format`) with values
  `:legacy` and `:shared_oids_v1`; `:format` takes precedence when both are set.
  The shared representation is described by `shared_oids_document/1`.
  When no enabled profile resolves, compilation still returns the legacy-shaped
  disabled config regardless of the requested format.

      %{
        "enabled" => true,
        "profile_id" => "uuid",
        "profile_name" => "Core Network Monitoring",
        "targets" => [
          %{
            "id" => "device-uid",
            "name" => "Core Router 1",
            "host" => "192.168.1.1",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => [
              %{
                "oid" => ".1.3.6.1.2.1.2.2.1.10",
                "name" => "ifInOctets",
                "data_type" => "counter",
                "scale" => 1.0,
                "delta" => true
              }
            ]
          }
        ]
      }
  """

  @behaviour ServiceRadar.AgentConfig.Compiler

  # Mirrors maxTargetNameLength in go/pkg/agent/snmp/config.go. A name over the
  # bound is rejected by the agent, so it is enforced here where the name is
  # built rather than discovered at the far end.
  alias Ash.Error.Invalid
  alias Ash.Page.Keyset
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compiler
  alias ServiceRadar.AgentConfig.Compilers.TargetedProfileResolver
  alias ServiceRadar.AgentConfig.WarningLedger
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent, as: InfrastructureAgent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.MissingOIDs
  alias ServiceRadar.SNMPProfiles.ProtocolFormatter
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget
  alias ServiceRadar.SNMPProfiles.SrqlTargetResolver
  alias ServiceRadar.SNMPProfiles.TargetLimit
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher
  alias ServiceRadar.SRQLQuery

  require Ash.Query
  require Logger

  @max_target_name_length 128

  # A target query can match the whole inventory, and a compile runs inside a
  # heap-capped invalidation worker. Devices are therefore read one page at a
  # time with only these columns, and a page is released before the next one is
  # read, so the live rows never exceed one page whatever the inventory size.
  # Everything looked up for a device (its polling host, its credentials) is
  # read for the whole page at once, so a page costs a fixed number of queries.
  @target_device_fields [:uid, :name, :hostname, :ip, :management_device_id, :agent_id]
  @target_device_page_size 250

  @impl true
  def config_type, do: :snmp

  @impl true
  def source_resources do
    [SNMPProfile, SNMPOIDTemplate, SNMPTarget, SNMPOIDConfig, Device]
  end

  @impl true
  def compile(partition, agent_id, opts \\ []) do
    if repo_ready?() do
      do_compile(partition, agent_id, opts)
    else
      {:error, :repo_unavailable}
    end
  rescue
    e ->
      Logger.error("SNMPCompiler: error compiling config - #{inspect(e)}")
      {:error, {:compilation_error, e}}
  end

  defp do_compile(partition, agent_id, opts) do
    # DB connection's search_path determines the schema
    actor = opts[:actor] || SystemActor.system(:snmp_compiler)
    device_uid = opts[:device_uid]
    format = resolve_format_opt(opts)

    with :ok <- validate_format(format) do
      # Resolve the profile for this agent/device.
      #
      # agent_id gates *profile selection*: when a profile pins agent_ids, only
      # the listed agents resolve it; everyone else falls through to disabled
      # config below. When agent_ids is empty, behavior is unchanged (legacy
      # target_query + is_default fallback).
      case fetch_profile(device_uid, agent_id, actor) do
        {:ok, %{enabled: true} = profile} ->
          case compile_profile(profile, actor,
                 agent_id: agent_id,
                 partition: partition,
                 format: format
               ) do
            {:ok, config} ->
              publish_duplicate_polling_warning(profile, config, agent_id: agent_id)
              {:ok, config}

            {:error, reason} ->
              # A failed target, template, or profile-target read is not an empty
              # config. ConfigServer caches every {:ok, _}, so returning one here
              # would make agents poll nothing until the next :snmp invalidation.
              Logger.error("SNMPCompiler: failed to compile profile - #{inspect(reason)}")
              {:error, reason}
          end

        {:ok, _no_enabled_profile} ->
          # Return disabled config if no profile found or profile is disabled
          {:ok, disabled_config()}

        # A failed profile read is not "no profile": returning the disabled
        # config here would be cached by ConfigServer as this agent's SNMP config.
        {:error, reason} ->
          {:error, {:profile_resolution_failed, reason}}
      end
    end
  end

  @impl true
  def validate(config) when is_map(config) do
    cond do
      not Map.has_key?(config, "enabled") ->
        {:error, "Config missing 'enabled' key"}

      config["enabled"] and not Map.has_key?(config, "targets") ->
        {:error, "Config missing 'targets' key"}

      true ->
        :ok
    end
  end

  @doc """
  Resolves the SNMP profile for a device using SRQL targeting.

  Resolution order:
  1. SRQL targeting profiles (ordered by priority, highest first)
  2. Default profile

  Returns the matching SNMPProfile, or nil when no profile matches or the
  profiles could not be read (`compile/3` treats the latter as an error).

  `agent_id` gates which profiles apply: a profile that pins `agent_ids` is only
  a candidate for the listed agents. An empty `agent_ids` keeps legacy behavior
  (the profile applies to all agents and `target_query`/`is_default` decide).
  """
  @spec resolve_profile(String.t() | nil, String.t() | nil, map()) :: SNMPProfile.t() | nil
  def resolve_profile(device_uid, agent_id, actor) do
    if repo_ready?() do
      case fetch_profile(device_uid, agent_id, actor) do
        {:ok, profile} ->
          profile

        {:error, reason} ->
          Logger.warning("SNMPCompiler: profile resolution failed - #{inspect(reason)}")
          nil
      end
    end
  end

  @doc """
  The profile `compile/3` compiles for an agent, given the device hosting it,
  as `{:ok, profile | nil}`; a failed read is `{:error, reason}` rather than
  `nil`, unlike `resolve_profile/3`.
  """
  @spec fetch_profile(String.t() | nil, String.t() | nil, map()) ::
          {:ok, SNMPProfile.t() | nil} | {:error, term()}
  def fetch_profile(device_uid, agent_id, actor) do
    TargetedProfileResolver.resolve(device_uid, actor,
      resolver: fn device_uid, actor ->
        SrqlTargetResolver.resolve_for_device(device_uid, agent_id, actor)
      end,
      default_resolver: fn actor -> get_default_profile(agent_id, actor) end,
      log_prefix: "SNMPCompiler"
    )
  end

  @doc """
  Finds the reporter and every profile poller consuming a device's SNMP config.

  Query matching uses the compiler's own filters, restricted to this device.
  Unknown ownership and legacy profiles applying to all agents retain a fleet push.
  """
  @spec affected_agents_for_device(String.t()) :: [String.t()] | :all_online
  def affected_agents_for_device(device_uid) do
    if repo_ready?() do
      do_affected_agents_for_device(device_uid)
    else
      :all_online
    end
  end

  defp do_affected_agents_for_device(device_uid) do
    actor = SystemActor.system(:snmp_config_invalidation)

    with {:ok, %Device{} = device} <- Device.get_by_uid(device_uid, false, actor: actor),
         {:ok, polling_hosts} <- resolve_polling_hosts([device], actor) do
      polling_host = Map.fetch!(polling_hosts, device.uid)

      interface_hosts =
        Interface
        |> Ash.Query.filter(device_id == ^device_uid)
        |> Ash.Query.sort([:timestamp, :device_id, :interface_uid])
        |> Page.stream!(actor: actor, allow_stream_with: :offset)
        |> Enum.map(& &1.device_ip)

      alias_hosts =
        DeviceAliasState
        |> Ash.Query.for_read(:read, %{}, actor: actor)
        |> Ash.Query.filter(
          device_id == ^device_uid and alias_type == :ip and state in [:confirmed, :updated]
        )
        |> Ash.Query.select([:alias_value])
        |> Ash.read!(actor: actor)
        |> Enum.map(& &1.alias_value)

      hosts =
        for host <-
              [device.uid, device.ip, device.name, device.hostname, polling_host] ++
                interface_hosts ++ alias_hosts,
            host = endpoint_host(host),
            is_binary(host),
            uniq: true,
            do: host

      explicit_profiles =
        SNMPTarget
        |> Ash.Query.filter(string_downcase(host) in ^hosts)
        |> Ash.Query.select(:snmp_profile_id)
        |> Ash.read!(actor: actor)
        |> MapSet.new(& &1.snmp_profile_id)

      reporter =
        if is_binary(device.agent_id) and device.agent_id != "", do: [device.agent_id], else: []

      SNMPProfile
      |> Ash.Query.filter(enabled == true)
      |> Ash.Query.select([:agent_ids, :target_query, :is_default])
      |> Ash.Query.sort(:id)
      |> Page.stream!(actor: actor, allow_stream_with: :offset)
      |> Enum.reduce_while(reporter, fn profile, agents ->
        case profile_consumes_device?(profile, device_uid, explicit_profiles, actor) do
          {:ok, false} -> {:cont, agents}
          {:ok, true} when profile.agent_ids == [] -> {:halt, :all_online}
          {:ok, true} -> {:cont, Enum.uniq(profile.agent_ids ++ agents)}
          {:error, _reason} -> {:halt, :all_online}
        end
      end)
      |> case do
        [] -> :all_online
        agents -> agents
      end
    else
      _ -> :all_online
    end
  rescue
    error ->
      Logger.warning("SNMP ownership lookup failed: #{Exception.message(error)}")
      :all_online
  end

  defp profile_consumes_device?(profile, device_uid, explicit_profiles, actor) do
    if MapSet.member?(explicit_profiles, profile.id) do
      {:ok, true}
    else
      profile_query_consumes_device?(profile, device_uid, actor)
    end
  end

  defp profile_query_consumes_device?(profile, device_uid, actor) do
    case normalize_target_query(profile.target_query, profile.is_default) do
      nil ->
        {:ok, false}

      query ->
        with {:ok, ast} <- SRQLAst.parse(query) do
          entity = SRQLAst.entity(query)
          field = if entity == "interfaces", do: "device_id", else: "uid"
          filter = %{"field" => field, "op" => "eq", "value" => device_uid}
          ast = Map.update(ast, "filters", [filter], &(&1 ++ [filter]))

          reduce_parsed_pages(entity, ast, actor, false, fn devices, _found? ->
            {:halt, Enum.any?(devices, &(&1.uid == device_uid))}
          end)
        end
    end
  end

  @doc """
  Compiles a profile to the agent config format using SRQL-based targeting.

  A failed read of profile targets, the target query, or OID templates
  returns `{:error, reason}` so the caller does not cache an empty config.
  A zero-row read still compiles a valid config with an empty target list.

  1. Load explicit profile targets
  2. Execute target_query to find matching devices
  3. Load OIDs from profile's oid_template_ids
  4. For each device, build target config with resolved credentials
  """
  @spec compile_profile(SNMPProfile.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def compile_profile(profile, actor, opts \\ []) do
    if repo_ready?() do
      do_compile_profile(profile, actor, opts)
    else
      {:error, :repo_unavailable}
    end
  end

  defp do_compile_profile(profile, actor, opts) do
    format = resolve_format_opt(opts)
    agent_id = Keyword.get(opts, :agent_id)

    with :ok <- validate_format(format) do
      case TargetLimit.check(profile, agent_id, Keyword.get(opts, :partition)) do
        :ok ->
          WarningLedger.forget({:snmp_target_limit, profile.id, agent_id})
          compile_profile_targets(profile, actor, opts, format)

        # A profile over the limit is refused whole: it contributes no targets
        # and the agent's config still compiles. Cutting it down to the limit
        # would poll an arbitrary subset.
        {:refused, refusal} ->
          report_target_limit_refusal(refusal)
          {:ok, profile_config(profile, [], format)}

        {:error, reason} ->
          {:error, {:target_limit_read_failed, reason}}
      end
    end
  end

  defp compile_profile_targets(profile, actor, opts, format) do
    agent_id = Keyword.get(opts, :agent_id)
    partition = Keyword.get(opts, :partition)

    with {:ok, polling_pool} <- resolve_polling_pool(profile, partition, agent_id, actor),
         {:ok, targets} <- read_profile_targets(profile, actor),
         target_oids = Map.new(targets, &{&1.id, compile_oids(&1.oid_configs)}),
         {:ok, oids} <- load_template_oids(profile.oid_template_ids, actor),
         :ok <- report_missing_oids(profile, oids, agent_id),
         compiled_oids = compile_template_oids(profile, oids, agent_id),
         {:ok, ownership} <-
           target_ownership(
             targets,
             target_oids,
             profile,
             compiled_oids != [],
             [agent_id: agent_id, partition: partition, pool: polling_pool],
             actor
           ),
         {:ok, profile_targets} <-
           load_profile_targets(targets, target_oids, profile, actor, opts, ownership),
         {:ok, query_targets} <-
           compile_query_targets(
             target_query(profile),
             profile,
             compiled_oids,
             actor,
             opts,
             ownership
           ) do
      # Merge profile template OIDs into every compiled explicit target even when
      # target_query returns no matching query target for that host.
      compiled_targets =
        profile_targets
        |> Enum.map(&merge_target_oids(&1, compiled_oids))
        |> merge_targets(query_targets)
        |> sort_targets()
        |> sanitize_target_names()

      {:ok, profile_config(profile, compiled_targets, format)}
    end
  end

  defp profile_config(profile, compiled_targets, format) do
    config =
      format_compiled_config(
        %{
          "enabled" => profile.enabled and compiled_targets != [],
          "profile_id" => profile.id,
          "profile_name" => profile.name,
          "targets" => compiled_targets
        },
        format
      )

    Map.put(config, "config_hash", config_hash(config))
  end

  # The counter fires on every compile of a refused profile. The log line is
  # written when the refusal starts or its numbers change, not on every compile.
  defp report_target_limit_refusal(refusal) do
    :telemetry.execute(
      [:serviceradar, :snmp, :target_limit_exceeded],
      %{count: 1, targets: refusal.count, limit: refusal.limit},
      Map.take(refusal, [:profile_id, :profile_name, :agent_id])
    )

    subject = {:snmp_target_limit, refusal.profile_id, refusal.agent_id}

    if WarningLedger.changed?(subject, {refusal.count, refusal.limit}) do
      Logger.warning("SNMPCompiler: " <> TargetLimit.message(refusal))
    end
  end

  # A target query whose devices have no OID to poll compiles no target for
  # them. As with a target-limit refusal, the counter fires on every such
  # compile and the log line when the condition starts or the query changes.
  defp report_missing_oids(profile, oids, agent_id) do
    subject = {:snmp_profile_without_oids, profile.id, agent_id}

    if MissingOIDs.missing?(profile, oids) do
      :telemetry.execute(
        [:serviceradar, :snmp, :profile_without_oids],
        %{count: 1},
        %{profile_id: profile.id, profile_name: profile.name, agent_id: agent_id}
      )

      if WarningLedger.changed?(subject, target_query(profile)) do
        Logger.warning("SNMPCompiler: " <> MissingOIDs.message(profile))
      end
    else
      WarningLedger.forget(subject)
    end

    :ok
  end

  defp compile_template_oids(profile, oids, agent_id) do
    subject = {:snmp_profile_ambiguous_oid, profile.id, agent_id}

    case compile_oids(oids) do
      {:ok, compiled} ->
        WarningLedger.forget(subject)
        compiled

      {:error, conflict} ->
        report_ambiguous_oid(subject, conflict, template_owner(profile), profile, nil)
        []
    end
  end

  defp report_ambiguous_oid({_kind, _id, agent_id} = subject, conflict, owner, profile, target_id) do
    :telemetry.execute(
      [:serviceradar, :snmp, :ambiguous_oid],
      %{count: 1},
      %{
        profile_id: profile.id,
        profile_name: profile.name,
        target_id: target_id,
        agent_id: agent_id
      }
    )

    message = ambiguous_oid_message(conflict, owner)
    if WarningLedger.changed?(subject, message), do: Logger.warning("SNMPCompiler: " <> message)
  end

  @doc """
  What an operator is told when `oids`, which the templates of `profile` resolve
  to, define one OID in conflicting ways, or `nil`. Such a profile polls none of
  its query's devices.
  """
  @spec template_oid_conflict(map(), [map()]) :: String.t() | nil
  def template_oid_conflict(profile, oids) do
    case compile_oids(oids) do
      {:ok, _compiled} -> nil
      {:error, conflict} -> ambiguous_oid_message(conflict, template_owner(profile))
    end
  end

  defp template_owner(profile), do: "the OID templates of SNMP profile \"#{profile.name}\""

  @doc "What an operator is told about an OID that `compile_oids/1` refused."
  @spec ambiguous_oid_message({String.t(), [String.t()]}, String.t()) :: String.t()
  def ambiguous_oid_message({oid, names}, owner) do
    counters = Enum.map_join(names, " and ", &"\"#{&1}\"")

    "OID #{oid} has conflicting definitions in #{owner} (#{counters}), so they are not polled. " <>
      "Keep one definition of it."
  end

  @doc """
  The target query a profile is compiled with: its own, `in:devices` for a
  default profile that sets none, or `nil` when it selects no devices.
  """
  @spec target_query(map()) :: String.t() | nil
  def target_query(profile) do
    normalize_target_query(Map.get(profile, :target_query), Map.get(profile, :is_default) == true)
  end

  @doc """
  Transforms a legacy compiled SNMP config map into the `shared-oids/v1` format.

  Deduplicates per-target `oids` lists into a deterministic top-level `oid_sets`
  table (`[%{"key" => "oids-...", "oids" => [...]}]`, sorted by `key`). Keys
  contain `oids-` followed by the first 16 hex characters of the OID content hash.
  Non-empty target OID lists become `"oid_set" => key`; empty lists are removed
  without a reference. The document includes `"format" => "shared-oids/v1"`
  and recomputes `config_hash` if the input contained it.
  """
  @spec shared_oids_document(map()) :: map()
  def shared_oids_document(config) when is_map(config) do
    targets = Map.get(config, "targets", [])

    {shared_targets, sets_by_key} =
      Enum.map_reduce(targets, %{}, fn target, acc ->
        case Map.get(target, "oids", []) do
          [_ | _] = oids ->
            key = oid_set_key(oids)
            shared_target = target |> Map.delete("oids") |> Map.put("oid_set", key)
            {shared_target, Map.put_new(acc, key, %{"key" => key, "oids" => oids})}

          _ ->
            {Map.delete(target, "oids"), acc}
        end
      end)

    oid_sets =
      sets_by_key
      |> Map.values()
      |> Enum.sort_by(& &1["key"])

    base = %{
      "format" => "shared-oids/v1",
      "enabled" => Map.get(config, "enabled", false),
      "profile_id" => Map.get(config, "profile_id"),
      "profile_name" => Map.get(config, "profile_name"),
      "oid_sets" => oid_sets,
      "targets" => shared_targets
    }

    if Map.has_key?(config, "config_hash") do
      Map.put(base, "config_hash", config_hash(base))
    else
      base
    end
  end

  defp oid_set_key(oids) do
    "oids-" <> (%{"oids" => oids} |> Compiler.content_hash() |> String.slice(0, 16))
  end

  defp resolve_format_opt(opts) when is_list(opts) do
    Keyword.get(opts, :format, Keyword.get(opts, :snmp_format, :legacy))
  end

  defp validate_format(format) when format in [:legacy, :shared_oids_v1], do: :ok
  defp validate_format(format), do: {:error, {:unsupported_snmp_format, format}}

  defp format_compiled_config(config, :legacy), do: config
  defp format_compiled_config(config, :shared_oids_v1), do: shared_oids_document(config)

  @doc """
  Computes a deterministic config hash for a compiled SNMP config.
  """
  @spec config_hash(map()) :: String.t()
  def config_hash(config) when is_map(config) do
    config
    |> Map.delete("config_hash")
    |> Map.delete(:config_hash)
    |> Compiler.content_hash()
  end

  # A device whose read failed is not a device to skip: skipping every device
  # on a credential or alias outage compiles an empty target list that
  # ConfigServer would cache. The error fails the compile instead.
  #
  # A profile without OIDs yields no query target for any device (reported by
  # report_missing_oids/3). The first page is still read, so a failed device
  # read fails the compile, and the reduction stops there instead of walking
  # the inventory for nothing.
  defp compile_query_targets(target_query, profile, compiled_oids, actor, opts, ownership) do
    # The pages of one compile are one resolution pass: a brokered credential
    # is audited once for the pass, not once per device.
    opts
    |> Keyword.take([:agent_id, :partition])
    |> CredentialResolver.with_bulk_audit(fn bulk_audit ->
      opts = Keyword.put(opts, :bulk_audit, bulk_audit)

      reduce_target_pages(target_query, actor, {:ok, []}, fn devices, {:ok, targets} ->
        if compiled_oids == [] do
          {:halt, {:ok, targets}}
        else
          case compile_page_targets(devices, profile, compiled_oids, actor, opts, ownership) do
            {:ok, page_targets} -> {:cont, {:ok, Enum.reverse(page_targets, targets)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end
      end)
    end)
    |> case do
      {:ok, {:ok, targets}} -> {:ok, Enum.reverse(targets)}
      {:ok, {:error, _reason} = error} -> error
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Folds `fun` over the pages of devices an SRQL target_query matches.

  Handles both interface and device queries:
  - `in:interfaces ...` → the in-service devices of the matching interfaces
  - `in:devices ...` → the matched devices

  `fun` receives a non-empty page of devices and the accumulator and returns
  `{:cont, acc}` or `{:halt, acc}`. A device carries only `uid`, `name`,
  `hostname`, `ip` and `management_device_id`. Every matching device is
  visited: pages follow a keyset cursor to the end, and nothing caps how many
  are read. A page is released before the next is read, so a caller that keeps
  only what it needs from each page holds a bounded number of rows however
  many devices match.

  A nil or empty query, an unparseable query, and an uncastable filter
  return `{:ok, acc}` unchanged. A failed read returns
  `{:error, {:target_query_failed, reason}}`, and a call made before
  `ServiceRadar.Repo` has started returns `{:error, :repo_unavailable}`.
  """
  @spec reduce_target_pages(
          String.t() | nil,
          map(),
          acc,
          ([Device.t()], acc -> {:cont, acc} | {:halt, acc})
        ) :: {:ok, acc} | {:error, term()}
        when acc: term()
  def reduce_target_pages(target_query, _actor, acc, _fun) when target_query in [nil, ""],
    do: {:ok, acc}

  def reduce_target_pages(target_query, actor, acc, fun) when is_function(fun, 2) do
    if repo_ready?() do
      target_query = String.trim(target_query)

      case SRQLAst.parse(target_query) do
        {:ok, ast} ->
          reduce_parsed_pages(SRQLAst.entity(target_query), ast, actor, acc, fun)

        {:error, reason} ->
          Logger.warning("SNMPCompiler: failed to parse SRQL query - #{inspect(reason)}")
          {:ok, acc}
      end
    else
      {:error, :repo_unavailable}
    end
  end

  defp normalize_target_query(target_query, is_default) do
    cond do
      target_query in [nil, ""] and is_default ->
        "in:devices"

      target_query in [nil, ""] ->
        nil

      true ->
        normalize_target_query(target_query)
    end
  end

  defp normalize_target_query(query) when is_binary(query) do
    SRQLQuery.ensure_target(query, :devices)
  end

  defp normalize_target_query(_), do: nil

  # Map SRQL interface fields to Ash attributes
  @interface_field_map %{
    "if_name" => :if_name,
    "name" => :if_name,
    "if_descr" => :if_descr,
    "description" => :if_descr,
    "if_alias" => :if_alias,
    "alias" => :if_alias,
    "device_id" => :device_id,
    "device_ip" => :device_ip,
    "ip" => :device_ip,
    "gateway_id" => :gateway_id,
    "agent_id" => :agent_id,
    "if_oper_status" => :if_oper_status,
    "oper_status" => :if_oper_status,
    "if_admin_status" => :if_admin_status,
    "admin_status" => :if_admin_status,
    "if_speed" => :if_speed,
    "speed" => :if_speed,
    "if_phys_address" => :if_phys_address,
    "mac" => :if_phys_address,
    "type" => :if_type
  }

  # Map SRQL device fields to Ash attributes
  @device_field_map %{
    "uid" => :uid,
    "device_id" => :uid,
    "hostname" => :hostname,
    "name" => :name,
    "ip" => :ip,
    "gateway_id" => :gateway_id,
    "agent_id" => :agent_id,
    "is_active" => :is_active,
    "active" => :is_active,
    "is_managed" => :is_managed,
    "managed" => :is_managed,
    "vendor_name" => :vendor_name,
    "model" => :model,
    "type" => :type,
    "type_id" => :type_id,
    "os" => :os,
    "status" => :status
  }

  # An interface query selects devices through their interfaces. The distinct
  # device ids are read a page at a time in ascending order, the cursor being
  # the last id of the previous page, and each page's devices are then read
  # together. A device is delivered when it exists, is not deleted, and is not
  # marked inactive.
  defp reduce_parsed_pages("interfaces", ast, actor, acc, fun) do
    filters = SRQLDeviceMatcher.extract_filters(ast)

    query =
      Interface
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> SRQLDeviceMatcher.apply_filters(filters,
        field_mappings: @interface_field_map,
        allow_existing_atom_fields?: false,
        tag_fields?: false,
        default_active?: false,
        log_prefix: "SNMPCompiler"
      )
      |> Ash.Query.distinct(:device_id)
      |> Ash.Query.sort(device_id: :asc)
      |> Ash.Query.select([:device_id])
      |> Ash.Query.limit(@target_device_page_size)

    reduce_interface_pages(query, actor, nil, acc, fun)
  end

  defp reduce_parsed_pages(_entity, ast, actor, acc, fun) do
    filters = SRQLDeviceMatcher.extract_filters(ast)

    query =
      Device
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> SRQLDeviceMatcher.apply_filters(filters,
        field_mappings: @device_field_map,
        allow_existing_atom_fields?: false,
        tag_fields?: true,
        log_prefix: "SNMPCompiler"
      )
      |> Ash.Query.select(@target_device_fields)

    reduce_device_pages(query, actor, nil, acc, fun)
  end

  # Only the reads are guarded: `fun` runs outside any rescue, so a failure in
  # the caller's own work is never reported as a failed target query.
  defp reduce_device_pages(query, actor, cursor, acc, fun) do
    case read_device_page(query, actor, cursor) do
      {:ok, %Keyset{results: devices, more?: more?}} ->
        case reduce_page(devices, acc, fun) do
          {:cont, acc} when more? ->
            reduce_device_pages(query, actor, List.last(devices).__metadata__.keyset, acc, fun)

          {_cont_or_halt, acc} ->
            {:ok, acc}
        end

      {:error, reason} ->
        target_query_read_failed(reason, acc)
    end
  end

  defp read_device_page(query, actor, cursor) do
    page = [limit: @target_device_page_size]
    page = if cursor, do: Keyword.put(page, :after, cursor), else: page

    Ash.read(query, actor: actor, page: page)
  rescue
    exception -> {:error, exception}
  end

  defp reduce_interface_pages(query, actor, cursor, acc, fun) do
    with {:ok, device_ids} <- read_interface_device_ids(query, actor, cursor),
         {:ok, devices} <- read_in_service_devices(device_ids, actor) do
      more? = length(device_ids) == @target_device_page_size

      case reduce_page(devices, acc, fun) do
        {:cont, acc} when more? ->
          reduce_interface_pages(query, actor, List.last(device_ids), acc, fun)

        {_cont_or_halt, acc} ->
          {:ok, acc}
      end
    else
      {:error, reason} -> target_query_read_failed(reason, acc)
    end
  end

  defp read_interface_device_ids(query, actor, cursor) do
    query = if cursor, do: Ash.Query.filter(query, device_id > ^cursor), else: query

    with {:ok, interfaces} <- Ash.read(query, actor: actor) do
      {:ok, Enum.map(interfaces, & &1.device_id)}
    end
  rescue
    exception -> {:error, exception}
  end

  defp read_in_service_devices([], _actor), do: {:ok, []}

  defp read_in_service_devices(device_ids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(uid in ^device_ids)
    |> Ash.Query.select([:is_active | @target_device_fields])
    |> Ash.read(actor: actor, page: [limit: length(device_ids)])
    |> case do
      {:ok, %Keyset{results: devices}} -> {:ok, Enum.reject(devices, &(&1.is_active == false))}
      {:error, reason} -> {:error, reason}
    end
  rescue
    exception -> {:error, exception}
  end

  # A page with no deliverable device is skipped, not handed to the caller.
  defp reduce_page([], acc, _fun), do: {:cont, acc}
  defp reduce_page(devices, acc, fun), do: fun.(devices, acc)

  defp target_query_read_failed(%Invalid{} = reason, acc) do
    Logger.warning("SNMPCompiler: invalid target query filter - #{inspect(reason)}")
    {:ok, acc}
  end

  defp target_query_read_failed(reason, _acc) do
    Logger.error("SNMPCompiler: failed to read target query devices - #{inspect(reason)}")
    {:error, {:target_query_failed, reason}}
  end

  @doc """
  Load OIDs from the selected OID templates.

  A failed template read returns `{:error, reason}` rather than an empty list.
  """
  @spec load_template_oids([String.t()] | nil, map()) ::
          {:ok, [map()]} | {:error, term()}
  def load_template_oids(nil, _actor), do: {:ok, []}
  def load_template_oids([], _actor), do: {:ok, []}

  def load_template_oids(template_ids, actor) when is_list(template_ids) do
    if repo_ready?() do
      do_load_template_oids(template_ids, actor)
    else
      {:error, :repo_unavailable}
    end
  end

  defp do_load_template_oids(template_ids, actor) do
    # Load templates from database
    query = Ash.Query.filter(SNMPOIDTemplate, id in ^template_ids)

    case Page.unwrap(Ash.read(query, actor: actor)) do
      {:ok, templates} ->
        # Flatten all OIDs from all templates
        {:ok, Enum.flat_map(templates, fn template -> template.oids || [] end)}

      {:error, reason} ->
        Logger.error("SNMPCompiler: failed to load OID templates - #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Compiles one page of devices. Polling hosts and credentials are resolved
  # for the whole page first, so the queries a page costs do not depend on how
  # many devices it holds; the targets are then built from those results.
  defp compile_page_targets(devices, profile, compiled_oids, actor, opts, ownership) do
    with {:ok, hosts} <- page_polling_hosts(devices, actor),
         reachable = Enum.reject(devices, &missing_host?(Map.fetch!(hosts, &1.uid))),
         {:ok, owned} <-
           filter_owned_by_endpoint(
             reachable,
             fn devices ->
               {:ok, Enum.map(devices, &{&1, endpoint_host(Map.fetch!(hosts, &1.uid))})}
             end,
             ownership,
             actor
           ) do
      compile_owned_page_targets(owned, hosts, profile, compiled_oids, actor, opts)
    end
  end

  defp page_polling_hosts(devices, actor) do
    case resolve_polling_hosts(devices, actor) do
      {:ok, hosts} ->
        {:ok, hosts}

      {:error, reason} ->
        Logger.error("SNMPCompiler: polling host resolution failed - #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp compile_owned_page_targets([], _hosts, _profile, _compiled_oids, _actor, _opts),
    do: {:ok, []}

  defp compile_owned_page_targets(owned, hosts, profile, compiled_oids, actor, opts) do
    with {:ok, [profile]} <- CredentialResolver.load_credential_bytes([profile], actor) do
      resolve_page_targets(owned, hosts, profile, compiled_oids, actor, opts)
    end
  end

  defp resolve_page_targets(owned, hosts, profile, compiled_oids, actor, opts) do
    credentials =
      owned
      |> Enum.map(& &1.uid)
      |> CredentialResolver.resolve_for_devices(
        actor,
        Keyword.put(opts, :fallback_profile, profile)
      )

    owned
    |> Enum.reduce_while({:ok, []}, fn device, {:ok, targets} ->
      host = Map.fetch!(hosts, device.uid)
      resolution = Map.fetch!(credentials, device.uid)

      case compile_device_target(device, host, resolution, profile, compiled_oids) do
        {:ok, nil} -> {:cont, {:ok, targets}}
        {:ok, target} -> {:cont, {:ok, [target | targets]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, Enum.reverse(targets)}
      error -> error
    end
  end

  # The host each device is polled on: its management device's address when it
  # has one, its own private address, or else its best active IP alias. A
  # failed management-device or alias read is not "none": silently falling back
  # would deliver a different polling host than the data selects.
  defp resolve_polling_hosts(devices, actor) do
    {managed, unmanaged} = Enum.split_with(devices, &managed?/1)
    aliased = Enum.reject(unmanaged, &private_ip?(&1.ip))

    with {:ok, management} <- load_management_devices(managed, actor),
         {:ok, aliases} <- load_active_ip_aliases(aliased, actor) do
      {:ok,
       Map.new(devices, fn device ->
         {device.uid, polling_host(device, management, Map.get(aliases, device.uid, []))}
       end)}
    end
  end

  defp managed?(%{management_device_id: mgmt_id}), do: is_binary(mgmt_id) and mgmt_id != ""
  defp managed?(_device), do: false

  defp load_management_devices([], _actor), do: {:ok, %{}}

  defp load_management_devices(managed, actor) do
    mgmt_ids = managed |> Enum.map(& &1.management_device_id) |> Enum.uniq()

    Device
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(uid in ^mgmt_ids)
    |> Ash.Query.select([:uid, :ip, :hostname])
    |> Ash.read(actor: actor, page: [limit: length(mgmt_ids)])
    |> case do
      {:ok, %Keyset{results: mgmt_devices}} ->
        {:ok, Map.new(mgmt_devices, &{&1.uid, &1})}

      {:error, reason} ->
        Logger.error("SNMPCompiler: failed to load management devices - #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp load_active_ip_aliases([], _actor), do: {:ok, %{}}

  defp load_active_ip_aliases(devices, actor) do
    device_uids = Enum.map(devices, & &1.uid)

    DeviceAliasState
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(
      device_id in ^device_uids and alias_type == :ip and
        state in [:detected, :confirmed, :updated]
    )
    |> Ash.Query.select([:device_id, :alias_value, :state, :sighting_count, :last_seen_at])
    |> Ash.read(actor: actor)
    |> case do
      {:ok, aliases} ->
        {:ok, Enum.group_by(aliases, & &1.device_id)}

      {:error, reason} ->
        Logger.error("SNMPCompiler: failed to load active IP aliases - #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp polling_host(%{management_device_id: mgmt_id} = device, management, _aliases)
       when is_binary(mgmt_id) and mgmt_id != "" do
    own_host = device.ip || device.hostname

    case Map.get(management, mgmt_id) do
      nil ->
        Logger.warning(
          "SNMPCompiler: management device #{mgmt_id} not found for #{device.uid}, falling back to device IP"
        )

        own_host

      mgmt_device ->
        mgmt_host = mgmt_device.ip || mgmt_device.hostname

        if missing_host?(mgmt_host) do
          Logger.warning(
            "SNMPCompiler: management device #{mgmt_id} for #{device.uid} has no IP, falling back to device IP"
          )

          own_host
        else
          mgmt_host
        end
    end
  end

  defp polling_host(device, _management, aliases) do
    if private_ip?(device.ip) do
      device.ip
    else
      preferred_alias_host(device.ip, aliases) || device.ip || device.hostname
    end
  end

  defp preferred_alias_host(canonical_ip, aliases) do
    private_alias =
      aliases
      |> Enum.reject(&(&1.alias_value == canonical_ip))
      |> Enum.filter(&private_ip?(&1.alias_value))
      |> pick_best_alias_value()

    cond do
      present?(private_alias) ->
        private_alias

      missing_host?(canonical_ip) ->
        aliases
        |> Enum.reject(&missing_host?(&1.alias_value))
        |> pick_best_alias_value()

      true ->
        nil
    end
  end

  defp pick_best_alias_value([]), do: nil

  defp pick_best_alias_value(aliases) do
    aliases
    |> Enum.max_by(&alias_preference_key/1, fn -> nil end)
    |> case do
      nil -> nil
      alias_state -> alias_state.alias_value
    end
  end

  defp alias_preference_key(alias_state) do
    {
      alias_state_state_rank(alias_state.state),
      alias_state.sighting_count || 0,
      datetime_rank(alias_state.last_seen_at),
      alias_state.alias_value || ""
    }
  end

  defp alias_state_state_rank(:updated), do: 3
  defp alias_state_state_rank(:confirmed), do: 3
  defp alias_state_state_rank(:detected), do: 2
  defp alias_state_state_rank(_), do: 0

  defp datetime_rank(%DateTime{} = value), do: DateTime.to_unix(value, :microsecond)
  defp datetime_rank(_), do: 0

  defp private_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, tuple} -> private_ip_tuple?(tuple)
      {:error, _} -> false
    end
  end

  defp private_ip?(_), do: false

  defp private_ip_tuple?({10, _, _, _}), do: true
  defp private_ip_tuple?({127, _, _, _}), do: true
  defp private_ip_tuple?({169, 254, _, _}), do: true
  defp private_ip_tuple?({192, 168, _, _}), do: true
  defp private_ip_tuple?({172, b, _, _}) when b in 16..31, do: true
  defp private_ip_tuple?({0, _, _, _}), do: true
  defp private_ip_tuple?({_, _, _, _}), do: false
  defp private_ip_tuple?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp private_ip_tuple?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: true
  defp private_ip_tuple?({a, _, _, _, _, _, _, _}) when a in 0xFE80..0xFEBF, do: true
  defp private_ip_tuple?(_), do: false

  # A failed credential read fails the compile so ConfigServer does not cache a
  # target list that dropped every device. A SecretBroker policy refusal is
  # deterministic: skipping that device stays the behavior.
  defp compile_device_target(device, host, resolution, profile, compiled_oids) do
    case resolution do
      {:error, reason} ->
        if CredentialResolver.credential_read_failure?(reason) do
          Logger.error(
            "SNMPCompiler: device #{device.uid} credential read failed - #{inspect(reason)}"
          )

          {:error, {:credential_resolution_failed, reason}}
        else
          log_credential_refusal("device", device.uid, reason)
          {:ok, nil}
        end

      {:ok, %{credential: credential}} when is_map(credential) ->
        if CredentialResolver.credential_complete?(credential) do
          version = Map.get(credential, :version, profile.version)
          base_target = build_base_target(device, host, profile, compiled_oids, version)
          {:ok, apply_snmp_auth(base_target, version, credential)}
        else
          Logger.debug("SNMPCompiler: skipping device #{device.uid} (missing credentials)")
          {:ok, nil}
        end

      _no_credential ->
        Logger.debug("SNMPCompiler: skipping device #{device.uid} (missing credentials)")
        {:ok, nil}
    end
  end

  # Every target of a profile carries the same compiled OID list, built once by
  # the caller rather than once per device.
  defp build_base_target(device, host, profile, compiled_oids, version) do
    %{
      "id" => device.uid,
      "name" => device.name || device.hostname || device.uid,
      "host" => host,
      "port" => 161,
      "version" => ProtocolFormatter.version(version),
      "poll_interval_seconds" => profile.poll_interval,
      "timeout_seconds" => profile.timeout,
      "retries" => profile.retries,
      "oids" => compiled_oids
    }
  end

  defp apply_snmp_auth(base_target, version, credential) do
    case version do
      :v1 -> Map.put(base_target, "community", Map.get(credential, :community))
      :v2c -> Map.put(base_target, "community", Map.get(credential, :community))
      :v3 -> Map.put(base_target, "v3_auth", compile_v3_auth(credential))
    end
  end

  defp missing_host?(host), do: is_nil(host) or host == ""

  @doc """
  Compiles OID definitions to the agent's format, each OID once.

  Definitions that compile alike are one. An OID whose definitions differ in
  name or settings is refused with `{:error, {oid, counter_names}}`, whichever
  spelling each of them uses.
  """
  @spec compile_oids([map()]) :: {:ok, [map()]} | {:error, {String.t(), [String.t()]}}
  def compile_oids(oids) do
    compiled =
      oids
      |> Enum.map(&compile_oid/1)
      |> Enum.reject(&is_nil/1)
      |> sort_oids()

    conflict =
      compiled
      |> Enum.group_by(& &1["oid"])
      |> Enum.find(fn {_oid, [first | rest]} -> Enum.any?(rest, &(&1 != first)) end)

    case conflict do
      nil -> {:ok, Enum.uniq_by(compiled, & &1["oid"])}
      {oid, definitions} -> {:error, {oid, definitions |> Enum.map(& &1["name"]) |> Enum.uniq()}}
    end
  end

  defp compile_oid(oid) when is_map(oid) do
    compiled = %{
      "oid" => SNMPOIDConfig.canonical_oid(oid_field(oid, "oid")),
      "name" => oid_field(oid, "name"),
      "data_type" => to_string(oid_field(oid, "data_type", "gauge")),
      "scale" => oid_field(oid, "scale", 1.0),
      "delta" => oid_field(oid, "delta", false)
    }

    case normalize_oid_mode(oid_field(oid, "mode")) do
      "walk" ->
        compiled
        |> Map.put("mode", "walk")
        |> maybe_put_positive_int("max_rows", oid_field(oid, "max_rows"))
        |> maybe_put_positive_int("walk_timeout_seconds", oid_walk_timeout_seconds(oid))

      _ ->
        compiled
    end
  end

  defp compile_oid(_), do: nil

  defp oid_field(oid, key, default \\ nil) do
    Map.get(oid, key, Map.get(oid, String.to_existing_atom(key), default))
  rescue
    ArgumentError -> Map.get(oid, key, default)
  end

  defp normalize_oid_mode(mode) when mode in [:walk, "walk"], do: "walk"
  defp normalize_oid_mode(_), do: "get"

  defp oid_walk_timeout_seconds(oid) do
    case oid_field(oid, "walk_timeout_seconds") || oid_field(oid, "walk_timeout") do
      seconds when is_integer(seconds) and seconds > 0 -> seconds
      seconds when is_float(seconds) and seconds > 0 -> trunc(seconds)
      binary when is_binary(binary) -> parse_timeout_seconds(binary)
      _ -> nil
    end
  end

  defp parse_timeout_seconds(binary) when is_binary(binary) do
    trimmed = binary |> String.trim() |> String.trim_trailing("s")

    case Integer.parse(trimmed) do
      {seconds, ""} when seconds > 0 -> seconds
      _ -> nil
    end
  end

  defp maybe_put_positive_int(map, _key, value) when not is_integer(value) or value <= 0, do: map
  defp maybe_put_positive_int(map, key, value), do: Map.put(map, key, value)

  defp read_profile_targets(profile, actor) do
    query =
      SNMPTarget
      |> Ash.Query.filter(snmp_profile_id == ^profile.id)
      |> CredentialResolver.select_credential_presence()
      |> Ash.Query.load(:oid_configs)

    case Page.unwrap(Ash.read(query, actor: actor)) do
      {:ok, targets} ->
        {:ok, Enum.map(targets, &CredentialResolver.credential_presence/1)}

      {:error, reason} ->
        Logger.error("SNMPCompiler: failed to load profile targets - #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp load_profile_targets(targets, target_oids, profile, actor, opts, ownership) do
    with {:ok, owned_targets} <-
           filter_owned_by_endpoint(
             targets,
             fn _targets -> {:ok, Enum.map(ownership.explicit, &{&1.target, &1.host})} end,
             ownership,
             actor
           ),
         {:ok, identities} <- target_identities(owned_targets, ownership, opts, actor),
         {emitting, silent} = Enum.split_with(owned_targets, &emitting?(target_oids, &1)),
         {:ok, emitting} <- CredentialResolver.load_credential_bytes(emitting, actor),
         {:ok, profile} <- profile_credential_bytes(emitting, profile, actor) do
      compiled =
        (emitting ++ silent)
        |> Enum.sort_by(&target_sort_key/1)
        |> Enum.reduce_while({:ok, []}, fn target, {:ok, acc} ->
          target_opts = Keyword.put(opts, :device_uid, Map.get(identities, target.id))

          compiled_target =
            compile_profile_target(target, target_oids[target.id], profile, actor, target_opts)

          case compiled_target do
            {:ok, nil} -> {:cont, {:ok, acc}}
            {:ok, compiled_target} -> {:cont, {:ok, [compiled_target | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      case compiled do
        {:ok, compiled_targets} -> {:ok, sort_targets(Enum.reverse(compiled_targets))}
        error -> error
      end
    end
  end

  defp profile_credential_bytes([], profile, _actor), do: {:ok, profile}

  defp profile_credential_bytes(_owned_targets, profile, actor) do
    with {:ok, [profile]} <- CredentialResolver.load_credential_bytes([profile], actor) do
      {:ok, profile}
    end
  end

  # The device each explicit target's host names in the compiling partition,
  # the one its ownership was decided for, by target id.
  defp target_identities(_targets, %{explicit: explicit}, _opts, _actor),
    do: {:ok, Map.new(explicit, &{&1.target.id, &1.identity})}

  defp target_identities(targets, _ownership, opts, actor) do
    keyed = Enum.map(targets, &{&1.id, endpoint_host(&1.host)})
    hosts = for {_id, host} <- keyed, is_binary(host), uniq: true, do: host

    with {:ok, identities} <- explicit_identities(hosts, Keyword.get(opts, :partition), actor) do
      {:ok, Map.new(keyed, fn {id, host} -> {id, Map.get(identities, host)} end)}
    end
  end

  defp target_ownership(targets, target_oids, profile, query_oids?, scope, actor) do
    case {normalize_agent_id(scope[:agent_id]), scope[:pool]} do
      {nil, _pool} ->
        {:ok, :all}

      {_self_id, nil} ->
        {:ok, :all}

      {_self_id, []} ->
        {:ok, :none}

      {self_id, [self_id]} ->
        {:ok, :all}

      {_self_id, [_other]} ->
        {:ok, :none}

      {self_id, pool} ->
        with {:ok, explicit} <- canonical_target_endpoints(targets, scope[:partition], actor),
             emitting = Enum.filter(explicit, &emitting?(target_oids, &1.target)),
             {:ok, rules} <-
               CredentialResolver.load_rule_metadata(
                 scope[:partition],
                 pool,
                 [profile | targets],
                 actor
               ) do
          {:ok,
           %{
             agent_id: self_id,
             pool: pool,
             profile: profile,
             partition: scope[:partition],
             query_oids?: query_oids?,
             explicit: explicit,
             emitting: emitting,
             links: explicit_links(emitting),
             rules: rules
           }}
        end
    end
  end

  # Ownership is decided per polling endpoint, after the management-device and
  # alias resolution that picks the host, so every query device and explicit
  # target polled on one host lands on one agent. The host carries an agent
  # affinity when every identity compiled on it that has one agrees, and when
  # agent-scoped credential rules are the only credential for one of them, only
  # the agents holding one can own it. When no agent can compile every target
  # on the host, each target goes to an agent that can compile it.
  defp filter_owned_by_endpoint(_items, _endpoints_fun, :none, _actor), do: {:ok, []}
  defp filter_owned_by_endpoint(items, _endpoints_fun, :all, _actor), do: {:ok, items}
  defp filter_owned_by_endpoint([], _endpoints_fun, _ownership, _actor), do: {:ok, []}

  defp filter_owned_by_endpoint(items, endpoints_fun, ownership, actor) do
    with {:ok, keyed} <- endpoints_fun.(items),
         {:ok, endpoints} <-
           load_endpoint_owners(Enum.map(keyed, &elem(&1, 1)), ownership, actor) do
      owned =
        for {item, host} <- keyed,
            endpoint_owner(item, host, Map.get(endpoints, host), ownership.pool) ==
              ownership.agent_id,
            do: item

      {:ok, owned}
    end
  end

  defp endpoint_owner(item, host, nil, pool),
    do: target_owner_agent(endpoint_key(item, host), nil, pool)

  defp endpoint_owner(item, _host, decision, pool) do
    {affinity, agents} =
      Map.get(decision.split, item_key(item), {decision.affinity, decision.rule_agents})

    eligible = if agents == :any, do: pool, else: Enum.filter(pool, &(&1 in agents))

    target_owner_agent(
      endpoint_key(item, decision.host),
      affinity,
      if(eligible == [], do: pool, else: eligible)
    )
  end

  defp item_key(%SNMPTarget{id: id}), do: {:target, id}
  defp item_key(%{uid: uid}), do: {:device, uid}

  defp entry_key(%{target: %SNMPTarget{id: id}}), do: {:target, id}
  defp entry_key(%{identity: uid}), do: {:device, uid}

  defp endpoint_key(_item, host) when is_binary(host), do: "host:" <> host
  defp endpoint_key(%SNMPTarget{id: id}, nil), do: "id:" <> to_string(id)
  defp endpoint_key(%{uid: uid}, nil), do: "uid:" <> uid

  defp endpoint_host(host) do
    case normalize_target_host(host) do
      nil -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  # An explicit target is polled on its own address. A hostname is polled where
  # the device it names is, unless it is the address that device's managed
  # children are polled on.
  defp canonical_target_endpoints(targets, partition, actor) do
    keyed = Enum.map(targets, &{&1, endpoint_host(&1.host)})
    hosts = for {_target, host} <- keyed, is_binary(host), uniq: true, do: host

    with {:ok, identities} <- explicit_identities(hosts, partition, actor),
         identified =
           Enum.map(keyed, fn {target, host} -> {target, host, Map.get(identities, host)} end),
         uids = for({_target, _host, uid} <- identified, is_binary(uid), uniq: true, do: uid),
         {:ok, devices} <- read_identity_devices(uids, actor),
         {:ok, polling_hosts} <- resolve_polling_hosts(devices, actor) do
      devices = Map.new(devices, &{&1.uid, &1})

      {:ok,
       Enum.map(identified, fn {target, host, uid} ->
         device = Map.get(devices, uid)

         endpoint =
           if named_host?(host, uid) and management_address(device) != endpoint_host(host),
             do: endpoint_host(Map.get(polling_hosts, uid)) || endpoint_host(host),
             else: endpoint_host(host)

         %{target: target, host: endpoint, identity: uid, agent_id: device && device.agent_id}
       end)}
    end
  end

  # The device each explicit host names, in the precedence
  # `CredentialResolver.device_uid_for_host/2` uses (a confirmed IP alias, then
  # the device's uid, IP, hostname, and name), among the compiling partition's
  # devices. Hosts arrive normalized and match without case, so every spelling
  # of one host names the same device. A host the first matching field gives
  # to more than one device names none.
  defp explicit_identities([], _partition, _actor), do: {:ok, %{}}

  defp explicit_identities(hosts, partition, actor) do
    with {:ok, aliases} <-
           explicit_alias_holders(Enum.filter(hosts, &ip_host?/1), partition, actor),
         {:ok, devices} <-
           Device
           |> Ash.Query.filter(
             string_downcase(uid) in ^hosts or string_downcase(ip) in ^hosts or
               string_downcase(hostname) in ^hosts or string_downcase(name) in ^hosts
           )
           |> in_partition(partition)
           |> read_identity_candidates(actor) do
      index = %{
        uid: Enum.group_by(devices, &endpoint_host(&1.uid), & &1.uid),
        ip: Enum.group_by(devices, &endpoint_host(&1.ip), & &1.uid),
        hostname: Enum.group_by(devices, &endpoint_host(&1.hostname), & &1.uid),
        name: Enum.group_by(devices, &endpoint_host(&1.name), & &1.uid)
      }

      identities =
        for host <- hosts,
            uid = unambiguous_identity(host, Map.get(aliases, host, []), index),
            is_binary(uid),
            into: %{},
            do: {host, uid}

      {:ok, identities}
    end
  end

  defp unambiguous_identity(host, alias_holders, index) do
    Enum.reduce_while(
      [
        alias_holders,
        Map.get(index.uid, host, []),
        Map.get(index.ip, host, []),
        Map.get(index.hostname, host, []),
        Map.get(index.name, host, [])
      ],
      nil,
      fn matches, nil ->
        case Enum.uniq(matches) do
          [] -> {:cont, nil}
          [uid] -> {:halt, uid}
          _ambiguous -> {:halt, nil}
        end
      end
    )
  end

  defp explicit_alias_holders([], _partition, _actor), do: {:ok, %{}}

  defp explicit_alias_holders(ips, partition, actor) do
    holders =
      DeviceAliasState
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(
        alias_type == :ip and string_downcase(alias_value) in ^ips and
          state in [:confirmed, :updated]
      )
      |> in_partition(partition)
      |> Ash.Query.select([:alias_value, :device_id])
      |> Page.stream!(actor: actor, allow_stream_with: :full_read)
      |> Enum.group_by(&String.downcase(&1.alias_value), & &1.device_id)

    {:ok, holders}
  rescue
    error ->
      Logger.error("SNMPCompiler: failed to load explicit target aliases - #{inspect(error)}")
      {:error, error}
  end

  defp read_identity_candidates(query, actor) do
    devices =
      query
      |> Ash.Query.for_read(:read, %{include_deleted: false}, actor: actor)
      |> Ash.Query.select([:uid, :ip, :hostname, :name])
      |> Ash.Query.sort(:uid)
      |> Page.stream!(actor: actor, allow_stream_with: :offset)
      |> Enum.to_list()

    {:ok, devices}
  rescue
    error ->
      Logger.error("SNMPCompiler: failed to load explicit target devices - #{inspect(error)}")
      {:error, error}
  end

  defp in_partition(query, partition) when is_binary(partition) and partition != "",
    do: Ash.Query.filter(query, partition == ^partition)

  defp in_partition(query, _partition), do: query

  defp ip_host?(host), do: match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))

  defp management_address(%Device{ip: ip, hostname: hostname}),
    do: if(missing_host?(ip), do: endpoint_host(hostname), else: endpoint_host(ip))

  defp management_address(nil), do: nil

  defp named_host?(host, uid), do: is_binary(uid) and is_binary(host) and not ip_host?(host)

  defp read_identity_devices([], _actor), do: {:ok, []}

  defp read_identity_devices(uids, actor),
    do: read_endpoint_devices(Ash.Query.filter(Device, uid in ^uids), actor)

  defp read_host_devices(hosts, actor) do
    read_endpoint_devices(
      Ash.Query.filter(
        Device,
        string_downcase(ip) in ^hosts or string_downcase(hostname) in ^hosts
      ),
      actor
    )
  end

  defp load_endpoint_owners(hosts, ownership, actor) do
    hosts =
      hosts
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()
      |> linked_hosts(ownership.links)
      |> MapSet.to_list()

    if hosts == [] do
      {:ok, %{}}
    else
      with {:ok, direct} <- read_host_devices(hosts, actor),
           {:ok, managed} <- read_managed_children(direct, actor),
           {:ok, aliased} <- read_alias_devices(hosts, actor),
           candidates = Enum.uniq_by(direct ++ managed ++ aliased, & &1.uid),
           {:ok, polling_hosts} <- resolve_polling_hosts(candidates, actor),
           users = endpoint_users(candidates, polling_hosts, MapSet.new(hosts)),
           {:ok, identities} <- compiled_identities(users, hosts, ownership, actor),
           {:ok, eligible} <- identity_eligibility(identities, ownership, actor) do
        components = endpoint_components(identities)

        decisions =
          identities
          |> Enum.group_by(fn {host, _entries} -> components[host] end, &elem(&1, 1))
          |> Map.new(fn {component, entries} ->
            decision = endpoint_decision(List.flatten(entries), eligible)
            {component, Map.put(decision, :host, component)}
          end)

        {:ok, Map.new(components, fn {host, component} -> {host, decisions[component]} end)}
      end
    end
  end

  # Hosts an explicit target joins: the one it is owned on and the one it
  # emits. Every host joined to a loaded host is loaded too, so the targets
  # emitting one host string are decided together.
  defp explicit_links(emitting) do
    for %{host: host, target: target} <- emitting,
        emitted = endpoint_host(target.host),
        is_binary(host) and is_binary(emitted) and host != emitted,
        uniq: true,
        do: {host, emitted}
  end

  defp linked_hosts(hosts, links) do
    expanded =
      Enum.reduce(links, hosts, fn {owned, emitted}, acc ->
        if MapSet.member?(acc, owned) or MapSet.member?(acc, emitted),
          do: acc |> MapSet.put(owned) |> MapSet.put(emitted),
          else: acc
      end)

    if MapSet.size(expanded) == MapSet.size(hosts),
      do: hosts,
      else: linked_hosts(expanded, links)
  end

  defp endpoint_components(identities) do
    parents =
      for {host, entries} <- identities,
          entry <- entries,
          emitted = emitted_host(entry),
          is_map_key(identities, emitted),
          reduce: %{} do
        parents -> join_components(parents, host, emitted)
      end

    Map.new(identities, fn {host, _entries} -> {host, component_root(parents, host)} end)
  end

  defp join_components(parents, left, right) do
    case Enum.sort([component_root(parents, left), component_root(parents, right)]) do
      [root, root] -> parents
      [root, other] -> Map.put(parents, other, root)
    end
  end

  defp component_root(parents, host) do
    case Map.get(parents, host, host) do
      ^host -> host
      parent -> component_root(parents, parent)
    end
  end

  defp read_managed_children([], _actor), do: {:ok, []}

  defp read_managed_children(devices, actor) do
    uids = Enum.map(devices, & &1.uid)
    read_endpoint_devices(Ash.Query.filter(Device, management_device_id in ^uids), actor)
  end

  defp read_alias_devices(hosts, actor) do
    device_uids =
      DeviceAliasState
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(
        alias_type == :ip and string_downcase(alias_value) in ^hosts and
          state in [:detected, :confirmed, :updated]
      )
      |> Ash.Query.select([:device_id])
      |> Page.stream!(actor: actor, allow_stream_with: :full_read)
      |> Enum.map(& &1.device_id)
      |> Enum.uniq()

    if device_uids == [] do
      {:ok, []}
    else
      read_endpoint_devices(Ash.Query.filter(Device, uid in ^device_uids), actor)
    end
  rescue
    error ->
      Logger.error("SNMPCompiler: failed to load endpoint aliases - #{inspect(error)}")
      {:error, error}
  end

  defp read_endpoint_devices(query, actor) do
    devices =
      query
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.select([:uid, :ip, :hostname, :agent_id, :management_device_id])
      |> Ash.Query.sort(:uid)
      |> Page.stream!(actor: actor, allow_stream_with: :offset)
      |> Enum.to_list()

    {:ok, devices}
  rescue
    error ->
      Logger.error("SNMPCompiler: failed to load endpoint devices - #{inspect(error)}")
      {:error, error}
  end

  defp endpoint_users(devices, polling_hosts, hosts) do
    for device <- devices,
        host = endpoint_host(Map.fetch!(polling_hosts, device.uid)),
        MapSet.member?(hosts, host),
        do: %{host: host, device: device}
  end

  # The identities compiled on each host: the devices explicit targets with
  # OIDs to poll resolve for, and, when the profile's templates give OIDs to
  # poll, the devices the profile's query selects there.
  defp compiled_identities(users, hosts, ownership, actor) do
    host_set = MapSet.new(hosts)

    explicit =
      for %{host: host} = entry <- ownership.emitting,
          MapSet.member?(host_set, host),
          do: entry

    with {:ok, selected} <- query_identity_uids(users, ownership, actor) do
      queried =
        for %{host: host, device: device} <- users,
            MapSet.member?(selected, device.uid),
            do: %{host: host, identity: device.uid, agent_id: device.agent_id, target: nil}

      {:ok, Enum.group_by(explicit ++ queried, & &1.host)}
    end
  end

  defp emitting?(target_oids, target), do: match?({:ok, [_ | _]}, target_oids[target.id])

  defp query_identity_uids(_users, %{query_oids?: false}, _actor), do: {:ok, MapSet.new()}

  defp query_identity_uids(users, ownership, actor),
    do: query_selected_uids(ownership.profile, Enum.map(users, & &1.device.uid), actor)

  # Which agents an identity resolves a usable credential on, in
  # `CredentialResolver.resolve_for_devices/3` order: an override decides alone;
  # otherwise each agent's first matching rule, its agent rules ahead of the
  # partition's, decides by its secret's usability, and a rule without a secret
  # or no rule at all defers to the first of the device's targeting profile (or
  # the explicit target's own credential) and the compiling profile that carries
  # any material, which only complete material passes.
  defp identity_eligibility(identities, ownership, actor) do
    entries = identities |> Map.values() |> List.flatten()
    uids = for %{identity: uid} <- entries, is_binary(uid), uniq: true, do: uid
    secret_usability = ownership.rules.usability

    profile_state =
      CredentialResolver.record_credential_state(ownership.profile, secret_usability)

    with {:ok, overrides} <- CredentialResolver.device_override_completeness(uids, actor),
         ruled = Enum.reject(uids, &is_map_key(overrides, &1)),
         {:ok, %{partition: partition_rules, agents: agent_rules}} <-
           CredentialResolver.rule_outcomes(ownership.rules, ruled, actor),
         {:ok, device_profiles} <-
           CredentialResolver.device_profile_states(
             for(
               %{identity: uid, target: nil} <- entries,
               is_binary(uid),
               not is_map_key(overrides, uid),
               uniq: true,
               do: uid
             ),
             actor
           ) do
      {:ok,
       fn %{target: target, identity: uid} ->
         own =
           if target,
             do: CredentialResolver.record_credential_state(target, secret_usability),
             else: Map.get(device_profiles, uid, :absent)

         fallback? = Enum.find([own, profile_state], :absent, &(&1 != :absent)) == :complete

         cond do
           not is_binary(uid) ->
             if fallback?, do: :any, else: []

           is_map_key(overrides, uid) ->
             if Map.fetch!(overrides, uid), do: :any, else: []

           true ->
             rule_eligibility(
               Map.get(agent_rules, uid, %{}),
               Map.get(partition_rules, uid),
               fallback?,
               ownership.pool
             )
         end
       end}
    end
  end

  defp rule_eligibility(agent_rules, partition_rule, fallback?, pool) do
    default = rule_usable?(partition_rule, fallback?)

    if agent_rules == %{} do
      if default, do: :any, else: []
    else
      Enum.filter(pool, fn agent_id ->
        case Map.fetch(agent_rules, agent_id) do
          {:ok, outcome} -> rule_usable?(outcome, fallback?)
          :error -> default
        end
      end)
    end
  end

  defp rule_usable?(:usable, _fallback?), do: true
  defp rule_usable?(:unusable, _fallback?), do: false
  defp rule_usable?(_pass_or_unmatched, fallback?), do: fallback?

  # The targets that survive on joined hosts are those resolving a credential
  # on some agent, less the query devices an explicit target emitting their
  # host replaces (`merge_targets/2`). Their affinity and the agents that can
  # compile all of them decide the owner; when no agent can, the targets
  # emitting one host string share the owner of the one `merge_targets/2` keeps
  # first, an explicit target ahead of query devices, and a replaced query
  # device follows the explicit targets emitting its host.
  defp endpoint_decision(entries, eligible) do
    replacing =
      for %{target: target} = entry <- entries,
          target != nil and eligible.(entry) != [],
          into: MapSet.new(),
          do: endpoint_host(target.host)

    {replaced, rest} =
      Enum.split_with(entries, &(is_nil(&1.target) and MapSet.member?(replacing, &1.host)))

    surviving = Enum.reject(rest, &(eligible.(&1) == []))

    agent_sets = for entry <- surviving, agents = eligible.(entry), is_list(agents), do: agents

    affinity =
      case surviving
           |> Enum.map(& &1.agent_id)
           |> Enum.filter(&(is_binary(&1) and &1 != ""))
           |> Enum.uniq() do
        [affinity] -> affinity
        _none_or_ambiguous -> nil
      end

    case common_agents(agent_sets) do
      [] when agent_sets != [] ->
        deciders =
          surviving
          |> Enum.group_by(&emitted_host/1)
          |> Map.new(fn {emitted, group} -> {emitted, Enum.min_by(group, &decider_rank/1)} end)

        %{
          affinity: affinity,
          rule_agents: agent_sets |> List.flatten() |> Enum.uniq(),
          split:
            for(
              entry <- surviving ++ replaced,
              decider = Map.get(deciders, emitted_host(entry)),
              decider != nil,
              into: %{},
              do: {entry_key(entry), {decider.agent_id, eligible.(decider)}}
            )
        }

      common ->
        %{affinity: affinity, rule_agents: common, split: %{}}
    end
  end

  defp emitted_host(%{target: nil, host: host}), do: host
  defp emitted_host(%{target: target} = entry), do: endpoint_host(target.host) || entry_key(entry)

  defp decider_rank(%{target: nil, identity: uid}), do: {1, uid}
  defp decider_rank(%{target: target}), do: {0, target.name, target.id}

  defp common_agents([]), do: []

  defp common_agents([first | rest]),
    do: Enum.reduce(rest, first, fn agents, common -> Enum.filter(common, &(&1 in agents)) end)

  defp query_selected_uids(_profile, [], _actor), do: {:ok, MapSet.new()}

  defp query_selected_uids(profile, device_uids, actor) do
    with query when is_binary(query) <- target_query(profile),
         query = String.trim(query),
         {:ok, ast} <- SRQLAst.parse(query) do
      entity = SRQLAst.entity(query)
      field = if entity == "interfaces", do: "device_id", else: "uid"
      filter = %{"field" => field, "op" => "in", "value" => device_uids}
      ast = Map.update(ast, "filters", [filter], &(&1 ++ [filter]))

      reduce_parsed_pages(entity, ast, actor, MapSet.new(), fn devices, selected ->
        {:cont, Enum.reduce(devices, selected, &MapSet.put(&2, &1.uid))}
      end)
    else
      _no_query_or_unparseable -> {:ok, MapSet.new()}
    end
  end

  defp normalize_target_host(host) when is_binary(host) do
    case String.trim(host) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_target_host(_host), do: nil

  defp compile_profile_target(%SNMPTarget{} = target, target_oids, profile, actor, opts) do
    agent_id = Keyword.get(opts, :agent_id)
    subject = {:snmp_target_ambiguous_oid, target.id, agent_id}

    case target_oids do
      {:ok, []} ->
        WarningLedger.forget(subject)
        {:ok, nil}

      {:ok, oids} ->
        WarningLedger.forget(subject)
        oids = ensure_packet_counter_oids(oids)
        compile_polled_target(target, oids, profile, actor, opts)

      {:error, conflict} ->
        owner = "SNMP target \"#{target.name}\" in profile \"#{profile.name}\""
        report_ambiguous_oid(subject, conflict, owner, profile, target.id)
        {:ok, nil}
    end
  end

  defp compile_profile_target(_, _, _, _, _), do: {:ok, nil}

  defp compile_polled_target(target, oids, profile, actor, opts) do
    case profile_target_credential(target, profile, actor, opts) do
      {:error, reason} ->
        if CredentialResolver.credential_read_failure?(reason) do
          Logger.error(
            "SNMPCompiler: target #{target.id} credential read failed - #{inspect(reason)}"
          )

          {:error, {:credential_resolution_failed, reason}}
        else
          log_credential_refusal("target", target.id, reason)
          {:ok, nil}
        end

      credential ->
        version =
          if is_map(credential),
            do: Map.get(credential, :version, target.version),
            else: target.version

        base_target = %{
          "id" => target.id,
          "name" => target.name,
          "host" => target.host,
          "port" => target.port,
          "version" => ProtocolFormatter.version(version),
          "poll_interval_seconds" => profile.poll_interval,
          "timeout_seconds" => profile.timeout,
          "retries" => profile.retries,
          "oids" => oids
        }

        agent_id = Keyword.get(opts, :agent_id)

        if CredentialResolver.credential_complete?(credential) do
          WarningLedger.forget({:snmp_target_without_credential, target.id, agent_id})
          {:ok, apply_snmp_auth(base_target, version, credential)}
        else
          report_target_without_credential(target, profile, agent_id)
          {:ok, nil}
        end
    end
  end

  # An explicit target without a usable credential is not polled. As with a
  # profile whose templates name no OID, the counter fires on every such
  # compile and the log line when the condition starts.
  defp report_target_without_credential(target, profile, agent_id) do
    :telemetry.execute(
      [:serviceradar, :snmp, :target_without_credential],
      %{count: 1},
      %{
        target_id: target.id,
        target_name: target.name,
        profile_id: profile.id,
        profile_name: profile.name,
        agent_id: agent_id
      }
    )

    if WarningLedger.changed?({:snmp_target_without_credential, target.id, agent_id}, true) do
      Logger.warning(
        "SNMPCompiler: SNMP target \"#{target.name}\" in profile \"#{profile.name}\" " <>
          "has no usable credential, so it is not polled. It is polled with the SNMP " <>
          "override of the device at its host, else a credential rule whose target " <>
          "query selects that device, else its own credential, else its profile's."
      )
    end
  end

  # The device override, a rule whose target query selects the device at the
  # target's host, the target's own credential, then the profile's
  # (`CredentialResolver.resolve_for_target/4`).
  defp profile_target_credential(target, profile, actor, opts) do
    rule_scopes = Keyword.take(opts, [:agent_id, :partition, :device_uid])

    case CredentialResolver.resolve_for_target(target, profile, actor, rule_scopes) do
      {:ok, %{credential: credential}} -> credential
      {:error, _reason} = error -> error
    end
  end

  # Backfill packet counter OIDs at compile time so existing interface selections that
  # only persisted octet counters begin emitting packet metrics without manual edits.
  defp ensure_packet_counter_oids(oids) when is_list(oids) do
    names = MapSet.new(oids, &Map.get(&1, "name"))
    configured = MapSet.new(oids, &Map.get(&1, "oid"))

    additions =
      oids
      |> sort_oids()
      |> Enum.map(&derive_packet_oid/1)
      |> Enum.reject(&(is_nil(&1) or &1["name"] in names or &1["oid"] in configured))
      |> Enum.uniq_by(& &1["name"])

    sort_oids(oids ++ additions)
  end

  defp derive_packet_oid(%{"name" => name, "oid" => oid})
       when is_binary(name) and is_binary(oid) do
    with {base_oid, if_index} <- split_oid_index(oid),
         packet_name when is_binary(packet_name) <- packet_metric_name(name),
         packet_base when is_binary(packet_base) <- packet_metric_base_oid(base_oid) do
      %{
        "oid" => "#{packet_base}.#{if_index}",
        "name" => packet_name,
        "data_type" => "counter",
        "scale" => 1.0,
        "delta" => true
      }
    else
      _ -> nil
    end
  end

  defp derive_packet_oid(_), do: nil

  defp split_oid_index(oid) when is_binary(oid) do
    case Regex.run(~r/^(.*)\.(\d+)$/, oid) do
      [_, base, idx] ->
        case Integer.parse(idx) do
          {if_index, ""} -> {base, if_index}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp packet_metric_name(name) do
    cond do
      String.starts_with?(name, "ifInOctets") ->
        String.replace_prefix(name, "ifInOctets", "ifInUcastPkts")

      String.starts_with?(name, "ifOutOctets") ->
        String.replace_prefix(name, "ifOutOctets", "ifOutUcastPkts")

      String.starts_with?(name, "ifHCInOctets") ->
        String.replace_prefix(name, "ifHCInOctets", "ifHCInUcastPkts")

      String.starts_with?(name, "ifHCOutOctets") ->
        String.replace_prefix(name, "ifHCOutOctets", "ifHCOutUcastPkts")

      true ->
        nil
    end
  end

  defp packet_metric_base_oid(base_oid) do
    cond do
      String.ends_with?(base_oid, ".1.3.6.1.2.1.2.2.1.10") ->
        ".1.3.6.1.2.1.2.2.1.11"

      String.ends_with?(base_oid, ".1.3.6.1.2.1.2.2.1.16") ->
        ".1.3.6.1.2.1.2.2.1.17"

      String.ends_with?(base_oid, ".1.3.6.1.2.1.31.1.1.1.6") ->
        ".1.3.6.1.2.1.31.1.1.1.7"

      String.ends_with?(base_oid, ".1.3.6.1.2.1.31.1.1.1.10") ->
        ".1.3.6.1.2.1.31.1.1.1.11"

      true ->
        nil
    end
  end

  defp merge_targets(primary, secondary) do
    primary_by_key =
      Enum.reduce(primary, %{}, fn target, acc ->
        Map.put_new(acc, target_merge_key(target), target)
      end)

    secondary
    |> Enum.reduce(primary_by_key, fn target, acc ->
      key = target_merge_key(target)

      case Map.fetch(acc, key) do
        {:ok, existing} ->
          if Map.has_key?(primary_by_key, key) do
            Map.put(acc, key, merge_target_oids(existing, Map.get(target, "oids", [])))
          else
            acc
          end

        :error ->
          Map.put(acc, key, target)
      end
    end)
    |> Map.values()
  end

  defp target_merge_key(target) do
    endpoint_host(Map.get(target, "host")) ||
      Map.get(target, "name") ||
      Map.get(target, "id") ||
      Ash.UUIDv7.generate()
  end

  defp merge_target_oids(target, []), do: target

  defp merge_target_oids(target, extra_oids) when is_list(extra_oids) do
    existing_oids = Map.get(target, "oids", [])

    existing_canonical =
      existing_oids
      |> Enum.map(&SNMPOIDConfig.canonical_oid(Map.get(&1, "oid")))
      |> Enum.filter(&is_binary/1)

    existing_set = MapSet.new(existing_canonical)

    {additions, _seen} =
      Enum.reduce(extra_oids, {[], existing_set}, fn oid_entry, {acc, seen} ->
        oid = SNMPOIDConfig.canonical_oid(Map.get(oid_entry, "oid"))

        if is_binary(oid) and not oid_covered?(oid, seen, existing_canonical) do
          {[oid_entry | acc], MapSet.put(seen, oid)}
        else
          {acc, seen}
        end
      end)

    case additions do
      [] -> target
      _ -> Map.put(target, "oids", sort_oids(existing_oids ++ additions))
    end
  end

  defp merge_target_oids(target, _extra_oids), do: target

  # Skip template OIDs already present verbatim or as a walk/prefix covering an
  # explicit per-instance OID (for example, explicit .31.1.1.1.6.29 covers the
  # walked .31.1.1.1.6 table column without bypassing per-ifindex scoping).
  defp oid_covered?(oid, seen, existing_canonical) do
    if MapSet.member?(seen, oid) do
      true
    else
      prefix = oid <> "."
      Enum.any?(existing_canonical, &String.starts_with?(&1, prefix))
    end
  end

  defp sort_targets(targets) when is_list(targets) do
    Enum.sort_by(targets, &target_sort_key/1)
  end

  @doc """
  Rewrites compiled target names into the form the agent will accept.

  The agent admits only `[A-Za-z0-9_-]` in a target name, caps it at 128 bytes,
  and rejects duplicates (`isValidNameChar` and `validateTargetName` in
  `go/pkg/agent/snmp/config.go`). Target names here come from
  `device.name || device.hostname || device.uid`, none of which is constrained
  that way: every FQDN-named device carries dots and a device uid carries
  colons.

  This is public because it encodes a contract defined in another language in
  another directory, and that contract is worth being able to state and test
  directly rather than only through a compile.
  """
  @spec sanitize_target_names([map()]) :: [map()]
  def sanitize_target_names(targets) when is_list(targets) do
    targets
    |> Enum.map_reduce(MapSet.new(), fn target, seen ->
      name = target |> Map.get("name") |> sanitize_target_name(Map.get(target, "id"))

      name =
        if MapSet.member?(seen, name),
          do: disambiguate_target_name(name, Map.get(target, "id")),
          else: name

      {Map.put(target, "name", name), MapSet.put(seen, name)}
    end)
    |> elem(0)
  end

  # Falls back when the scrubbed name carries no alphanumeric character at all,
  # not merely when it is empty. A name of "..." scrubs to "___", which the
  # agent accepts but which identifies nothing to an operator reading target
  # status - and every such device scrubs to the same string.
  defp sanitize_target_name(name, id) do
    scrubbed = scrub_target_name(name)

    if meaningful_target_name?(scrubbed) do
      scrubbed
    else
      id |> scrub_target_name() |> fallback_target_name(scrubbed)
    end
  end

  defp meaningful_target_name?(value), do: String.match?(value, ~r/[A-Za-z0-9]/)

  defp scrub_target_name(value) when is_binary(value) do
    value
    |> String.replace(~r/[^A-Za-z0-9_-]/, "_")
    |> String.slice(0, @max_target_name_length)
  end

  defp scrub_target_name(_value), do: ""

  defp fallback_target_name(from_id, last_resort) do
    cond do
      meaningful_target_name?(from_id) -> from_id
      last_resort != "" -> last_resort
      true -> "target"
    end
  end

  # Sanitizing can map two distinct devices onto one name (`a.b` and `a_b` both
  # become `a_b`), and the agent keys collectors, aggregators, and status by
  # target name - so a collision silently drops one device's polling rather than
  # erroring. The suffix is derived from the device uid so it stays stable
  # across compiles instead of shifting with list position.
  defp disambiguate_target_name(name, id) do
    suffix = id |> to_string() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

    base = String.slice(name, 0, @max_target_name_length - 9)

    base <> "_" <> String.slice(suffix, 0, 8)
  end

  defp sort_oids(oids) when is_list(oids) do
    Enum.sort_by(oids, fn oid ->
      {Map.get(oid, "name", ""), Map.get(oid, "oid", "")}
    end)
  end

  defp target_sort_key(target) do
    {
      Map.get(target, "host", ""),
      Map.get(target, "name", ""),
      Map.get(target, "id", "")
    }
  end

  defp log_credential_refusal(kind, id, reason) do
    Logger.warning(
      "SNMPCompiler: skipping #{kind} #{id} because credential resolution refused - #{inspect(reason)}"
    )
  end

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(_), do: true

  # Compile SNMPv3 authentication parameters
  defp compile_v3_auth(credential) do
    %{
      "username" => Map.get(credential, :username),
      "security_level" => ProtocolFormatter.security_level(Map.get(credential, :security_level)),
      "auth_protocol" =>
        ProtocolFormatter.auth_protocol(Map.get(credential, :auth_protocol), style: :hyphenated),
      "auth_password" => Map.get(credential, :auth_password),
      "priv_protocol" =>
        ProtocolFormatter.priv_protocol(Map.get(credential, :priv_protocol), style: :hyphenated),
      "priv_password" => Map.get(credential, :priv_password)
    }
  end

  @disabled_config_base %{
    "enabled" => false,
    "profile_id" => nil,
    "profile_name" => nil,
    "targets" => []
  }
  @disabled_config Map.put(
                     @disabled_config_base,
                     "config_hash",
                     Compiler.content_hash(@disabled_config_base)
                   )

  @doc """
  Returns disabled SNMP configuration when no profile is assigned.
  """
  @spec disabled_config() :: map()
  def disabled_config do
    @disabled_config
  end

  @doc """
  Returns the owning agent UID for an SNMP target given a canonical target key,
  an optional preferred affinity agent UID (such as `device.agent_id`), and the
  eligible polling pool.

  Prefers `affinity_agent_id` when it is in `eligible_agents` to preserve
  reachability for discovered devices. Otherwise selects deterministically via
  SHA-256 rendezvous (HRW) hashing, matching
  `ServiceRadar.Plugins.PolicyAssignmentPlanner`.

  Returns `nil` when `eligible_agents` is `nil` or empty.
  """
  @spec target_owner_agent(String.t(), String.t() | nil, [String.t()] | nil) :: String.t() | nil
  def target_owner_agent(_canonical_key, _affinity_agent_id, nil), do: nil
  def target_owner_agent(_canonical_key, _affinity_agent_id, []), do: nil
  def target_owner_agent(_canonical_key, _affinity_agent_id, [only]), do: only

  def target_owner_agent(canonical_key, affinity_agent_id, eligible_agents)
      when is_binary(canonical_key) and is_list(eligible_agents) do
    if is_binary(affinity_agent_id) and affinity_agent_id != "" and
         affinity_agent_id in eligible_agents do
      affinity_agent_id
    else
      Enum.max_by(eligible_agents, fn agent_uid ->
        {:crypto.hash(:sha256, "shard:v1:" <> canonical_key <> <<0>> <> agent_uid), agent_uid}
      end)
    end
  end

  defp resolve_polling_pool(profile, partition, agent_id, actor) do
    case normalize_agent_id(agent_id) do
      nil ->
        {:ok, nil}

      self_id ->
        candidates =
          case declared_profile_agents(profile) do
            [] ->
              case online_agents_in_partition(partition) do
                {:ok, snmp_online, [_ | _] = online} ->
                  snmp_online |> with_unlisted_self(self_id, online) |> Enum.sort()

                _none_online_or_unavailable ->
                  [self_id]
              end

            declared ->
              intersect_polling_pool(declared, online_agents_in_partition(partition), self_id)
          end

        compiling_agents(candidates, profile, partition, self_id, actor)
    end
  end

  # Only an agent that resolves this profile and is not refused by its target
  # limit compiles the profile's targets; any other agent in the pool would own
  # targets it never polls. A failed read fails the compile rather than
  # deciding ownership on a guess.
  defp compiling_agents([_, _ | _] = candidates, profile, partition, self_id, actor) do
    peers = Enum.reject(candidates, &(&1 == self_id))

    with {:ok, resolving} <- peers_resolving_profile(peers, profile, actor),
         {:ok, refused} <- TargetLimit.refused_agents(profile, resolving, partition) do
      eligible = MapSet.difference(MapSet.new(resolving), MapSet.new(refused))
      {:ok, Enum.filter(candidates, &(&1 == self_id or MapSet.member?(eligible, &1)))}
    else
      {:error, reason} ->
        Logger.error("SNMPCompiler: polling pool resolution failed - #{inspect(reason)}")
        {:error, {:polling_pool_resolution_failed, reason}}
    end
  end

  defp compiling_agents(candidates, _profile, _partition, _self_id, _actor), do: {:ok, candidates}

  defp peers_resolving_profile(peers, profile, actor) do
    Enum.reduce_while(peers, {:ok, []}, fn peer, {:ok, resolving} ->
      case resolves_profile?(peer, profile, actor) do
        {:ok, true} -> {:cont, {:ok, [peer | resolving]}}
        {:ok, false} -> {:cont, {:ok, resolving}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp resolves_profile?(agent_id, profile, actor) do
    profile_id = profile.id

    with {:ok, agent} <-
           InfrastructureAgent.get_by_uid(agent_id, actor: actor, not_found_error?: false),
         {:ok, resolved} <- fetch_profile(agent && agent.device_uid, agent_id, actor) do
      {:ok, match?(%{id: ^profile_id, enabled: true}, resolved)}
    end
  end

  defp intersect_polling_pool(declared, {:ok, snmp_online, [_ | _] = online}, self_id) do
    active = Enum.filter(declared, &(&1 in snmp_online))

    pool =
      if self_id in declared do
        with_unlisted_self(active, self_id, online)
      else
        active
      end

    Enum.sort(pool)
  end

  defp intersect_polling_pool(declared, _unavailable_or_empty, _self_id), do: declared

  defp with_unlisted_self(agents, self_id, online) do
    if self_id in online, do: agents, else: Enum.uniq([self_id | agents])
  end

  defp declared_profile_agents(profile) when is_map(profile) do
    profile
    |> Map.get(:agent_ids, Map.get(profile, "agent_ids", []))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp declared_profile_agents(_profile), do: []

  defp normalize_agent_id(agent_id) when is_binary(agent_id) do
    case String.trim(agent_id) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_agent_id(_agent_id), do: nil

  defp online_agents_in_partition(partition) when is_binary(partition) and partition != "" do
    sessions =
      partition
      |> AgentCommandBus.list_online_agents_for_assignment(nil)
      |> Enum.filter(&(is_binary(&1.agent_id) and &1.agent_id != ""))

    snmp_agents =
      for session <- sessions, "snmp" in List.wrap(session.capabilities), do: session.agent_id

    {:ok, Enum.sort(snmp_agents), Enum.map(sessions, & &1.agent_id)}
  rescue
    error ->
      Logger.debug("SNMPCompiler: online agent lookup failed for #{partition}: #{inspect(error)}")
      :unavailable
  catch
    :exit, reason ->
      Logger.debug(
        "SNMPCompiler: online agent lookup exited for #{partition}: #{inspect(reason)}"
      )

      :unavailable
  end

  defp online_agents_in_partition(_partition), do: :unavailable

  @doc """
  Returns the concrete target/agent overlap when an unsharded SNMP profile
  compile could poll the same target from more than one agent, or `nil` when
  ownership is deterministically deduplicated.

  When `opts[:agent_id]` is provided, `SNMPCompiler` shards targets across the
  eligible pool so each target has a single owner and no overlap warning is
  emitted. Callers without an `agent_id` context still see the unsharded
  multi-agent overlap.
  """
  @spec duplicate_polling_warning(map(), map(), keyword()) :: map() | nil
  def duplicate_polling_warning(profile, config, opts \\ [])

  def duplicate_polling_warning(profile, config, opts) when is_map(profile) and is_map(config) do
    agent_id = normalize_agent_id(Keyword.get(opts, :agent_id))
    agent_uids = declared_profile_agents(profile)

    target_uids =
      config
      |> Map.get("targets", [])
      |> List.wrap()
      |> Enum.map(&Map.get(&1, "id"))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if is_nil(agent_id) and target_uids != [] and length(agent_uids) > 1 do
      %{
        profile_id: Map.get(profile, :id, Map.get(profile, "id")),
        profile_name: Map.get(profile, :name, Map.get(profile, "name")),
        agent_scope: :pinned_agents,
        agent_uids: agent_uids,
        target_count: length(target_uids)
      }
    end
  end

  def duplicate_polling_warning(_profile, _config, _opts), do: nil

  defp publish_duplicate_polling_warning(profile, config, opts) do
    case duplicate_polling_warning(profile, config, opts) do
      nil ->
        :ok

      warning ->
        :telemetry.execute(
          [:serviceradar, :snmp, :config_hygiene],
          %{
            duplicate_targets: warning.target_count,
            duplicate_agents: length(warning.agent_uids)
          },
          warning
        )

        Logger.warning("SNMP profile assigns the same targets to multiple agents",
          profile_id: warning.profile_id,
          profile_name: warning.profile_name,
          agent_scope: warning.agent_scope,
          agent_uids: warning.agent_uids,
          target_count: warning.target_count
        )

        :ok
    end
  end

  # Get the default profile, gated by agent_ids.
  #
  # The :get_default read intentionally has no agent filter (it is the
  # all-agents fallback). We apply the agent_ids gate here, after the read, so
  # the read action stays usable by other call sites (e.g. web-ng set_default):
  #
  #   - agent_ids == []         => default applies to all agents (legacy)
  #   - agent_id in agent_ids   => default applies to this agent
  #   - otherwise               => nil (caller falls through to disabled_config)
  defp get_default_profile(agent_id, actor) do
    query =
      SNMPProfile
      |> Ash.Query.for_read(:get_default, %{})
      |> CredentialResolver.select_credential_presence()

    case Ash.read_one(query, actor: actor) do
      {:ok, profile} ->
        {:ok,
         if(profile_applies_to_agent?(profile, agent_id),
           do: CredentialResolver.credential_presence(profile)
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns true when a profile applies to the given agent.

  A profile with an empty `agent_ids` applies to every agent (legacy behavior).
  A profile with a non-empty `agent_ids` applies only to the listed agent UIDs.
  """
  @spec profile_applies_to_agent?(SNMPProfile.t() | map() | nil, String.t() | nil) :: boolean()
  def profile_applies_to_agent?(%{agent_ids: agent_ids}, agent_id) when is_list(agent_ids) do
    agent_ids == [] or (is_binary(agent_id) and agent_id in agent_ids)
  end

  def profile_applies_to_agent?(_profile, _agent_id), do: true

  defp repo_ready? do
    Application.get_env(:serviceradar_core, :repo_enabled, true) != false and
      is_pid(Process.whereis(Repo))
  end
end
