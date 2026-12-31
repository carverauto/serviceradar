defmodule ServiceRadarWebNGWeb.Api.GnmiProfileController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for gNMI collector profiles,
  SRQL target preview, and desired-state NATS KV synchronization.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNG.Gnmi
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @presets %{
    "standard_interface" => :standard_interface,
    "spectrum_x_roce" => :spectrum_x_roce,
    "arista_sonic_optics" => :arista_sonic_optics,
    "routing_control_plane" => :routing_control_plane,
    "custom" => :custom
  }

  @connection_modes %{
    "dial_in" => :dial_in,
    "dial_out_grpctunnel" => :dial_out_grpctunnel
  }

  @tls_modes %{
    "verified_tls" => :verified_tls,
    "mtls" => :mtls,
    "skip_verify" => :skip_verify
  }

  def index(conn, params) do
    opts =
      Enum.reject([limit: params["limit"]], fn {_k, v} -> is_nil(v) end)

    with {:ok, profiles} <- gnmi_module().list_profiles(get_scope(conn), opts) do
      json(conn, %{"data" => Enum.map(profiles, &profile_to_json/1)})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, profile} <- gnmi_module().get_profile(get_scope(conn), id) do
      profile_response(conn, profile)
    end
  end

  def create(conn, params) do
    with {:ok, attrs} <- normalize_profile_attrs(params),
         {:ok, profile} <-
           ConfigurationRequest.create(
             conn,
             params,
             fn -> gnmi_module().create_profile(get_scope(conn), attrs) end,
             fn id -> gnmi_module().get_profile(get_scope(conn), id) end,
             required: false
           ) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(profile)
      |> json(%{"data" => profile_to_json(profile)})
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_request", "message" => message})

      error ->
        error
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, attrs} <- normalize_profile_attrs(params, partial: true),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, profile} <- gnmi_module().update_profile(get_scope(conn), id, attrs, mutation_opts) do
      profile_response(conn, profile)
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_request", "message" => message})

      error ->
        error
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         :ok <- gnmi_module().delete_profile(get_scope(conn), id, mutation_opts) do
      send_resp(conn, :no_content, "")
    end
  end

  def sync(conn, _params) do
    with {:ok, summary} <- gnmi_module().sync_profiles(get_scope(conn)) do
      json(conn, %{"data" => summary})
    end
  end

  def preview(conn, params) do
    target_query = params["target_query"] || "in:devices"

    case gnmi_module().preview_targets(get_scope(conn), target_query) do
      {:ok, result} ->
        json(conn, %{"data" => result})

      {:error, reason} when reason in [:invalid_target_query] ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_target_query", "message" => "target_query must be a valid SRQL string"})

      error ->
        error
    end
  end

  defp profile_response(conn, profile) do
    conn
    |> ConfigurationRequest.put_etag(profile)
    |> json(%{"data" => profile_to_json(profile)})
  end

  defp normalize_profile_attrs(params, opts \\ []) do
    partial? = Keyword.get(opts, :partial, false)

    with {:ok, preset} <- optional_enum(params, "preset", @presets),
         {:ok, connection_mode} <- optional_enum(params, "connection_mode", @connection_modes),
         {:ok, tls_mode} <- optional_enum(params, "tls_mode", @tls_modes),
         {:ok, port} <- optional_integer(params, "port", 1, 65_535),
         {:ok, priority} <- optional_integer(params, "priority", 0, 100_000),
         {:ok, sample_interval} <- optional_integer(params, "sample_interval_seconds", 1, 3_600),
         {:ok, heartbeat_interval} <- optional_integer(params, "heartbeat_interval_seconds", 1, 86_400),
         {:ok, max_in_flight} <- optional_integer(params, "max_in_flight", 1, 256),
         {:ok, enabled} <- optional_boolean(params, "enabled"),
         {:ok, require_alpn_h2} <- optional_boolean(params, "require_alpn_h2"),
         {:ok, subscriptions} <- optional_map_list(params, "subscriptions"),
         {:ok, metric_mappings} <- optional_map_list(params, "metric_mappings") do
      attrs =
        %{
          name: params["name"],
          description: params["description"],
          enabled: enabled,
          priority: priority,
          preset: preset,
          target_query: params["target_query"],
          pool_id: params["pool_id"],
          partition_id: params["partition_id"],
          port: port,
          connection_mode: connection_mode,
          tls_mode: tls_mode,
          require_alpn_h2: require_alpn_h2,
          ca_pem_ref: params["ca_pem_ref"],
          server_name_override: params["server_name_override"],
          sample_interval_seconds: sample_interval,
          heartbeat_interval_seconds: heartbeat_interval,
          max_in_flight: max_in_flight,
          subscriptions: subscriptions,
          metric_mappings: metric_mappings,
          credential_secret_id: params["credential_secret_id"],
          credential_rule_id: params["credential_rule_id"]
        }
        |> Enum.reject(fn {key, value} ->
          is_nil(value) and
            (key not in [
               :description,
               :server_name_override,
               :credential_secret_id,
               :credential_rule_id
             ] or not Map.has_key?(params, Atom.to_string(key)))
        end)
        |> Map.new()

      if partial? or (is_binary(attrs[:name]) and String.trim(attrs[:name]) != "") do
        {:ok, attrs}
      else
        {:error, :invalid_request, "name is required"}
      end
    end
  end

  defp optional_enum(params, key, mapping) do
    case Map.get(params, key) do
      nil ->
        {:ok, nil}

      val when is_atom(val) ->
        if val in Map.values(mapping),
          do: {:ok, val},
          else: {:error, :invalid_request, "invalid #{key}"}

      val when is_binary(val) ->
        case Map.fetch(mapping, String.trim(val)) do
          {:ok, atom} -> {:ok, atom}
          :error -> {:error, :invalid_request, "invalid #{key}"}
        end

      _ ->
        {:error, :invalid_request, "invalid #{key}"}
    end
  end

  defp optional_integer(params, key, min_val, max_val) do
    case Map.get(params, key) do
      nil ->
        {:ok, nil}

      val when is_integer(val) and val >= min_val and val <= max_val ->
        {:ok, val}

      val when is_binary(val) ->
        case Integer.parse(String.trim(val)) do
          {parsed, ""} when parsed >= min_val and parsed <= max_val -> {:ok, parsed}
          _ -> {:error, :invalid_request, "#{key} must be an integer between #{min_val} and #{max_val}"}
        end

      _ ->
        {:error, :invalid_request, "#{key} must be an integer between #{min_val} and #{max_val}"}
    end
  end

  defp optional_boolean(params, key) do
    case Map.get(params, key) do
      nil -> {:ok, nil}
      val when is_boolean(val) -> {:ok, val}
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      _ -> {:error, :invalid_request, "#{key} must be a boolean"}
    end
  end

  defp optional_map_list(params, key) do
    case Map.get(params, key) do
      nil ->
        {:ok, nil}

      list when is_list(list) ->
        if Enum.all?(list, &is_map/1) do
          {:ok, list}
        else
          {:error, :invalid_request, "#{key} must be a list of objects"}
        end

      _ ->
        {:error, :invalid_request, "#{key} must be an array"}
    end
  end

  defp profile_to_json(profile) do
    %{
      id: profile.id,
      name: profile.name,
      description: profile.description,
      enabled: profile.enabled,
      priority: profile.priority,
      preset: to_string(profile.preset),
      target_query: profile.target_query,
      pool_id: profile.pool_id,
      partition_id: profile.partition_id,
      port: profile.port,
      connection_mode: to_string(profile.connection_mode),
      tls_mode: to_string(profile.tls_mode),
      require_alpn_h2: profile.require_alpn_h2,
      ca_pem_ref: profile.ca_pem_ref,
      server_name_override: profile.server_name_override,
      sample_interval_seconds: profile.sample_interval_seconds,
      heartbeat_interval_seconds: profile.heartbeat_interval_seconds,
      max_in_flight: profile.max_in_flight,
      subscriptions: profile.subscriptions || [],
      metric_mappings: profile.metric_mappings || [],
      credential_secret_id: profile.credential_secret_id,
      credential_rule_id: profile.credential_rule_id,
      revision: profile.revision,
      inserted_at: format_datetime(profile.inserted_at),
      updated_at: format_datetime(profile.updated_at)
    }
  end

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: UserSessionAuth.format_datetime(dt)

  defp format_datetime(%NaiveDateTime{} = dt) do
    dt |> DateTime.from_naive!("Etc/UTC") |> UserSessionAuth.format_datetime()
  end

  defp get_scope(conn), do: conn.assigns[:current_scope]

  defp gnmi_module do
    Application.get_env(:serviceradar_web_ng, :gnmi_service, Gnmi)
  end
end
