defmodule ServiceRadarWebNGWeb.Api.NetperfController do
  @moduledoc """
  HTTP/JSON API for managing embedded agent Netperf policies, Hub Responders,
  test profiles, and dispatching on-demand `netperf.run` tests.

  Requires `settings.networks.manage` across all operations.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Monitoring.NetperfService
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  plug RequireJsonObjectBody
       when action in [
              :create_policy,
              :update_policy,
              :create_responder,
              :update_responder,
              :create_profile,
              :update_profile,
              :create_run
            ]

  # --- Policies ---------------------------------------------------------------

  def list_policies(conn, _params) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, policies} <- NetperfService.list_policies(scope) do
      json(conn, %{"data" => Enum.map(policies, &policy_to_json/1)})
    end
  end

  def show_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, policy} <- NetperfService.get_policy(scope, id) do
      json(conn, %{"data" => policy_to_json(policy)})
    end
  end

  def create_policy(conn, _params) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs, responder_ids} <- parse_policy_params(params, false),
         {:ok, policy} <- NetperfService.create_policy(scope, attrs, responder_ids || []) do
      conn
      |> put_status(:created)
      |> json(%{"data" => policy_to_json(policy)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def update_policy(conn, %{"id" => id}) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs, responder_ids} <- parse_policy_params(params, true),
         opts = if(is_list(responder_ids), do: [responder_ids: responder_ids], else: []),
         {:ok, policy} <- NetperfService.update_policy(scope, id, attrs, opts) do
      json(conn, %{"data" => policy_to_json(policy)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def enable_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, policy} <- NetperfService.set_policy_enabled(scope, id, true) do
      json(conn, %{"data" => policy_to_json(policy)})
    end
  end

  def disable_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, policy} <- NetperfService.set_policy_enabled(scope, id, false) do
      json(conn, %{"data" => policy_to_json(policy)})
    end
  end

  def delete_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         :ok <- NetperfService.delete_policy(scope, id) do
      send_resp(conn, :no_content, "")
    end
  end

  # --- Responders -------------------------------------------------------------

  def list_responders(conn, _params) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, responders} <- NetperfService.list_responders(scope) do
      json(conn, %{"data" => Enum.map(responders, &responder_to_json/1)})
    end
  end

  def show_responder(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, responder} <- NetperfService.get_responder(scope, id) do
      json(conn, %{"data" => responder_to_json(responder)})
    end
  end

  def create_responder(conn, _params) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs} <- parse_responder_params(params, false),
         {:ok, responder} <- NetperfService.create_responder(scope, attrs) do
      conn
      |> put_status(:created)
      |> json(%{"data" => responder_to_json(responder)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def update_responder(conn, %{"id" => id}) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs} <- parse_responder_params(params, true),
         {:ok, responder} <- NetperfService.update_responder(scope, id, attrs) do
      json(conn, %{"data" => responder_to_json(responder)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def enable_responder(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, responder} <- NetperfService.set_responder_enabled(scope, id, true) do
      json(conn, %{"data" => responder_to_json(responder)})
    end
  end

  def disable_responder(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, responder} <- NetperfService.set_responder_enabled(scope, id, false) do
      json(conn, %{"data" => responder_to_json(responder)})
    end
  end

  def bump_authority_epoch(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, responder} <- NetperfService.bump_authority_epoch(scope, id) do
      json(conn, %{"data" => responder_to_json(responder)})
    end
  end

  def delete_responder(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         :ok <- NetperfService.delete_responder(scope, id) do
      send_resp(conn, :no_content, "")
    end
  end

  # --- Profiles ---------------------------------------------------------------

  def list_profiles(conn, _params) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, profiles} <- NetperfService.list_profiles(scope) do
      json(conn, %{"data" => Enum.map(profiles, &profile_to_json/1)})
    end
  end

  def show_profile(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, profile} <- NetperfService.get_profile(scope, id) do
      json(conn, %{"data" => profile_to_json(profile)})
    end
  end

  def create_profile(conn, _params) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs} <- parse_profile_params(params, false),
         {:ok, profile} <- NetperfService.create_profile(scope, attrs) do
      conn
      |> put_status(:created)
      |> json(%{"data" => profile_to_json(profile)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def update_profile(conn, %{"id" => id}) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, attrs} <- parse_profile_params(params, true),
         {:ok, profile} <- NetperfService.update_profile(scope, id, attrs) do
      json(conn, %{"data" => profile_to_json(profile)})
    else
      {:error, :invalid_request, message} -> bad_request(conn, message)
      other -> other
    end
  end

  def delete_profile(conn, %{"id" => id}) do
    with {:ok, scope} <- current_user_scope(conn),
         :ok <- NetperfService.delete_profile(scope, id) do
      send_resp(conn, :no_content, "")
    else
      {:error, %Ash.Error.Invalid{errors: errors}} = err ->
        if Enum.any?(errors, &foreign_key_constraint?/1) do
          conn
          |> put_status(:conflict)
          |> json(%{"error" => "profile_in_use", "message" => "Profile is referenced by one or more policies"})
        else
          err
        end

      other ->
        other
    end
  end

  # --- On-Demand Runs ---------------------------------------------------------

  def create_run(conn, _params) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, sender_agent_id, run_params} <- parse_run_request(params),
         {:ok, command_id} <- NetperfService.dispatch_run(scope, sender_agent_id, run_params) do
      conn
      |> put_status(:accepted)
      |> json(%{
        "data" => %{
          "command_id" => to_string(command_id),
          "command_type" => "netperf.run",
          "sender_agent_id" => sender_agent_id,
          "responder_agent_id" => run_params.responder_agent_id,
          "target_address" => run_params.target_address,
          "target_port" => run_params.target_port,
          "protocol" => run_params.protocol,
          "direction" => run_params.direction
        }
      })
    else
      {:error, :invalid_request, message} ->
        bad_request(conn, message)

      {:error, {:invalid_run_param, _, _} = reason} ->
        bad_request(conn, NetperfService.format_dispatch_error(reason))

      {:error, {:agent_offline, _} = reason} ->
        send_dispatch_error(conn, :service_unavailable, "agent_offline", reason)

      {:error, {:agent_busy, _} = reason} ->
        send_dispatch_error(conn, :conflict, "agent_busy", reason)

      {:error, {:agent_capability_missing, _, _} = reason} ->
        send_dispatch_error(conn, :unprocessable_entity, "agent_capability_missing", reason)

      {:error, :netperf_run_unauthorized} ->
        {:error, :forbidden}

      {:error, reason}
      when reason in [
             :netperf_self_target_forbidden,
             :netperf_responder_disabled,
             :target_address_required,
             :responder_agent_id_required,
             :invalid_sender_agent_id,
             :invalid_authority_epoch,
             :netperf_omit_not_less_than_duration,
             :invalid_netperf_protocol,
             :invalid_netperf_direction
           ] ->
        send_dispatch_error(conn, :unprocessable_entity, Atom.to_string(reason), reason)

      {:error, reason} when reason in [:registry_unavailable, :control_session_unavailable] ->
        send_dispatch_error(conn, :service_unavailable, Atom.to_string(reason), reason)

      {:error, {:agent_partition_ambiguous, _} = reason} ->
        send_dispatch_error(conn, :conflict, "agent_partition_ambiguous", reason)

      {:error, reason} when reason in [:unauthorized, :forbidden] ->
        {:error, reason}

      {:error, reason} ->
        send_dispatch_error(conn, :bad_gateway, "dispatch_failed", reason)
    end
  end

  # --- Authorization ----------------------------------------------------------

  defp current_user_scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) -> {:ok, scope}
      _ -> {:error, :unauthorized}
    end
  end

  # --- Parameter Parsers ------------------------------------------------------

  @policy_keys ~w(name description enabled mode profile_id spoke_selector responder_ids)
  @spoke_selector_keys ~w(partition_id tags srql_query agent_uids)
  @spoke_filter_shapes %{
    "agent_uids" => "a non-empty list of agent uids",
    "tags" => "a non-empty object",
    "partition_id" => "a non-empty string",
    "srql_query" => "a non-empty string"
  }
  @responder_keys ~w(agent_uid name enabled advertise_address listen_port udp_enabled max_concurrent_sessions
                     max_total_bandwidth_bps)
  @profile_keys ~w(name description protocol direction bandwidth_bps duration_sec omit_sec parallel packet_length
                   interval_seconds)

  defp reject_unknown_keys(params, allowed) do
    case params |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort() do
      [] -> :ok
      unknown -> {:error, :invalid_request, "Unknown request fields: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp parse_policy_params(params, partial?) do
    with :ok <- reject_unknown_keys(params, @policy_keys),
         {:ok, name} <- parse_required_string(params, "name", partial?),
         {:ok, description} <- parse_optional_string(params, "description"),
         {:ok, enabled} <- parse_optional_bool(params, "enabled"),
         {:ok, mode} <- parse_policy_mode(params, partial?),
         {:ok, profile_id} <- parse_policy_profile_id(params, partial?),
         {:ok, spoke_selector} <- parse_spoke_selector(params),
         {:ok, responder_ids} <- parse_responder_ids(params) do
      attrs =
        %{}
        |> put_if_present(:name, name)
        |> put_if_key(params, "description", :description, description)
        |> put_if_present(:enabled, enabled)
        |> put_if_present(:mode, mode)
        |> put_if_present(:profile_id, profile_id)
        |> put_if_present(:spoke_selector, spoke_selector)

      if partial? and attrs == %{} and is_nil(responder_ids) do
        {:error, :invalid_request, "Provide at least one policy field or responder_ids to update"}
      else
        {:ok, attrs, responder_ids}
      end
    end
  end

  defp parse_responder_params(%{"agent_uid" => _}, true) do
    {:error, :invalid_request, "agent_uid cannot be changed; create a new responder instead"}
  end

  defp parse_responder_params(params, partial?) do
    with :ok <- reject_unknown_keys(params, @responder_keys),
         {:ok, agent_uid} <- parse_required_string(params, "agent_uid", partial?),
         {:ok, name} <- parse_required_string(params, "name", partial?),
         {:ok, enabled} <- parse_optional_bool(params, "enabled"),
         {:ok, advertise_address} <- parse_optional_string(params, "advertise_address"),
         {:ok, listen_port} <- parse_optional_int(params, "listen_port"),
         {:ok, udp_enabled} <- parse_optional_bool(params, "udp_enabled"),
         {:ok, max_concurrent_sessions} <- parse_optional_int(params, "max_concurrent_sessions"),
         {:ok, max_total_bandwidth_bps} <- parse_optional_int(params, "max_total_bandwidth_bps") do
      attrs =
        %{}
        |> put_if_present(:agent_uid, agent_uid)
        |> put_if_present(:name, name)
        |> put_if_present(:enabled, enabled)
        |> put_if_key(params, "advertise_address", :advertise_address, advertise_address)
        |> put_if_present(:listen_port, listen_port)
        |> put_if_present(:udp_enabled, udp_enabled)
        |> put_if_present(:max_concurrent_sessions, max_concurrent_sessions)
        |> put_if_present(:max_total_bandwidth_bps, max_total_bandwidth_bps)

      if partial? and attrs == %{} do
        {:error, :invalid_request, "Provide at least one responder field to update"}
      else
        {:ok, attrs}
      end
    end
  end

  defp parse_profile_params(params, partial?) do
    with :ok <- reject_unknown_keys(params, @profile_keys),
         {:ok, name} <- parse_required_string(params, "name", partial?),
         {:ok, description} <- parse_optional_string(params, "description"),
         {:ok, protocol} <- parse_profile_protocol(params),
         {:ok, direction} <- parse_profile_direction(params),
         {:ok, bandwidth_bps} <- parse_optional_int(params, "bandwidth_bps"),
         {:ok, duration_sec} <- parse_optional_int(params, "duration_sec"),
         {:ok, omit_sec} <- parse_optional_int(params, "omit_sec"),
         {:ok, parallel} <- parse_optional_int(params, "parallel"),
         {:ok, packet_length} <- parse_optional_int(params, "packet_length"),
         {:ok, interval_seconds} <- parse_optional_int(params, "interval_seconds") do
      attrs =
        %{}
        |> put_if_present(:name, name)
        |> put_if_key(params, "description", :description, description)
        |> put_if_present(:protocol, protocol)
        |> put_if_present(:direction, direction)
        |> put_if_present(:bandwidth_bps, bandwidth_bps)
        |> put_if_present(:duration_sec, duration_sec)
        |> put_if_present(:omit_sec, omit_sec)
        |> put_if_present(:parallel, parallel)
        |> put_if_present(:packet_length, packet_length)
        |> put_if_present(:interval_seconds, interval_seconds)

      if partial? and attrs == %{} do
        {:error, :invalid_request, "Provide at least one profile field to update"}
      else
        {:ok, attrs}
      end
    end
  end

  @run_required_keys ~w(sender_agent_id responder_agent_id target_address)
  @run_optional_string_keys ~w(protocol direction)
  @run_integer_keys ~w(target_port bandwidth_bps duration_sec omit_sec parallel packet_length)

  defp parse_run_request(params) do
    with :ok <- reject_unknown_keys(params, @run_required_keys ++ @run_optional_string_keys ++ @run_integer_keys),
         {:ok, scalar_params} <- parse_scalar_run_params(params),
         merged = NetperfService.default_run_params() |> Map.merge(scalar_params) |> default_omit_sec(scalar_params),
         {:ok, run_params} <- NetperfService.build_run_params(merged) do
      {:ok, scalar_params["sender_agent_id"], run_params}
    end
  end

  defp default_omit_sec(merged, %{"omit_sec" => _}), do: merged

  defp default_omit_sec(%{"duration_sec" => duration} = merged, _scalar_params) do
    case Integer.parse(duration) do
      {duration_sec, ""} -> Map.put(merged, "omit_sec", Integer.to_string(max(min(1, duration_sec - 1), 0)))
      _ -> merged
    end
  end

  defp parse_scalar_run_params(params) do
    keys = @run_required_keys ++ @run_optional_string_keys ++ @run_integer_keys

    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, acc} ->
      case run_param(key, Map.get(params, key, :absent)) do
        {:ok, :absent} -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        {:error, _, _} = error -> {:halt, error}
      end
    end)
  end

  defp run_param(key, :absent) when key in @run_required_keys, do: {:error, :invalid_request, "#{key} is required"}
  defp run_param(_key, :absent), do: {:ok, :absent}

  defp run_param("protocol", value) when value in ["tcp", "udp"], do: {:ok, value}
  defp run_param("protocol", _value), do: {:error, :invalid_request, "protocol must be tcp or udp"}

  defp run_param("direction", value) when value in ["upload", "download", "bidirectional"], do: {:ok, value}

  defp run_param("direction", _value),
    do: {:error, :invalid_request, "direction must be upload, download, or bidirectional"}

  defp run_param(key, value) when key in @run_required_keys do
    case parse_nonempty_string(value, key) do
      {:ok, trimmed} -> {:ok, trimmed}
      _ -> {:error, :invalid_request, "#{key} must be a non-blank string"}
    end
  end

  defp run_param(_key, value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp run_param(key, _value), do: {:error, :invalid_request, "#{key} must be an integer"}

  defp parse_required_string(params, key, true) do
    if Map.has_key?(params, key) do
      parse_nonempty_string(params[key], key)
    else
      {:ok, nil}
    end
  end

  defp parse_required_string(params, key, false), do: parse_nonempty_string(params[key], key)

  defp parse_nonempty_string(value, key) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :invalid_request, "#{key} is required"}
      trimmed -> {:ok, trimmed}
    end
  end

  defp parse_nonempty_string(_, key), do: {:error, :invalid_request, "#{key} is required"}

  defp parse_optional_string(params, key) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        case String.trim(value) do
          "" -> {:ok, nil}
          trimmed -> {:ok, trimmed}
        end

      {:ok, _} ->
        {:error, :invalid_request, "#{key} must be a string"}
    end
  end

  defp parse_optional_bool(params, key) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _} -> {:error, :invalid_request, "#{key} must be a boolean"}
    end
  end

  defp parse_optional_int(params, key) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, nil}

      {:ok, value} when is_integer(value) ->
        {:ok, value}

      {:ok, _} ->
        {:error, :invalid_request, "#{key} must be an integer"}
    end
  end

  defp parse_policy_mode(params, partial?) do
    case Map.fetch(params, "mode") do
      :error -> {:ok, if(partial?, do: nil, else: :hub_and_spoke)}
      {:ok, "hub_and_spoke"} -> {:ok, :hub_and_spoke}
      {:ok, "hub_mesh"} -> {:ok, :hub_mesh}
      {:ok, _} -> {:error, :invalid_request, "mode must be hub_and_spoke or hub_mesh"}
    end
  end

  defp parse_profile_protocol(params) do
    case Map.fetch(params, "protocol") do
      :error -> {:ok, nil}
      {:ok, "tcp"} -> {:ok, :tcp}
      {:ok, "udp"} -> {:ok, :udp}
      {:ok, _} -> {:error, :invalid_request, "protocol must be tcp or udp"}
    end
  end

  defp parse_profile_direction(params) do
    case Map.fetch(params, "direction") do
      :error -> {:ok, nil}
      {:ok, "upload"} -> {:ok, :upload}
      {:ok, "download"} -> {:ok, :download}
      {:ok, "bidirectional"} -> {:ok, :bidirectional}
      {:ok, _} -> {:error, :invalid_request, "direction must be upload, download, or bidirectional"}
    end
  end

  defp parse_spoke_selector(params) do
    case Map.fetch(params, "spoke_selector") do
      :error ->
        {:ok, nil}

      {:ok, %{} = selector} ->
        with :ok <- reject_unknown_keys(selector, @spoke_selector_keys),
             :ok <- validate_spoke_filters(selector) do
          {:ok, selector}
        end

      {:ok, _} ->
        {:error, :invalid_request, "spoke_selector must be an object"}
    end
  end

  defp validate_spoke_filters(selector) do
    Enum.reduce_while(selector, :ok, fn {key, value}, :ok ->
      if valid_spoke_filter?(key, value) do
        {:cont, :ok}
      else
        message = "spoke_selector.#{key} must be #{@spoke_filter_shapes[key]}; omit it to match every agent"
        {:halt, {:error, :invalid_request, message}}
      end
    end)
  end

  defp valid_spoke_filter?("agent_uids", [_ | _] = uids), do: Enum.all?(uids, &non_blank_string?/1)
  defp valid_spoke_filter?("tags", tags) when is_map(tags) and map_size(tags) > 0, do: true
  defp valid_spoke_filter?(key, value) when key in ["partition_id", "srql_query"], do: non_blank_string?(value)
  defp valid_spoke_filter?(_key, _value), do: false

  defp non_blank_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp parse_policy_profile_id(params, partial?) do
    case Map.fetch(params, "profile_id") do
      :error when partial? ->
        {:ok, nil}

      :error ->
        {:error, :invalid_request, "profile_id is required"}

      {:ok, value} ->
        case cast_uuid(value) do
          {:ok, uuid} -> {:ok, uuid}
          :error -> {:error, :invalid_request, "profile_id must be a valid 36-character UUID"}
        end
    end
  end

  defp parse_responder_ids(params) do
    case Map.fetch(params, "responder_ids") do
      :error ->
        {:ok, nil}

      {:ok, ids} when is_list(ids) ->
        ids
        |> Enum.reduce_while({:ok, []}, fn id, {:ok, acc} ->
          case cast_uuid(id) do
            {:ok, uuid} ->
              {:cont, {:ok, [uuid | acc]}}

            :error ->
              {:halt, {:error, :invalid_request, "responder_ids must be an array of valid 36-character UUID strings"}}
          end
        end)
        |> case do
          {:ok, uuids} -> {:ok, uuids |> Enum.reverse() |> Enum.uniq()}
          error -> error
        end

      {:ok, _} ->
        {:error, :invalid_request, "responder_ids must be an array of valid 36-character UUID strings"}
    end
  end

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    Ecto.UUID.cast(value)
  end

  defp cast_uuid(_value), do: :error

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)

  defp put_if_key(map, params, param_key, attr_key, value) do
    if Map.has_key?(params, param_key), do: Map.put(map, attr_key, value), else: map
  end

  defp foreign_key_constraint?(%{message: msg}) when is_binary(msg) do
    String.contains?(msg, "foreign key") or String.contains?(msg, "referenced")
  end

  defp foreign_key_constraint?(_), do: false

  defp bad_request(conn, message) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_request", "message" => message})
  end

  defp send_dispatch_error(conn, status, code, reason) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => NetperfService.format_dispatch_error(reason)})
  end

  # --- Serializers ------------------------------------------------------------

  defp policy_to_json(policy) do
    responders =
      case Map.get(policy, :responders) do
        list when is_list(list) -> Enum.map(list, &%{id: &1.id, agent_uid: &1.agent_uid, name: &1.name})
        _ -> []
      end

    %{
      "id" => policy.id,
      "name" => policy.name,
      "description" => policy.description,
      "enabled" => policy.enabled,
      "mode" => to_string(policy.mode),
      "profile_id" => policy.profile_id,
      "spoke_selector" => policy.spoke_selector || %{},
      "authority_epoch" => policy.authority_epoch,
      "responders" => responders,
      "responder_ids" => Enum.map(responders, & &1.id),
      "inserted_at" => format_datetime(policy.inserted_at),
      "updated_at" => format_datetime(policy.updated_at)
    }
  end

  defp responder_to_json(responder) do
    %{
      "id" => responder.id,
      "agent_uid" => responder.agent_uid,
      "name" => responder.name,
      "enabled" => responder.enabled,
      "advertise_address" => responder.advertise_address,
      "listen_port" => responder.listen_port,
      "udp_enabled" => responder.udp_enabled,
      "max_concurrent_sessions" => responder.max_concurrent_sessions,
      "max_total_bandwidth_bps" => responder.max_total_bandwidth_bps,
      "authority_epoch" => responder.authority_epoch,
      "inserted_at" => format_datetime(responder.inserted_at),
      "updated_at" => format_datetime(responder.updated_at)
    }
  end

  defp profile_to_json(profile) do
    %{
      "id" => profile.id,
      "name" => profile.name,
      "description" => profile.description,
      "protocol" => to_string(profile.protocol),
      "direction" => to_string(profile.direction),
      "bandwidth_bps" => profile.bandwidth_bps,
      "duration_sec" => profile.duration_sec,
      "omit_sec" => profile.omit_sec,
      "parallel" => profile.parallel,
      "packet_length" => profile.packet_length,
      "interval_seconds" => profile.interval_seconds,
      "inserted_at" => format_datetime(profile.inserted_at),
      "updated_at" => format_datetime(profile.updated_at)
    }
  end

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: dt
  defp format_datetime(%NaiveDateTime{} = dt), do: dt
  defp format_datetime(other) when is_binary(other), do: other
end
