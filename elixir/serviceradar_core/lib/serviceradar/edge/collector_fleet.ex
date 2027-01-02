defmodule ServiceRadar.Edge.CollectorFleet do
  @moduledoc """
  Shared domain service for unified collector inventory, instance inspection,
  broker-observed connectivity reconciliation, revocation, re-enrollment, and
  unified credential/grant visibility.

  Consumed by `/api/admin/collectors*`, `/admin/collectors`, CLI (`srctl`), and
  the NATS certificate authorization observer.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.CollectorInstance
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ComponentCertificate
  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.Edge.KubernetesServiceEndpoints
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Edge.NatsCredential
  alias ServiceRadar.Edge.PubSub
  alias ServiceRadar.Edge.RevokedComponentCertificate
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @stale_threshold_seconds 90
  @terminated_threshold_seconds 600

  @deployment_modes %{
    "kubernetes" => :kubernetes,
    "docker_compose" => :docker_compose,
    "edge_host" => :edge_host,
    "edge_leaf" => :edge_leaf
  }

  @collector_types %{
    "log_collector" => :log_collector,
    "flowgger" => :flowgger,
    "otel" => :otel,
    "flow_collector" => :flow_collector,
    "netflow" => :netflow,
    "sflow" => :sflow,
    "trapd" => :trapd,
    "bmp" => :bmp,
    "gnmi" => :gnmi,
    "k8s_inventory" => :k8s_inventory,
    "trivy_sidecar" => :trivy_sidecar,
    "falcosidekick" => :falcosidekick
  }

  @statuses %{
    "pending" => :pending,
    "provisioning" => :provisioning,
    "ready" => :ready,
    "downloaded" => :downloaded,
    "installed" => :installed,
    "revoked" => :revoked,
    "failed" => :failed
  }

  @k8s_app_labels_by_type %{
    log_collector: ["serviceradar-log-collector", "serviceradar-otlp"],
    flowgger: ["serviceradar-log-collector"],
    otel: ["serviceradar-otlp", "serviceradar-log-collector"],
    trapd: ["serviceradar-trapd"],
    flow_collector: ["serviceradar-flow-collector"],
    netflow: ["serviceradar-flow-collector"],
    sflow: ["serviceradar-flow-collector"],
    bmp: ["serviceradar-bmp-collector"],
    gnmi: ["serviceradar-gnmi-collector"],
    k8s_inventory: ["serviceradar-k8s-inventory"],
    trivy_sidecar: ["serviceradar-trivy-sidecar"],
    falcosidekick: ["falcosidekick", "serviceradar-falcosidekick"]
  }

  @default_listen_ports_by_type %{
    log_collector: [{514, "udp"}, {514, "tcp"}, {4317, "tcp"}],
    flowgger: [{514, "udp"}],
    otel: [{4317, "tcp"}, {4318, "tcp"}],
    trapd: [{162, "udp"}],
    flow_collector: [{2055, "udp"}, {6343, "udp"}],
    netflow: [{2055, "udp"}],
    sflow: [{6343, "udp"}],
    bmp: [{11_019, "tcp"}],
    gnmi: [],
    k8s_inventory: [],
    trivy_sidecar: [],
    falcosidekick: []
  }

  @doc """
  Lists logical collectors across all deployment modes with instance counts,
  linked `ManagedComponent` metadata, and certificate expiry summary.
  """
  @spec list_collectors(map() | keyword(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_collectors(filters \\ %{}, opts \\ []) do
    ash_opts = ash_opts(opts)
    filters = normalize_filters(filters)

    query =
      CollectorPackage
      |> Ash.Query.sort(inserted_at: :desc)
      |> apply_filter(:deployment_mode, filters[:deployment_mode], @deployment_modes)
      |> apply_filter(:collector_type, filters[:collector_type], @collector_types)
      |> apply_filter(:status, filters[:status], @statuses)
      |> Ash.Query.load([:managed_component, :edge_site, :instances, :deployment_status])

    case Ash.read(query, ash_opts) do
      {:ok, packages} ->
        k8s_endpoints = load_k8s_endpoints(packages, opts)
        host_ips = resolve_host_ips(packages, ash_opts)

        {:ok,
         Enum.map(packages, fn pkg ->
           summarize_collector(pkg, k8s_endpoints, Map.get(host_ips, pkg.id, []))
         end)}

      error ->
        error
    end
  end

  @doc "Loads one logical collector with its instances and certificate summary."
  @spec get_collector(Ecto.UUID.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_collector(id, opts \\ []) when is_binary(id) do
    ash_opts = ash_opts(opts)

    query =
      CollectorPackage
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.load([:managed_component, :edge_site, :instances, :deployment_status])

    case Ash.read_one(query, ash_opts) do
      {:ok, %CollectorPackage{} = package} ->
        k8s_endpoints = load_k8s_endpoints([package], opts)
        host_ips = resolve_host_ips([package], ash_opts)
        {:ok, detail_collector(package, k8s_endpoints, Map.get(host_ips, package.id, []))}

      {:ok, nil} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  @doc "Lists all runtime instances for one logical collector."
  @spec list_instances(Ecto.UUID.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_instances(collector_id, opts \\ []) when is_binary(collector_id) do
    ash_opts = ash_opts(opts)

    with {:ok, %CollectorPackage{}} <- fetch_package(collector_id, ash_opts),
         {:ok, instances} <-
           CollectorInstance
           |> Ash.Query.filter(collector_package_id == ^collector_id)
           |> Ash.Query.sort(workload_name: :asc, instance_id: :asc)
           |> Ash.read(ash_opts) do
      {:ok, Enum.map(instances, &serialize_instance/1)}
    end
  end

  @doc """
  Revokes an entire logical collector: marks the `CollectorPackage` revoked,
  blocks its `ManagedComponent` with a generation-wide revocation (which kicks
  active broker sessions and blocks new attested enrollments), and marks all
  non-revoked `CollectorInstance` rows `:revoked`.
  """
  @spec revoke_collector(Ecto.UUID.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def revoke_collector(collector_id, reason, opts \\ []) when is_binary(collector_id) do
    ash_opts = ash_opts(opts)
    reason = normalize_reason(reason, "Revoked by operator")

    with {:ok, package} <- fetch_package(collector_id, ash_opts),
         {:ok, package} <- maybe_revoke_package(package, reason, ash_opts),
         {:ok, component} <- maybe_revoke_component(package, reason, ash_opts),
         {:ok, revoked_count} <- revoke_all_instances(package.id, reason, ash_opts) do
      {:ok,
       %{
         collector_id: package.id,
         component_id: component && component.component_id,
         generation: component && component.generation,
         status: package.status,
         revoked_instance_count: revoked_count
       }}
    end
  end

  @doc """
  Advances the collector's `ManagedComponent` generation and unblocks new
  attestations while keeping all prior-generation certificates revoked.
  """
  @spec reenroll_collector(Ecto.UUID.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reenroll_collector(collector_id, opts \\ []) when is_binary(collector_id) do
    ash_opts = ash_opts(opts)

    with {:ok, package} <- fetch_package(collector_id, ash_opts),
         {:ok, component} <- fetch_component_for_package(package, ash_opts),
         {:ok, updated_component} <-
           Authority.reenroll_component(component.component_id, ash_opts),
         {:ok, updated_package} <- maybe_reenroll_package(package, ash_opts) do
      {:ok,
       %{
         collector_id: updated_package.id,
         component_id: updated_component.component_id,
         generation: updated_component.generation,
         status: updated_package.status
       }}
    end
  end

  @doc """
  Revokes ONLY one `CollectorInstance` and its certificate fingerprint, leaving
  the parent logical collector and sibling replicas running uninterrupted.
  """
  @spec revoke_instance(Ecto.UUID.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def revoke_instance(collector_id, instance_id, reason, opts \\ [])
      when is_binary(collector_id) and is_binary(instance_id) do
    ash_opts = ash_opts(opts)
    reason = normalize_reason(reason, "Instance revoked by operator")

    with {:ok, package} <- fetch_package(collector_id, ash_opts),
         {:ok, instance} <- fetch_instance(package.id, instance_id, ash_opts),
         :ok <- revoke_instance_certificate(instance, reason, ash_opts),
         {:ok, updated_instance} <- maybe_revoke_instance(instance, reason, ash_opts) do
      {:ok,
       %{
         collector_id: package.id,
         component_id: updated_instance.component_id,
         instance_id: updated_instance.instance_id,
         revoked_fingerprint: updated_instance.current_certificate_fingerprint,
         status: updated_instance.status
       }}
    end
  end

  @doc """
  Returns a unified list of active PKIX certificate authorization grants for
  enrolled collectors alongside active legacy `NatsCredential` records.
  """
  @spec list_active_grants(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_active_grants(opts \\ []) do
    ash_opts = ash_opts(opts)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, packages} <-
           CollectorPackage
           |> Ash.Query.load([:managed_component, :instances])
           |> Ash.read(ash_opts),
         components =
           packages
           |> Enum.map(& &1.managed_component)
           |> Enum.reject(&is_nil/1),
         component_ids = Enum.map(components, & &1.component_id),
         {:ok, certificates} <- load_active_certificates(component_ids, now, ash_opts),
         {:ok, revocations} <- load_revocations(component_ids, ash_opts),
         {:ok, nats_credentials} <-
           NatsCredential
           |> Ash.Query.for_read(:active)
           |> Ash.read(ash_opts) do
      grants =
        build_active_grants(packages, certificates, revocations, nats_credentials, now: now)

      {:ok, grants}
    end
  end

  @doc """
  Pure projection building unified active grants from collector packages,
  certificates, revocations, and legacy NATS JWT credentials.
  """
  @spec build_active_grants([map()], [map()], [map()], [map()], keyword()) :: [map()]
  def build_active_grants(packages, certificates, revocations, nats_credentials, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    revoked_index = build_revocation_index(revocations)

    package_by_component =
      for pkg <- packages,
          comp = Map.get(pkg, :managed_component),
          not is_nil(comp),
          into: %{},
          do: {comp.component_id, {pkg, comp}}

    instance_by_fingerprint =
      for pkg <- packages,
          inst <- Map.get(pkg, :instances) || [],
          is_binary(inst.current_certificate_fingerprint),
          into: %{},
          do: {inst.current_certificate_fingerprint, inst}

    certificate_grants =
      for cert <- certificates,
          {pkg, comp} <- List.wrap(Map.get(package_by_component, cert.component_id)),
          active_certificate?(cert, comp, revoked_index, now),
          instance = Map.get(instance_by_fingerprint, cert.fingerprint),
          is_nil(instance) or instance.status not in [:revoked, :terminated] do
        perms =
          comp
          |> Map.put(:collector, pkg)
          |> ManagedComponentNatsPermissions.for_component() || %{}

        %{
          id: cert.fingerprint,
          grant_type: :certificate,
          collector_id: pkg.id,
          component_id: comp.component_id,
          instance_id: (instance && instance.instance_id) || Map.get(cert, :instance_id),
          collector_type: pkg.collector_type,
          deployment_mode: pkg.deployment_mode,
          name: (instance && instance.workload_name) || pkg.user_name,
          fingerprint: cert.fingerprint,
          user_public_key: nil,
          status: (instance && instance.status) || :active,
          expires_at: cert.not_after,
          generation: cert.generation,
          last_seen_at: instance && instance.last_seen_at,
          subjects: Map.get(perms, :publish, [])
        }
      end

    jwt_grants =
      for cred <- nats_credentials,
          cred.status == :active,
          is_nil(cred.expires_at) or DateTime.after?(cred.expires_at, now) do
        %{
          id: cred.id,
          grant_type: :nats_jwt,
          collector_id: nil,
          component_id: nil,
          instance_id: nil,
          collector_type: cred.collector_type,
          deployment_mode: nil,
          name: cred.user_name,
          fingerprint: nil,
          user_public_key: cred.user_public_key,
          status: cred.status,
          expires_at: cred.expires_at,
          generation: nil,
          last_seen_at: nil,
          subjects: []
        }
      end

    certificate_grants ++ jwt_grants
  end

  @doc """
  Reconciles broker-observed NATS `CONNZ` certificate fingerprints against
  `CollectorInstance` rows without blocking authorization callout.

  When `opts[:complete_scan?]` is `true`:
  - previously `:connected` instances whose `last_seen_at` is older than
    `stale_threshold_seconds` (default 90s) transition to `:stale`, and
  - `:stale` or `:enrolling` instances whose `coalesce(last_seen_at, last_enrolled_at, inserted_at)`
    is older than `terminated_threshold_seconds` (default 600s), or whose
    `certificate_expires_at` is in the past, transition to `:terminated`.
  """
  @spec reconcile_observed_fingerprints([String.t()] | MapSet.t(), keyword()) ::
          {:ok,
           %{
             connected: non_neg_integer(),
             stale: non_neg_integer(),
             terminated: non_neg_integer()
           }}
          | {:error, term()}
  def reconcile_observed_fingerprints(observed_fingerprints, opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:managed_certificate_nats))
    ash_opts = [actor: actor]
    now = Keyword.get(opts, :now, DateTime.utc_now())
    complete_scan? = Keyword.get(opts, :complete_scan?, false)
    stale_seconds = Keyword.get(opts, :stale_threshold_seconds, @stale_threshold_seconds)

    terminated_seconds =
      Keyword.get(opts, :terminated_threshold_seconds, @terminated_threshold_seconds)

    observed_list =
      observed_fingerprints
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    observed_set = MapSet.new(observed_list)

    with {:ok, connected_count} <- mark_observed_connected(observed_list, now, ash_opts),
         {:ok, stale_count} <-
           maybe_mark_stale(complete_scan?, observed_set, now, stale_seconds, ash_opts),
         {:ok, terminated_count} <-
           maybe_mark_terminated(complete_scan?, observed_set, now, terminated_seconds, ash_opts) do
      if connected_count > 0 or stale_count > 0 or terminated_count > 0 do
        PubSub.broadcast_collector_instances_observed(%{
          connected: connected_count,
          stale: stale_count,
          terminated: terminated_count,
          observed_at: now
        })
      end

      {:ok, %{connected: connected_count, stale: stale_count, terminated: terminated_count}}
    end
  end

  # Private helpers

  defp ash_opts(opts) do
    cond do
      Keyword.has_key?(opts, :actor) ->
        [actor: opts[:actor]]

      match?(%{user: _}, opts[:scope]) ->
        [actor: opts[:scope].user]

      true ->
        [actor: nil]
    end
  end

  defp normalize_filters(filters) when is_list(filters), do: Map.new(filters)
  defp normalize_filters(filters) when is_map(filters), do: filters
  defp normalize_filters(_), do: %{}

  defp apply_filter(query, _field, nil, _allowlist), do: query
  defp apply_filter(query, _field, "", _allowlist), do: query

  defp apply_filter(query, field, value, allowlist) when is_atom(value) do
    if value in Map.values(allowlist) do
      Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)
    else
      Ash.Query.filter(query, false)
    end
  end

  defp apply_filter(query, field, value, allowlist) when is_binary(value) do
    case Map.fetch(allowlist, String.trim(value)) do
      {:ok, atom} -> Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^atom)
      :error -> Ash.Query.filter(query, false)
    end
  end

  defp apply_filter(query, _field, _value, _allowlist), do: Ash.Query.filter(query, false)

  @doc """
  Pure projection resolving `%{ip_addresses: [String.t()], endpoints: [map()]}`
  for a collector given Kubernetes Service endpoints by app label and any
  resolved edge host IP addresses.
  """
  @spec resolve_endpoints(map(), map(), [String.t()]) :: %{
          ip_addresses: [String.t()],
          endpoints: [map()]
        }
  def resolve_endpoints(package, k8s_endpoints_by_app, host_ips \\ []) do
    instances =
      package
      |> Map.get(:instances)
      |> loaded_list()
      |> Enum.reject(&(Map.get(&1, :status) == :terminated))

    pod_ips = instances |> Enum.map(&Map.get(&1, :pod_ip)) |> Enum.filter(&non_empty_string?/1)
    deployment_mode = Map.get(package, :deployment_mode)
    collector_type = Map.get(package, :collector_type)

    endpoints =
      if deployment_mode == :kubernetes do
        package
        |> k8s_app_labels()
        |> Enum.flat_map(&Map.get(k8s_endpoints_by_app, &1, []))
        |> KubernetesServiceEndpoints.sort_and_dedupe()
      else
        host_ips
        |> Enum.filter(&non_empty_string?/1)
        |> Enum.uniq()
        |> Enum.flat_map(&host_endpoints_for_type(&1, collector_type))
        |> KubernetesServiceEndpoints.sort_and_dedupe()
      end

    ip_addresses =
      (Enum.map(endpoints, & &1.ip) ++
         pod_ips ++ if(deployment_mode == :kubernetes, do: [], else: host_ips))
      |> Enum.filter(&non_empty_string?/1)
      |> Enum.uniq()

    %{ip_addresses: ip_addresses, endpoints: endpoints}
  end

  defp summarize_collector(%CollectorPackage{} = package, k8s_endpoints, host_ips) do
    active_instances =
      package.instances
      |> loaded_list()
      |> Enum.reject(&(&1.status == :terminated))

    component = loaded_one(package.managed_component)
    edge_site = loaded_one(package.edge_site)

    connected_count = Enum.count(active_instances, &(&1.status == :connected))
    revoked_count = Enum.count(active_instances, &(&1.status == :revoked))

    latest_expiry =
      active_instances
      |> Enum.reject(&(&1.status == :revoked))
      |> Enum.map(& &1.certificate_expires_at)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> nil
        dates -> Enum.max(dates, DateTime)
      end

    %{ip_addresses: ip_addresses, endpoints: endpoints} =
      resolve_endpoints(package, k8s_endpoints, host_ips)

    %{
      id: package.id,
      user_name: package.user_name,
      collector_type: package.collector_type,
      deployment_mode: package.deployment_mode,
      attestation_mode: package.attestation_mode,
      workload_identity: package.workload_identity,
      site: package.site,
      hostname: package.hostname,
      status: package.status,
      deployment_status: loaded_one(package.deployment_status) || to_string(package.status),
      edge_site_id: package.edge_site_id,
      edge_site_name: edge_site && edge_site.name,
      component_id: component && component.component_id,
      generation: component && component.generation,
      blocked: (component && component.blocked) || false,
      instance_count: length(active_instances),
      connected_instance_count: connected_count,
      revoked_instance_count: revoked_count,
      latest_certificate_expires_at: latest_expiry,
      certificate_status: certificate_status(package, component, active_instances),
      ip_addresses: ip_addresses,
      endpoints: endpoints,
      metadata: package.metadata || %{},
      inserted_at: package.inserted_at,
      updated_at: package.updated_at
    }
  end

  defp detail_collector(%CollectorPackage{} = package, k8s_endpoints, host_ips) do
    instances =
      package.instances
      |> loaded_list()
      |> Enum.sort_by(&{&1.workload_name, &1.instance_id})
      |> Enum.map(&serialize_instance/1)

    package
    |> summarize_collector(k8s_endpoints, host_ips)
    |> Map.put(:instances, instances)
  end

  defp serialize_instance(%CollectorInstance{} = inst) do
    %{
      id: inst.id,
      collector_package_id: inst.collector_package_id,
      component_id: inst.component_id,
      instance_id: inst.instance_id,
      workload_name: inst.workload_name,
      namespace: inst.namespace,
      node_name: inst.node_name,
      pod_ip: inst.pod_ip,
      host_ip: inst.host_ip,
      image_digest: inst.image_digest,
      generation: inst.generation,
      current_certificate_fingerprint: inst.current_certificate_fingerprint,
      certificate_expires_at: inst.certificate_expires_at,
      status: inst.status,
      last_enrolled_at: inst.last_enrolled_at,
      last_renewed_at: inst.last_renewed_at,
      last_seen_at: inst.last_seen_at,
      revoked_at: inst.revoked_at,
      revoke_reason: inst.revoke_reason,
      inserted_at: inst.inserted_at,
      updated_at: inst.updated_at
    }
  end

  defp load_k8s_endpoints(packages, opts) do
    if Enum.any?(packages, &(&1.deployment_mode == :kubernetes)) do
      KubernetesServiceEndpoints.list_by_app(opts)
    else
      %{}
    end
  end

  defp k8s_app_labels(package) do
    type_labels = Map.get(@k8s_app_labels_by_type, Map.get(package, :collector_type), [])
    sa_label = package |> Map.get(:metadata) |> safe_meta_get("service_account")

    (type_labels ++ List.wrap(sa_label))
    |> Enum.filter(&non_empty_string?/1)
    |> Enum.uniq()
  end

  defp safe_meta_get(meta, key) when is_map(meta), do: Map.get(meta, key)
  defp safe_meta_get(_, _), do: nil

  defp host_endpoints_for_type(ip, collector_type) do
    case Map.get(@default_listen_ports_by_type, collector_type, []) do
      [] ->
        [
          %{
            address: ip,
            ip: ip,
            port: nil,
            protocol: nil,
            scope: "host",
            service_name: nil
          }
        ]

      ports ->
        Enum.map(ports, fn {port, proto} ->
          %{
            address: KubernetesServiceEndpoints.format_address(ip, port),
            ip: ip,
            port: port,
            protocol: proto,
            scope: "host",
            service_name: nil
          }
        end)
    end
  end

  defp resolve_host_ips(packages, ash_opts) do
    edge_packages = Enum.reject(packages, &(&1.deployment_mode == :kubernetes))

    if edge_packages == [] do
      %{}
    else
      host_agent_ids =
        edge_packages
        |> Enum.map(fn pkg ->
          case loaded_one(pkg.managed_component) do
            %{host_agent_id: id} when is_binary(id) and id != "" -> id
            _ -> nil
          end
        end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      agents_by_uid = load_agents_by_uid(host_agent_ids, ash_opts)

      agent_device_uids =
        agents_by_uid
        |> Map.values()
        |> Enum.map(& &1.device_uid)
        |> Enum.filter(&non_empty_string?/1)
        |> Enum.uniq()

      hostnames =
        edge_packages
        |> Enum.map(& &1.hostname)
        |> Enum.filter(&non_empty_string?/1)
        |> Enum.uniq()

      devices_by_uid = load_devices_by_uid(agent_device_uids, ash_opts)
      devices_by_hostname = load_devices_by_hostname(hostnames, ash_opts)

      Map.new(edge_packages, fn pkg ->
        component = loaded_one(pkg.managed_component)

        agent =
          component && component.host_agent_id && Map.get(agents_by_uid, component.host_agent_id)

        agent_ip = agent && valid_ip_or_nil(agent.ip)

        agent_device_ip =
          agent && agent.device_uid && get_device_ip(devices_by_uid, agent.device_uid)

        host_device_ip =
          pkg.hostname && get_device_ip(devices_by_hostname, String.downcase(pkg.hostname))

        fallback_ip = valid_ip_or_nil(pkg.downloaded_by_ip)

        ips =
          [agent_ip, agent_device_ip, host_device_ip]
          |> Enum.reject(&is_nil/1)
          |> case do
            [] -> List.wrap(fallback_ip)
            resolved -> Enum.uniq(resolved)
          end

        {pkg.id, ips}
      end)
    end
  end

  defp load_agents_by_uid([], _ash_opts), do: %{}

  defp load_agents_by_uid(uids, ash_opts) do
    Agent
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.read(ash_opts)
    |> case do
      {:ok, agents} -> Map.new(agents, &{&1.uid, &1})
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp load_devices_by_uid([], _ash_opts), do: %{}

  defp load_devices_by_uid(uids, ash_opts) do
    Device
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.read(ash_opts)
    |> case do
      {:ok, devices} -> Map.new(devices, &{&1.uid, &1})
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp load_devices_by_hostname([], _ash_opts), do: %{}

  defp load_devices_by_hostname(hostnames, ash_opts) do
    lower_names = Enum.map(hostnames, &String.downcase/1)

    Device
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(fragment("lower(?)", hostname) in ^lower_names)
    |> Ash.read(ash_opts)
    |> case do
      {:ok, devices} ->
        Enum.reduce(devices, %{}, fn device, acc ->
          if non_empty_string?(device.hostname) and valid_ip_or_nil(device.ip) do
            Map.put_new(acc, String.downcase(device.hostname), device)
          else
            acc
          end
        end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  defp get_device_ip(map, key) do
    case Map.get(map, key) do
      %{ip: ip} -> valid_ip_or_nil(ip)
      _ -> nil
    end
  end

  defp valid_ip_or_nil(value) when is_binary(value) do
    trimmed = String.trim(value)

    case :inet.parse_strict_address(String.to_charlist(trimmed)) do
      {:ok, addr} -> addr |> :inet.ntoa() |> to_string()
      {:error, _} -> nil
    end
  end

  defp valid_ip_or_nil(_), do: nil

  defp non_empty_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_empty_string?(_), do: false

  defp certificate_status(package, component, instances) do
    cond do
      package.status == :revoked or (component && component.blocked) ->
        :revoked

      instances == [] ->
        :none

      Enum.any?(instances, &(&1.status == :connected)) ->
        :active

      Enum.any?(instances, &(&1.status == :enrolling)) ->
        :enrolling

      Enum.all?(instances, &(&1.status == :revoked)) ->
        :revoked

      true ->
        :stale
    end
  end

  defp loaded_list(%Ash.NotLoaded{}), do: []
  defp loaded_list(list) when is_list(list), do: list
  defp loaded_list(_), do: []

  defp loaded_one(%Ash.NotLoaded{}), do: nil
  defp loaded_one(value), do: value

  defp fetch_package(collector_id, ash_opts) do
    case CollectorPackage
         |> Ash.Query.filter(id == ^collector_id)
         |> Ash.read_one(ash_opts) do
      {:ok, %CollectorPackage{} = package} -> {:ok, package}
      {:ok, nil} -> {:error, :not_found}
      error -> error
    end
  end

  defp fetch_component_for_package(package, ash_opts) do
    case ManagedComponent
         |> Ash.Query.filter(collector_id == ^package.id)
         |> Ash.read_one(ash_opts) do
      {:ok, %ManagedComponent{} = component} -> {:ok, component}
      {:ok, nil} -> {:error, :component_not_found}
      error -> error
    end
  end

  defp fetch_instance(package_id, instance_id, ash_opts) do
    case CollectorInstance
         |> Ash.Query.filter(collector_package_id == ^package_id and instance_id == ^instance_id)
         |> Ash.read_one(ash_opts) do
      {:ok, %CollectorInstance{} = instance} -> {:ok, instance}
      {:ok, nil} -> {:error, :instance_not_found}
      error -> error
    end
  end

  defp maybe_revoke_package(%CollectorPackage{status: :revoked} = package, _reason, _ash_opts),
    do: {:ok, package}

  defp maybe_revoke_package(package, reason, ash_opts) do
    package
    |> Ash.Changeset.for_update(:revoke, %{reason: reason}, ash_opts)
    |> Ash.update(ash_opts)
  end

  defp maybe_reenroll_package(%CollectorPackage{status: :revoked} = package, ash_opts) do
    package
    |> Ash.Changeset.for_update(:reenroll, %{}, ash_opts)
    |> Ash.update(ash_opts)
  end

  defp maybe_reenroll_package(package, _ash_opts), do: {:ok, package}

  defp maybe_revoke_component(package, reason, ash_opts) do
    case ManagedComponent
         |> Ash.Query.filter(collector_id == ^package.id)
         |> Ash.read_one(ash_opts) do
      {:ok, %ManagedComponent{} = component} ->
        Authority.revoke_component(component.component_id, reason, ash_opts)

      {:ok, nil} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp revoke_all_instances(package_id, reason, ash_opts) do
    with {:ok, instances} <-
           CollectorInstance
           |> Ash.Query.filter(collector_package_id == ^package_id and status != :revoked)
           |> Ash.read(ash_opts) do
      Enum.reduce_while(instances, {:ok, 0}, fn instance, {:ok, count} ->
        case instance
             |> Ash.Changeset.for_update(:revoke, %{reason: reason}, ash_opts)
             |> Ash.update(ash_opts) do
          {:ok, _} -> {:cont, {:ok, count + 1}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp revoke_instance_certificate(
         %CollectorInstance{current_certificate_fingerprint: nil},
         _reason,
         _opts
       ), do: :ok

  defp revoke_instance_certificate(instance, reason, ash_opts) do
    case Authority.revoke_component_certificate(
           instance.component_id,
           instance.current_certificate_fingerprint,
           reason,
           ash_opts
         ) do
      {:ok, _} -> :ok
      {:error, :unknown_certificate} -> :ok
      error -> error
    end
  end

  defp maybe_revoke_instance(%CollectorInstance{status: :revoked} = instance, _reason, _ash_opts),
    do: {:ok, instance}

  defp maybe_revoke_instance(instance, reason, ash_opts) do
    instance
    |> Ash.Changeset.for_update(:revoke, %{reason: reason}, ash_opts)
    |> Ash.update(ash_opts)
  end

  defp load_active_certificates([], _now, _ash_opts), do: {:ok, []}

  defp load_active_certificates(component_ids, now, ash_opts) do
    ComponentCertificate
    |> Ash.Query.filter(component_id in ^component_ids and not_after > ^now)
    |> Ash.read(ash_opts)
  end

  defp load_revocations([], _ash_opts), do: {:ok, []}

  defp load_revocations(component_ids, ash_opts) do
    RevokedComponentCertificate
    |> Ash.Query.filter(component_id in ^component_ids)
    |> Ash.read(ash_opts)
  end

  defp build_revocation_index(revocations) do
    MapSet.new(revocations, fn rev ->
      {rev.component_id, rev.generation, rev.fingerprint}
    end)
  end

  defp active_certificate?(cert, comp, revoked_index, now) do
    not comp.blocked and
      cert.generation == comp.generation and
      DateTime.compare(now, cert.not_before) != :lt and
      DateTime.before?(now, cert.not_after) and
      not MapSet.member?(revoked_index, {comp.component_id, comp.generation, nil}) and
      not MapSet.member?(revoked_index, {comp.component_id, comp.generation, cert.fingerprint})
  end

  defp mark_observed_connected([], _now, _ash_opts), do: {:ok, 0}

  defp mark_observed_connected(fingerprints, now, ash_opts) do
    with {:ok, instances} <-
           CollectorInstance
           |> Ash.Query.filter(
             current_certificate_fingerprint in ^fingerprints and
               status in [:enrolling, :connected, :stale]
           )
           |> Ash.read(ash_opts) do
      Enum.reduce_while(instances, {:ok, 0}, fn instance, {:ok, count} ->
        case instance
             |> Ash.Changeset.for_update(:mark_connected, %{last_seen_at: now}, ash_opts)
             |> Ash.update(ash_opts) do
          {:ok, _} -> {:cont, {:ok, count + 1}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp maybe_mark_stale(false, _observed_set, _now, _stale_seconds, _ash_opts), do: {:ok, 0}

  defp maybe_mark_stale(true, observed_set, now, stale_seconds, ash_opts) do
    cutoff = DateTime.shift(now, second: -stale_seconds)

    with {:ok, connected} <-
           CollectorInstance
           |> Ash.Query.filter(
             status == :connected and (is_nil(last_seen_at) or last_seen_at < ^cutoff)
           )
           |> Ash.read(ash_opts) do
      to_mark_stale =
        Enum.reject(connected, fn instance ->
          MapSet.member?(observed_set, instance.current_certificate_fingerprint)
        end)

      Enum.reduce_while(to_mark_stale, {:ok, 0}, fn instance, {:ok, count} ->
        case instance
             |> Ash.Changeset.for_update(:mark_stale, %{}, ash_opts)
             |> Ash.update(ash_opts) do
          {:ok, _} -> {:cont, {:ok, count + 1}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp maybe_mark_terminated(false, _observed_set, _now, _terminated_seconds, _ash_opts),
    do: {:ok, 0}

  defp maybe_mark_terminated(true, observed_set, now, terminated_seconds, ash_opts) do
    cutoff = DateTime.shift(now, second: -terminated_seconds)

    with {:ok, candidates} <-
           CollectorInstance
           |> Ash.Query.filter(
             status in [:stale, :enrolling] and
               ((not is_nil(certificate_expires_at) and certificate_expires_at < ^now) or
                  (not is_nil(last_seen_at) and last_seen_at < ^cutoff) or
                  (is_nil(last_seen_at) and not is_nil(last_enrolled_at) and
                     last_enrolled_at < ^cutoff) or
                  (is_nil(last_seen_at) and is_nil(last_enrolled_at) and inserted_at < ^cutoff))
           )
           |> Ash.read(ash_opts) do
      to_terminate =
        Enum.reject(candidates, fn instance ->
          is_binary(instance.current_certificate_fingerprint) and
            MapSet.member?(
              observed_set,
              String.downcase(instance.current_certificate_fingerprint)
            )
        end)

      Enum.reduce_while(to_terminate, {:ok, 0}, fn instance, {:ok, count} ->
        case instance
             |> Ash.Changeset.for_update(:terminate, %{}, ash_opts)
             |> Ash.update(ash_opts) do
          {:ok, _} -> {:cont, {:ok, count + 1}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp normalize_reason(reason, default) when is_binary(reason) do
    trimmed = String.trim(reason)
    if trimmed == "", do: default, else: trimmed
  end

  defp normalize_reason(_, default), do: default
end
