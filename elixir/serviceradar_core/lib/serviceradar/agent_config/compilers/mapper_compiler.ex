defmodule ServiceRadar.AgentConfig.Compilers.MapperCompiler do
  @moduledoc """
  Compiler for mapper discovery configurations.

  Transforms mapper discovery jobs into the JSON schema expected by the mapper
  discovery engine.
  """

  @behaviour ServiceRadar.AgentConfig.Compiler

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compiler
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialRulePreview
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.NetworkDiscovery.Validations.ControllerCredential
  alias ServiceRadar.Plugins.ValueUtils
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  require Ash.Query
  require Logger

  @proxmox_provider "proxmox"
  @proxmox_candidate_probe_option "proxmox_candidate_probe_enabled"
  @default_workers 20
  @default_timeout "30s"
  @default_retries 3
  @default_max_active_jobs 100
  @default_result_retention "24h"

  # Target credentials are resolved a batch of devices at a time, so the reads
  # depend on the number of batches and not on the number of devices.
  @credential_batch_size 250

  @impl true
  def config_type, do: :mapper

  @impl true
  def source_resources do
    [
      MapperJob,
      MapperSeed,
      MapperUnifiController,
      MapperMikrotikController,
      Device,
      DeviceAliasState,
      SNMPProfile,
      NetworkCredentialRule,
      NetworkCredentialSecret
    ]
  end

  @impl true
  def compile(partition, agent_id, opts \\ []) do
    actor = opts[:actor] || SystemActor.system(:mapper_compiler)
    broker = [actor: actor, audit_sink: opts[:audit_sink]]

    jobs = load_jobs(partition, agent_id, actor)

    # A failed credential read fails the compile: delivering a config that
    # differs from what the data says would be cached by ConfigServer.
    with {:ok, targets} <- credential_targets(jobs, opts, actor),
         {:ok, base_credentials} <- job_base_credentials(jobs, broker),
         {:ok, target_specific} <-
           target_specific_credentials(jobs, targets, partition, agent_id, broker),
         {:ok, mikrotik_controllers} <- load_mikrotik_controllers(jobs, broker),
         {:ok, unifi_controllers} <- load_unifi_controllers(jobs, partition, agent_id, broker),
         {:ok, proxmox_candidate_probe?} <-
           proxmox_candidate_probe_enabled?(partition, agent_id, actor) do
      config = %{
        "workers" => @default_workers,
        "timeout" => @default_timeout,
        "retries" => @default_retries,
        "max_active_jobs" => @default_max_active_jobs,
        "result_retention" => @default_result_retention,
        "scheduled_jobs" =>
          Enum.map(jobs, fn job ->
            credentials =
              base_credentials
              |> Map.fetch!(job.id)
              |> Map.put("target_specific", target_specific)

            compile_job(job, credentials, proxmox_candidate_probe?)
          end),
        "mikrotik_apis" => mikrotik_controllers,
        "unifi_apis" => unifi_controllers
      }

      {:ok, Map.put(config, "config_hash", Compiler.content_hash(config))}
    end
  rescue
    e ->
      Logger.error("MapperCompiler: error compiling config - #{inspect(e)}")
      {:error, {:compilation_error, e}}
  end

  # Rows come back in no particular order, and the collector restarts its timers
  # when a list in its configuration changes order.
  defp load_jobs(partition, agent_id, actor) do
    MapperJob
    |> Ash.Query.for_read(:for_agent_partition, %{agent_id: agent_id, partition: partition},
      actor: actor
    )
    |> Ash.Query.load([:seeds, :unifi_controllers, :mikrotik_controllers])
    |> Ash.read!()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(fn job ->
      %{
        job
        | unifi_controllers: Enum.sort_by(job.unifi_controllers, & &1.id),
          mikrotik_controllers: Enum.sort_by(job.mikrotik_controllers, & &1.id)
      }
    end)
  end

  defp load_mikrotik_controllers(jobs, broker) do
    jobs
    |> Enum.flat_map(fn job ->
      job.mikrotik_controllers || []
    end)
    |> reduce_compiled(&compile_mikrotik_controller(&1, broker))
  end

  defp compile_mikrotik_controller(controller, broker) do
    with {:ok, password} <- mikrotik_password(controller, broker) do
      {:ok,
       %{
         "base_url" => controller.base_url,
         "username" => controller.username,
         "password" => password,
         "name" => controller.name,
         "insecure_skip_verify" => controller.insecure_skip_verify
       }}
    end
  end

  # A credential that is not a MikroTik one is not sent. The empty password
  # affects this controller only and leaves the agent's other jobs running.
  defp mikrotik_password(%{credential_secret_id: id} = controller, broker) when is_binary(id) do
    case NetworkCredentialSecret.get_by_id(id, actor: broker[:actor]) do
      {:ok, secret} ->
        if ControllerCredential.usable?(:mikrotik, secret) do
          resolve_mapper_controller_secret(controller, id, broker, [
            "password",
            "value",
            "secret"
          ])
        else
          Logger.warning(
            "MapperCompiler: credential #{id} is not a MikroTik credential; not sending it for controller #{controller.id}"
          )

          {:ok, ""}
        end

      {:error, reason} ->
        if CredentialResolver.credential_read_failure?(reason),
          do: {:error, {:credential_resolution_failed, reason}},
          else: {:ok, ""}
    end
  end

  defp mikrotik_password(controller, _broker), do: {:ok, string_or_empty(controller.password)}

  defp load_unifi_controllers(jobs, partition, agent_id, broker) do
    actor = broker[:actor]
    controllers = Enum.flat_map(jobs, &(&1.unifi_controllers || []))

    rules = unifi_rules(controllers, agent_id, actor)

    with {:ok, bindings} <- unifi_rule_bindings(controllers, rules, partition, actor) do
      reduce_compiled(controllers, &compile_unifi_controller(&1, bindings, broker))
    end
  end

  defp unifi_rule_bindings(_controllers, [], _partition, _actor), do: {:ok, %{}}

  defp unifi_rule_bindings(controllers, rules, partition, actor) do
    hosts =
      for %{credential_secret_id: nil} = controller <- controllers,
          host when host not in [nil, ""] <- [URI.parse(controller.base_url).host],
          do: {controller.id, host}

    {ips, names} = hosts |> Enum.map(&elem(&1, 1)) |> split_hosts()

    with {:ok, by_ip} <- DeviceLookup.batch_live_holders(ips, partition, actor),
         {:ok, by_name} <- DeviceLookup.batch_live_names(names, partition, actor) do
      bindings =
        for {controller_id, host} <- hosts,
            candidates = List.wrap(by_ip[host] || by_name[String.downcase(host)]),
            {secret_id, _} <- [matching_unifi_rule(rules, candidates)],
            into: %{},
            do: {controller_id, secret_id}

      {:ok, bindings}
    end
  end

  defp matching_unifi_rule(rules, candidates) do
    Enum.find(rules, fn {_id, targets} ->
      Enum.any?(candidates, &MapSet.member?(targets, &1))
    end)
  end

  defp unifi_rules(controllers, agent_id, actor) do
    if is_binary(agent_id) and agent_id != "" and
         Enum.any?(controllers, &is_nil(&1.credential_secret_id)) do
      case NetworkCredentialRule.list_enabled_for_scope("unifi", :agent, agent_id, actor: actor) do
        {:ok, rules} ->
          rules
          |> Enum.filter(&(&1.purpose == "mapper_discovery" and &1.auth_method == "api_token"))
          |> Enum.flat_map(&preview_unifi_rule/1)

        {:error, reason} ->
          Logger.warning("MapperCompiler: failed to list UniFi rules - #{inspect(reason)}")
          []
      end
    else
      []
    end
  end

  defp preview_unifi_rule(rule) do
    case NetworkCredentialRulePreview.preview_rule(rule, sample_limit: 0) do
      {:ok, preview} ->
        [{rule.secret_id, preview.scoped_device_uids}]

      {:error, reason} ->
        Logger.warning(
          "MapperCompiler: failed to preview UniFi rule #{rule.id} - #{inspect(reason)}"
        )

        []
    end
  end

  defp unifi_key(%{credential_secret_id: id} = controller, _, broker) when is_binary(id),
    do: unifi_secret(controller, id, [:api_token, :opaque], broker, :empty_key)

  defp unifi_key(controller, bindings, broker) do
    case Map.fetch(bindings, controller.id) do
      {:ok, id} -> unifi_secret(controller, id, [:api_token], broker, :error)
      :error -> {:ok, string_or_empty(controller.api_key)}
    end
  end

  defp unifi_secret(controller, id, kinds, broker, on_failure) do
    with {:ok, %{provider: "unifi", credential_kind: kind}} <-
           NetworkCredentialSecret.get_by_id(id, actor: broker[:actor]),
         true <- kind in kinds,
         {:ok, key} <-
           resolve_mapper_controller_secret(
             controller,
             id,
             broker,
             ["api_key", "token", "value", "secret"],
             on_failure
           ) do
      {:ok, key}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_unifi_credential}
    end
  end

  defp compile_unifi_controller(controller, bindings, broker) do
    with {:ok, api_key} <- unifi_key(controller, bindings, broker) do
      {:ok,
       %{
         "base_url" => controller.base_url,
         "api_key" => api_key,
         "name" => controller.name,
         "insecure_skip_verify" => controller.insecure_skip_verify
       }}
    end
  end

  defp reduce_compiled(records, fun) do
    records
    |> Enum.reduce_while({:ok, []}, fn record, {:ok, acc} ->
      case fun.(record) do
        {:ok, compiled} -> {:cont, {:ok, [compiled | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, compiled} -> {:ok, Enum.reverse(compiled)}
      error -> error
    end
  end

  defp resolve_mapper_controller_secret(
         controller,
         secret_id,
         broker,
         payload_keys,
         on_failure \\ :empty_key
       ) do
    broker_opts =
      broker ++
        [
          audit?: true,
          consumer_kind: :mapper,
          consumer_id: mapper_controller_consumer_id(controller),
          purpose: "mapper_discovery",
          target_kind: :mapper_controller,
          target_id: mapper_controller_consumer_id(controller),
          resolution_location: :control_plane
        ]

    case SecretBroker.resolve_network_credential_secret(secret_id, broker_opts) do
      {:ok, %{value: payload}} ->
        {:ok, payload_secret_value(payload, payload_keys)}

      {:error, reason} ->
        if on_failure == :error or CredentialResolver.credential_read_failure?(reason) do
          Logger.error(
            "MapperCompiler: mapper controller credential resolution failed for #{secret_id} - #{inspect(reason)}"
          )

          {:error, {:credential_resolution_failed, reason}}
        else
          Logger.warning(
            "MapperCompiler: failed to resolve mapper controller broker credential #{secret_id} - #{inspect(reason)}"
          )

          {:ok, ""}
        end
    end
  end

  defp mapper_controller_consumer_id(%MapperMikrotikController{id: id}),
    do: "mapper_mikrotik_controller:#{id}"

  defp mapper_controller_consumer_id(%MapperUnifiController{id: id}),
    do: "mapper_unifi_controller:#{id}"

  defp mapper_controller_consumer_id(%{id: id}), do: "mapper_controller:#{id}"

  defp payload_secret_value(payload, payload_keys) when is_binary(payload) do
    trimmed = String.trim(payload)

    case Jason.decode(trimmed) do
      {:ok, decoded} when is_map(decoded) ->
        decoded
        |> first_payload_value(payload_keys)
        |> string_or_empty()

      _ ->
        trimmed
    end
  end

  defp payload_secret_value(_payload, _payload_keys), do: ""

  defp first_payload_value(payload, payload_keys) do
    Enum.find_value(payload_keys, fn key ->
      Map.get(payload, key) || Map.get(payload, known_payload_atom_key(key))
    end)
  end

  defp known_payload_atom_key("api_key"), do: :api_key
  defp known_payload_atom_key("password"), do: :password
  defp known_payload_atom_key("token"), do: :token
  defp known_payload_atom_key("value"), do: :value
  defp known_payload_atom_key("secret"), do: :secret
  defp known_payload_atom_key(_key), do: nil

  defp compile_job(job, credentials, proxmox_candidate_probe?) do
    mikrotik_controllers = job.mikrotik_controllers || []
    dynamic? = MapperTargets.dynamic?(job)
    seeds = if dynamic?, do: [], else: MapperTargets.manual_seeds(job)
    unifi_controllers = job.unifi_controllers || []

    mikrotik_api_names =
      mikrotik_controllers |> Enum.map(& &1.name) |> Enum.reject(&nil_or_blank?/1)

    mikrotik_api_urls =
      mikrotik_controllers |> Enum.map(& &1.base_url) |> Enum.reject(&nil_or_blank?/1)

    unifi_api_names = unifi_controllers |> Enum.map(& &1.name) |> Enum.reject(&nil_or_blank?/1)
    unifi_api_urls = unifi_controllers |> Enum.map(& &1.base_url) |> Enum.reject(&nil_or_blank?/1)

    options = MapperTargets.collector_options(job)

    options =
      options
      |> Map.put_new("mapper_job_id", to_string(job.id))
      |> Map.put_new("mapper_job_name", job.name)
      |> maybe_put_csv_option("mikrotik_api_names", mikrotik_api_names)
      |> maybe_put_csv_option("mikrotik_api_urls", mikrotik_api_urls)
      |> maybe_put_csv_option("unifi_api_names", unifi_api_names)
      |> maybe_put_csv_option("unifi_api_urls", unifi_api_urls)
      |> maybe_enable_proxmox_candidate_probe(job, proxmox_candidate_probe?)

    %{
      "name" => job.name,
      "interval" => job.interval,
      "enabled" => job.enabled and not dynamic?,
      "seeds" => seeds,
      "type" => Atom.to_string(job.discovery_type),
      "discovery_mode" => Atom.to_string(job.discovery_mode),
      "credentials" => credentials,
      "concurrency" => job.concurrency,
      "timeout" => job.timeout,
      "retries" => job.retries,
      "options" => options
    }
  end

  defp maybe_put_csv_option(options, _key, []), do: options

  defp maybe_put_csv_option(options, key, values) when is_list(values) do
    csv = values |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.join(",")

    if csv == "" do
      options
    else
      Map.put_new(options, key, csv)
    end
  end

  defp maybe_enable_proxmox_candidate_probe(options, _job, false), do: options

  defp maybe_enable_proxmox_candidate_probe(options, %{discovery_mode: :snmp}, true), do: options

  defp maybe_enable_proxmox_candidate_probe(options, _job, true) do
    Map.put(options, @proxmox_candidate_probe_option, "true")
  end

  defp nil_or_blank?(nil), do: true
  defp nil_or_blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp nil_or_blank?(_), do: false

  defp string_or_empty(nil), do: ""
  defp string_or_empty(value) when is_binary(value), do: value
  defp string_or_empty(value), do: to_string(value)

  # Each job's base credential is the SNMP credential the job references, and
  # nothing else: it is what the mapper uses for every address that has no
  # per-device credential. A job without one, and an API-only job, gets `{}`,
  # which the mapper refuses to speak SNMP with - never a v2c credential with no
  # community. A failed credential read fails the compile; a deterministic
  # refusal (broker policy, unknown security level) leaves only that job without
  # a usable credential.
  defp job_base_credentials(jobs, broker) do
    Enum.reduce_while(jobs, {:ok, %{}}, fn job, {:ok, acc} ->
      case job_base_credential(job, broker) do
        {:ok, encoded} -> {:cont, {:ok, Map.put(acc, job.id, encoded)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp job_base_credential(
         %{discovery_mode: mode, snmp_credential_secret_id: secret_id} = job,
         broker
       )
       when mode in [:snmp, :snmp_api] and is_binary(secret_id) do
    %{version: nil, credential_secret_id: secret_id}
    |> CredentialResolver.build_credential(broker[:actor],
      audit_sink: broker[:audit_sink],
      consumer_id: "mapper_job:#{job.id}",
      target_kind: "mapper_job",
      target_id: to_string(job.id),
      purpose: "mapper_discovery"
    )
    |> encode_job_credential(job)
  end

  defp job_base_credential(_job, _broker), do: {:ok, %{}}

  defp encode_job_credential({:error, reason}, job) do
    if CredentialResolver.credential_read_failure?(reason) do
      Logger.error(
        "MapperCompiler: SNMP credential read failed for discovery job #{job.name} - #{inspect(reason)}"
      )

      {:error, {:credential_resolution_failed, reason}}
    else
      Logger.warning(
        "MapperCompiler: SNMP credential refused for discovery job #{job.name} - #{inspect(reason)}; not probing addresses without a device credential"
      )

      {:ok, %{}}
    end
  end

  defp encode_job_credential(nil, _job), do: {:ok, %{}}

  defp encode_job_credential(credential, job) when is_map(credential) do
    case CredentialResolver.to_mapper_credentials(credential) do
      {:ok, encoded} ->
        {:ok, encoded}

      {:error, reason} ->
        Logger.warning(
          "MapperCompiler: refusing SNMP credential with unknown security level for discovery job #{job.name} - #{inspect(reason)}"
        )

        {:ok, %{}}
    end
  end

  # The dispatch path supplies the exact resolved addresses. Evaluating SRQL
  # again here could bind credentials for a different set of devices.
  defp credential_targets(jobs, opts, actor) do
    selection = opts[:mapper_selection]

    if is_nil(selection) or Enum.any?(jobs, &MapperTargets.current?(&1, selection)) do
      selected =
        jobs
        |> Enum.filter(&query_credentials?/1)
        |> Enum.uniq_by(&MapperTargets.query/1)
        |> Map.new(&{MapperTargets.query(&1), selected_devices(&1, selection, actor)})

      {seeds, devices} = jobs |> Enum.map(&job_targets(&1, selected)) |> Enum.unzip()
      {:ok, %{seeds: Enum.concat(seeds), devices: Enum.concat(devices)}}
    else
      {:error, :mapper_job_changed}
    end
  end

  defp snmp_job?(job), do: job.discovery_mode in [:snmp, :snmp_api]

  defp query_credentials?(job), do: snmp_job?(job) and MapperTargets.dynamic?(job)

  defp job_targets(job, selected) do
    manual = MapperTargets.manual_seeds(job)

    if query_credentials?(job) do
      devices = Map.fetch!(selected, MapperTargets.query(job))

      case MapperTargets.run_seeds(job, manual, devices) do
        {:ok, seeds} ->
          {seeds, devices}

        {:error, _} ->
          Logger.warning("MapperCompiler: seed list too large for job #{job.id}")
          {[], []}
      end
    else
      {manual, []}
    end
  end

  defp selected_devices(job, selection, actor) do
    query = MapperTargets.query(job)

    if selection && selection.job.query == query do
      selection.devices
    else
      case MapperTargets.resolve(query, [], job.partition, actor: actor) do
        {:ok, resolved} ->
          resolved.devices

        {:error, _} ->
          # A broken selector must not take down manual jobs on this agent.
          # No timer can start this job, and a run must resolve it afresh.
          Logger.warning("MapperCompiler: seed query unavailable for job #{job.id}")
          []
      end
    end
  end

  defp target_specific_credentials(jobs, targets, partition, agent_id, broker) do
    if Enum.any?(jobs, &snmp_job?/1) do
      target_credentials(targets, partition, agent_id, broker)
    else
      {:ok, %{}}
    end
  end

  defp split_hosts(hosts) do
    Enum.split_with(hosts, &match?({:ok, _}, :inet.parse_strict_address(to_charlist(&1))))
  end

  # Rules describe monitored devices, not the device hosting the mapper. Include
  # known matching targets so API/LLDP-discovered neighbours get the same scoped
  # credentials as explicitly configured seeds; addresses no rule or device
  # credential covers use the job's own credential.
  defp target_credentials(%{seeds: seeds, devices: selected}, partition, agent_id, broker) do
    actor = broker[:actor]
    {ips, names} = split_hosts(seeds)
    selected = Enum.map(selected, &collector_target/1)
    selected_ips = MapSet.new(selected, & &1.ip)
    manual_ips = Enum.reject(ips, &MapSet.member?(selected_ips, collector_ip(&1)))

    with {:ok, holders} <- manual_holders(manual_ips, partition, actor) do
      held = Enum.map(holders, fn {ip, uid} -> collector_target(%{uid: uid, ip: ip}) end)
      seed_ips = MapSet.new(ips, &collector_ip/1)

      devices =
        names
        |> additional_targets(seed_ips, partition, agent_id, actor)
        |> Enum.concat(Enum.uniq(selected ++ held))

      # One compile is one resolution pass: a brokered credential is audited
      # once for the pass, not once per target.
      CredentialResolver.with_bulk_audit(
        [agent_id: agent_id, partition: partition, audit_sink: broker[:audit_sink]],
        fn bulk_audit ->
          resolve_target_credentials(devices, agent_id, partition, actor, bulk_audit)
        end
      )
    end
  end

  # A device stored with the operator's spelling keeps the alias precedence.
  # Any other spelling must lead to exactly one device.
  defp manual_holders(ips, partition, actor) do
    with {:ok, exact} <- DeviceLookup.batch_live_holders(ips, partition, actor),
         {:ok, equivalent} <-
           ips
           |> Enum.reject(&Map.has_key?(exact, &1))
           |> DeviceLookup.batch_unambiguous_holders(partition, actor) do
      {:ok, Map.merge(equivalent, exact)}
    end
  end

  # The collector looks credentials up by its own spelling of the address.
  defp collector_target(target), do: %{target | ip: collector_ip(target.ip)}

  defp collector_ip(ip), do: DeviceLookup.canonical_ip(ip) || ip

  defp additional_targets(names, seed_ips, partition, agent_id, actor) do
    named_devices =
      Device
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(hostname in ^names or uid in ^names)
      |> Ash.Query.select([:uid, :ip])
      |> Page.stream!()
      |> Enum.map(&%{uid: &1.uid, ip: &1.ip})

    rule_devices =
      partition
      |> credential_rule_scopes(agent_id)
      |> Enum.flat_map(fn {type, value} ->
        NetworkCredentialRule.list_enabled_for_scope!("snmp", type, value, actor: actor)
      end)
      |> Enum.filter(&(&1.purpose in [nil, "", "snmp_monitoring"]))
      |> Enum.flat_map(&credential_rule_devices(&1, actor))

    (named_devices ++ rule_devices)
    |> Enum.reject(&(is_nil(&1.ip) or &1.ip == ""))
    |> Enum.map(&collector_target/1)
    |> Enum.reject(&MapSet.member?(seed_ips, &1.ip))
    |> Enum.uniq_by(&{&1.uid, &1.ip})
  end

  defp resolve_target_credentials(devices, agent_id, partition, actor, bulk_audit) do
    devices
    |> Stream.chunk_every(@credential_batch_size)
    |> Stream.flat_map(fn devices ->
      resolutions =
        devices
        |> Enum.map(& &1.uid)
        |> CredentialResolver.resolve_for_devices(actor,
          agent_id: agent_id,
          partition: partition,
          bulk_audit: bulk_audit
        )

      Enum.map(devices, &{&1, Map.fetch!(resolutions, &1.uid)})
    end)
    |> Enum.reduce_while({:ok, %{}}, fn {device, resolution}, {:ok, targets} ->
      case resolution do
        {:ok, %{credential: nil}} ->
          {:cont, {:ok, targets}}

        {:ok, %{credential: credential}} ->
          case CredentialResolver.to_mapper_credentials(credential) do
            {:ok, encoded} ->
              {:cont, {:ok, put_target_credential(targets, device.ip, {:ok, encoded})}}

            {:error, reason} ->
              Logger.warning(
                "MapperCompiler: refusing SNMP credentials with unknown security level for mapper target #{device.ip} - #{inspect(reason)}; suppressing SNMP for this address"
              )

              {:cont, {:ok, put_target_credential(targets, device.ip, :suppressed)}}
          end

        {:error, reason} ->
          if CredentialResolver.credential_read_failure?(reason) do
            Logger.error(
              "MapperCompiler: SNMP credential read failed for mapper target #{device.ip} - #{inspect(reason)}"
            )

            {:halt, {:error, {:credential_resolution_failed, reason}}}
          else
            Logger.warning(
              "MapperCompiler: failed to resolve SNMP credentials for mapper target #{device.ip} - #{inspect(reason)}; suppressing SNMP for this address"
            )

            {:cont, {:ok, put_target_credential(targets, device.ip, :suppressed)}}
          end
      end
    end)
    |> case do
      {:ok, targets} ->
        {:ok,
         Map.new(targets, fn
           {ip, :suppressed} -> {ip, %{}}
           {ip, {:ok, encoded}} -> {ip, encoded}
         end)}

      error ->
        error
    end
  end

  # A rule whose target query cannot be read contributes no target credentials,
  # but the failure is logged so a credential DB outage is visible instead of
  # silently narrowing discovery. This is a deliberate degrade: the SNMP compiler
  # fails closed on the same read, but mapper discovery still has the seed
  # devices and each job's own credential to work with.
  defp credential_rule_devices(rule, actor) do
    case SNMPCompiler.reduce_target_pages(rule.target_query, actor, [], fn page, devices ->
           {:cont, Enum.reduce(page, devices, &[%{uid: &1.uid, ip: &1.ip} | &2])}
         end) do
      {:ok, devices} ->
        Enum.reverse(devices)

      {:error, reason} ->
        Logger.warning(
          "MapperCompiler: failed to resolve SNMP credential rule targets for #{inspect(rule.target_query)} - #{inspect(reason)}; contributing no target credentials"
        )

        []
    end
  end

  defp put_target_credential(targets, ip, :suppressed), do: Map.put(targets, ip, :suppressed)

  defp put_target_credential(targets, ip, {:ok, encoded} = value) do
    case Map.get(targets, ip) do
      nil ->
        Map.put(targets, ip, value)

      :suppressed ->
        targets

      {:ok, ^encoded} ->
        targets

      {:ok, _different} ->
        Logger.warning(
          "MapperCompiler: conflicting SNMP credentials for shared mapper target #{ip}; suppressing SNMP for this address"
        )

        Map.put(targets, ip, :suppressed)
    end
  end

  defp proxmox_candidate_probe_enabled?(partition, agent_id, actor) do
    partition
    |> credential_rule_scopes(agent_id)
    |> Enum.reduce_while({:ok, false}, fn {scope_type, scope_value}, {:ok, enabled?} ->
      case NetworkCredentialRule.list_enabled_for_scope(
             @proxmox_provider,
             scope_type,
             scope_value,
             actor: actor
           ) do
        {:ok, rules} ->
          {:cont, {:ok, enabled? or Enum.any?(rules, &proxmox_auto_discovery_rule?/1)}}

        {:error, reason} ->
          if CredentialResolver.credential_read_failure?(reason) do
            Logger.error(
              "MapperCompiler: failed to read Proxmox auto-discovery credential rules for #{scope_type}:#{scope_value} - #{inspect(reason)}"
            )

            {:halt, {:error, reason}}
          else
            Logger.warning(
              "MapperCompiler: failed to check Proxmox auto-discovery credential rules for #{scope_type}:#{scope_value} - #{inspect(reason)}"
            )

            {:cont, {:ok, enabled?}}
          end
      end
    end)
  end

  defp credential_rule_scopes(partition, agent_id) do
    [
      {:agent, agent_id},
      {:partition, partition}
    ]
    |> Enum.reject(fn {_type, value} -> ValueUtils.blank_string?(value) end)
    |> Enum.uniq()
  end

  defp proxmox_auto_discovery_rule?(rule) do
    proxmox_inventory_rule?(rule) and metadata_bool(rule, "auto_discovery_enabled", false)
  end

  defp proxmox_inventory_rule?(rule) do
    case ValueUtils.string_value(rule, [:purpose, "purpose"]) do
      nil -> true
      "" -> true
      "inventory_enrichment" -> true
      _ -> false
    end
  end

  defp metadata_bool(rule, key, default) do
    metadata = ValueUtils.map_value(rule, [:metadata, "metadata"], stringify_keys: true) || %{}

    case ValueUtils.raw_value(metadata, [key]) do
      value when is_boolean(value) -> value
      value when is_binary(value) -> String.downcase(String.trim(value)) in ~w(true 1 yes on)
      _ -> default
    end
  end
end
