defmodule ServiceRadar.Gnmi.CollectorBundle do
  @moduledoc """
  Generates `gnmi-collector` onboarding configuration payloads for `local-leaf`,
  `hub`, and HA collector pools.

  Shares the canonical contract with `serviceradar-cli` / `srctl` and Web-NG
  onboarding bundle generation so edge and hub collectors subscribe to the
  same NATS KV buckets (`serviceradar-gnmi-desired`, `gnmi_block_leases`) and
  credential redemption / probe control subjects.
  """

  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Gnmi.DesiredStateBucket

  @schema "serviceradar.gnmi.collector_bundle.v1"

  @doc """
  Builds the configuration map for a `gnmi-collector` onboarding bundle.

  Options:
  - `:deployment_mode` - `"local-leaf"` (default when `:edge_site_id` present) or `"hub"`
  - `:pool_id` - Collector pool identifier (default `"pool-core-01"`)
  - `:component_id` - Enrolled component identifier
  - `:partition_id` - Partition identifier (default `"default"`)
  - `:edge_site_id` - Edge site UUID (required for `"local-leaf"`)
  - `:nats_url` - NATS connection URL
  - `:ha_replicas` - Planned replica count in the HA pool (default `1`, `2` for HA pairs)
  - `:dialout_listen_addr` - Optional `grpctunnel` mTLS dial-out listen address
  """
  @spec build_config(keyword()) :: {:ok, map()} | {:error, term()}
  def build_config(opts \\ []) do
    edge_site_id = normalize_opt(Keyword.get(opts, :edge_site_id))

    mode =
      case normalize_opt(Keyword.get(opts, :deployment_mode)) do
        nil -> if(edge_site_id, do: "local-leaf", else: "hub")
        explicit -> explicit
      end

    with :ok <- validate_mode(mode, edge_site_id) do
      pool_id = normalize_opt(Keyword.get(opts, :pool_id)) || "pool-core-01"
      partition_id = normalize_opt(Keyword.get(opts, :partition_id)) || "default"

      component_id =
        normalize_opt(Keyword.get(opts, :component_id)) || "gnmi-collector-#{pool_id}"

      ha_replicas = max(Keyword.get(opts, :ha_replicas, 1), 1)
      dialout_listen_addr = normalize_opt(Keyword.get(opts, :dialout_listen_addr))

      js_domain =
        case mode do
          "local-leaf" -> ManagedComponentNatsPermissions.jetstream_domain(edge_site_id)
          "hub" -> ManagedComponentNatsPermissions.hub_jetstream_domain()
        end

      nats_url =
        normalize_opt(Keyword.get(opts, :nats_url)) ||
          if(mode == "local-leaf",
            do: "tls://127.0.0.1:4222",
            else: "tls://nats.serviceradar:4222"
          )

      {:ok,
       %{
         "schema" => @schema,
         "component_type" => "gnmi-collector",
         "component_id" => component_id,
         "partition_id" => partition_id,
         "deployment_mode" => mode,
         "pool_id" => pool_id,
         "ha_replicas" => ha_replicas,
         "nats_url" => nats_url,
         "jetstream_domain" => js_domain,
         "desired_bucket" => DesiredStateBucket.bucket(),
         "lease_bucket" => "gnmi_block_leases",
         "block_count" => 128,
         "redeem_subject" => "serviceradar.control.gnmi.credentials.redeem",
         "probe_subject" => "serviceradar.control.gnmi.probe.#{pool_id}",
         "metrics_subject_prefix" => "metrics.v1",
         "events_subject" => "events.ocsf.gnmi.v1",
         "dialout_listen_addr" => dialout_listen_addr
       }
       |> Enum.reject(fn {_k, v} -> is_nil(v) end)
       |> Map.new()}
    end
  end

  defp validate_mode("local-leaf", nil), do: {:error, :edge_site_id_required_for_local_leaf}
  defp validate_mode(mode, _) when mode in ["local-leaf", "hub"], do: :ok
  defp validate_mode(_, _), do: {:error, :invalid_deployment_mode}

  defp normalize_opt(nil), do: nil

  defp normalize_opt(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_opt(val) when is_atom(val), do: Atom.to_string(val)
  defp normalize_opt(_), do: nil
end
