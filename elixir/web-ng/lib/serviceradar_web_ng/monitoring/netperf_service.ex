defmodule ServiceRadarWebNG.Monitoring.NetperfService do
  @moduledoc """
  Shared domain service for Netperf policies, Hub Responders, test profiles,
  and on-demand `netperf.run` command dispatch.

  Used by both `ServiceRadarWebNGWeb.Api.NetperfController` and
  `ServiceRadarWebNGWeb.Settings.NetperfLive.Index`.
  """

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Monitoring.NetperfPolicy
  alias ServiceRadar.Monitoring.NetperfProfile
  alias ServiceRadar.Monitoring.NetperfResponder
  alias ServiceRadar.Repo

  @manage_permission "settings.networks.manage"

  @default_run_params %{
    "sender_agent_id" => "",
    "responder_agent_id" => "",
    "target_address" => "",
    "target_port" => "5199",
    "profile_id" => "",
    "protocol" => "tcp",
    "direction" => "upload",
    "bandwidth_bps" => "50000000",
    "duration_sec" => "5",
    "omit_sec" => "1",
    "parallel" => "1",
    "packet_length" => "1200"
  }

  @spec default_run_params() :: map()
  def default_run_params, do: @default_run_params

  @spec build_spoke_selector(map()) :: map()
  def build_spoke_selector(params) when is_map(params) do
    %{}
    |> maybe_put_nonempty("partition_id", blank_to_nil(Map.get(params, "spoke_partition_id")))
    |> maybe_put_nonempty("tags", parse_spoke_tags(Map.get(params, "spoke_tags_text")))
    |> maybe_put_nonempty("srql_query", blank_to_nil(Map.get(params, "spoke_srql_query")))
    |> maybe_put_nonempty("agent_uids", parse_agent_uids(Map.get(params, "spoke_agent_uids_text")))
  end

  @spec parse_spoke_tags(String.t() | nil) :: map() | nil
  def parse_spoke_tags(nil), do: nil

  def parse_spoke_tags(text) when is_binary(text) do
    tags =
      text
      |> String.split(~r/[,\n]+/, trim: true)
      |> Enum.reduce(%{}, fn entry, acc ->
        case String.split(entry, "=", parts: 2) do
          [k, v] ->
            key = String.trim(k)
            val = String.trim(v)
            if key != "" and val != "", do: Map.put(acc, key, val), else: acc

          _ ->
            acc
        end
      end)

    if map_size(tags) == 0, do: nil, else: tags
  end

  def parse_spoke_tags(_), do: nil

  @spec parse_agent_uids(String.t() | [String.t()] | nil) :: [String.t()] | nil
  def parse_agent_uids(nil), do: nil

  def parse_agent_uids(uids) when is_list(uids) do
    cleaned =
      uids
      |> Enum.map(&trim_string/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if cleaned == [], do: nil, else: cleaned
  end

  def parse_agent_uids(text) when is_binary(text) do
    text
    |> String.split(~r/[,\s]+/, trim: true)
    |> parse_agent_uids()
  end

  def parse_agent_uids(_), do: nil

  @spec build_run_params(map()) :: {:ok, map()} | {:error, {:invalid_run_param, String.t(), String.t()}}
  def build_run_params(params) when is_map(params) do
    with {:ok, target_port} <- parse_run_int(params, "target_port", "Target Port", 1, 65_535),
         {:ok, bandwidth_bps} <-
           parse_run_int(params, "bandwidth_bps", "Bandwidth Ceiling (bps)", 100_000, 10_000_000_000),
         {:ok, duration_sec} <- parse_run_int(params, "duration_sec", "Duration (s)", 1, 30),
         {:ok, omit_sec} <- parse_run_int(params, "omit_sec", "Omit (s)", 0, 5),
         :ok <- validate_run_omit_below_duration(omit_sec, duration_sec),
         {:ok, parallel} <- parse_run_int(params, "parallel", "Parallel", 1, 8),
         {:ok, packet_length} <- parse_run_int(params, "packet_length", "Packet Size (B)", 64, 65_507) do
      {:ok,
       %{
         responder_agent_id: trim_string(Map.get(params, "responder_agent_id")),
         target_address: trim_string(Map.get(params, "target_address")),
         target_port: target_port,
         protocol: trim_string(Map.get(params, "protocol", "tcp")),
         direction: trim_string(Map.get(params, "direction", "upload")),
         bandwidth_bps: bandwidth_bps,
         duration_sec: duration_sec,
         omit_sec: omit_sec,
         parallel: parallel,
         packet_length: packet_length
       }}
    end
  end

  @spec format_dispatch_error(term()) :: String.t()
  def format_dispatch_error(:netperf_run_unauthorized),
    do: "You do not have permission to dispatch on-demand network performance tests."

  def format_dispatch_error(:invalid_sender_agent_id), do: "Select a valid Spoke Sender agent."
  def format_dispatch_error(:responder_agent_id_required), do: "Select a Hub Responder agent."

  def format_dispatch_error(:netperf_self_target_forbidden),
    do: "Sender agent and Hub Responder agent cannot be the same agent."

  def format_dispatch_error(:target_address_required),
    do: "Target address is required (set an advertise address on the Hub Responder or enter one manually)."

  def format_dispatch_error(:netperf_responder_disabled), do: "The selected Hub Responder is currently disabled."

  def format_dispatch_error(:invalid_authority_epoch),
    do: "Invalid authority epoch override (must be a positive 64-bit integer)."

  def format_dispatch_error(:netperf_omit_not_less_than_duration), do: "Omit (s) must be less than Duration (s)."
  def format_dispatch_error(:invalid_netperf_protocol), do: "Protocol must be tcp or udp."

  def format_dispatch_error(:invalid_netperf_direction), do: "Direction must be upload, download, or bidirectional."

  def format_dispatch_error({:agent_offline, agent_id}),
    do: "Sender agent #{agent_id} is offline (no active ControlStream session)."

  def format_dispatch_error({:agent_capability_missing, agent_id, capability}),
    do: "Sender agent #{agent_id} does not advertise the '#{capability}' capability."

  def format_dispatch_error({:agent_busy, :netperf_run_running}),
    do: "Sender agent already has an active netperf.run execution in progress."

  def format_dispatch_error(:registry_unavailable), do: "Agent registry is currently unavailable."

  def format_dispatch_error(:control_session_unavailable),
    do: "ControlStream session is unavailable for the selected sender agent."

  def format_dispatch_error(:invalid_form_state), do: "Form is no longer active; please reopen it and try again."

  def format_dispatch_error({:invalid_run_param, label, detail}) when is_binary(label) and is_binary(detail),
    do: "#{label} #{detail}"

  def format_dispatch_error(%Ash.Error.Invalid{} = err), do: Exception.message(err)
  def format_dispatch_error(%Ash.Error.Forbidden{} = err), do: Exception.message(err)
  def format_dispatch_error(reason) when is_atom(reason), do: reason |> to_string() |> String.replace("_", " ")
  def format_dispatch_error(reason), do: inspect(reason)

  @doc "Lists Netperf policies with profile and responders preloaded."
  @spec list_policies(map(), keyword()) :: {:ok, [NetperfPolicy.t()]} | {:error, term()}
  def list_policies(scope, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfPolicy
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.load([:profile, :responders])
      |> Ash.Query.sort(name: :asc)
      |> Ash.read(scope: scope)
      |> unwrap_list()
    end
  end

  @doc "Fetches one Netperf policy by ID."
  @spec get_policy(map(), String.t(), keyword()) :: {:ok, NetperfPolicy.t()} | {:error, term()}
  def get_policy(scope, id, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      fetch_policy(scope, id)
    end
  end

  @doc "Creates a Netperf policy and syncs attached responders in one transaction."
  @spec create_policy(map(), map(), [String.t()], keyword()) :: {:ok, NetperfPolicy.t()} | {:error, term()}
  def create_policy(scope, attrs, responder_ids \\ [], opts \\ []) when is_map(attrs) and is_list(responder_ids) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      save_policy_with_responders(:new_policy, nil, attrs, responder_ids, scope)
    end
  end

  @doc "Updates a Netperf policy and optionally syncs responders (`:responder_ids` opt)."
  @spec update_policy(map(), NetperfPolicy.t() | String.t(), map(), keyword()) ::
          {:ok, NetperfPolicy.t()} | {:error, term()}
  def update_policy(scope, policy_or_id, attrs, opts \\ [])

  def update_policy(scope, %NetperfPolicy{} = policy, attrs, opts) when is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      do_update_policy(scope, policy, attrs, opts)
    end
  end

  def update_policy(scope, id, attrs, opts) when is_binary(id) and is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, policy} <- fetch_policy(scope, id) do
      do_update_policy(scope, policy, attrs, opts)
    end
  end

  defp do_update_policy(scope, policy, attrs, opts) do
    responder_ids = Keyword.get(opts, :responder_ids)

    cond do
      attrs == %{} and not is_list(responder_ids) ->
        {:error, :empty_update}

      is_list(responder_ids) ->
        save_policy_with_responders(:edit_policy, policy, attrs, responder_ids, scope)

      true ->
        with {:ok, updated} <- NetperfPolicy.update_policy(policy, attrs, scope: scope) do
          reload_policy(updated.id, scope)
        end
    end
  end

  @doc "Atomically creates or updates a policy and synchronizes its responders."
  @spec save_policy_with_responders(
          :new_policy | :edit_policy,
          NetperfPolicy.t() | nil,
          map(),
          [String.t()],
          map()
        ) :: {:ok, NetperfPolicy.t()} | {:error, term()}
  def save_policy_with_responders(:new_policy, _record, attrs, responder_ids, scope) do
    Repo.transaction(fn ->
      with {:ok, policy} <- NetperfPolicy.create_policy(attrs, scope: scope),
           :ok <- NetperfPolicy.sync_responders(policy.id, responder_ids, scope: scope),
           {:ok, loaded} <- reload_policy(policy.id, scope) do
        loaded
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def save_policy_with_responders(:edit_policy, %NetperfPolicy{} = policy, attrs, responder_ids, scope) do
    Repo.transaction(fn ->
      with {:ok, updated} <- NetperfPolicy.update_policy(policy, attrs, scope: scope),
           :ok <- NetperfPolicy.sync_responders(updated.id, responder_ids, scope: scope),
           {:ok, loaded} <- reload_policy(updated.id, scope) do
        loaded
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def save_policy_with_responders(_show_form, _record, _attrs, _responder_ids, _scope) do
    {:error, :invalid_form_state}
  end

  @doc "Enables or disables a policy by ID or record."
  @spec set_policy_enabled(map(), NetperfPolicy.t() | String.t(), boolean(), keyword()) ::
          {:ok, NetperfPolicy.t()} | {:error, term()}
  def set_policy_enabled(scope, policy_or_id, enabled, opts \\ [])

  def set_policy_enabled(scope, %NetperfPolicy{} = policy, enabled, opts) when is_boolean(enabled) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      do_set_policy_enabled(scope, policy, enabled)
    end
  end

  def set_policy_enabled(scope, id, enabled, opts) when is_binary(id) and is_boolean(enabled) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, policy} <- fetch_policy(scope, id) do
      do_set_policy_enabled(scope, policy, enabled)
    end
  end

  defp do_set_policy_enabled(scope, policy, true) do
    with {:ok, updated} <- NetperfPolicy.enable_policy(policy, scope: scope) do
      reload_policy(updated.id, scope)
    end
  end

  defp do_set_policy_enabled(scope, policy, false) do
    with {:ok, updated} <- NetperfPolicy.disable_policy(policy, scope: scope) do
      reload_policy(updated.id, scope)
    end
  end

  @doc "Toggles a policy's enabled state."
  @spec toggle_policy(NetperfPolicy.t(), map(), keyword()) :: {:ok, NetperfPolicy.t()} | {:error, term()}
  def toggle_policy(policy, scope, opts \\ [])

  def toggle_policy(%NetperfPolicy{enabled: true} = policy, scope, opts),
    do: set_policy_enabled(scope, policy, false, opts)

  def toggle_policy(%NetperfPolicy{} = policy, scope, opts), do: set_policy_enabled(scope, policy, true, opts)

  @doc "Deletes a Netperf policy by ID or record."
  @spec delete_policy(map(), NetperfPolicy.t() | String.t(), keyword()) :: :ok | {:error, term()}
  def delete_policy(scope, policy_or_id, opts \\ [])

  def delete_policy(scope, %NetperfPolicy{} = policy, opts) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfPolicy.delete_policy(policy, scope: scope)
    end
  end

  def delete_policy(scope, id, opts) when is_binary(id) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, policy} <- fetch_policy(scope, id) do
      NetperfPolicy.delete_policy(policy, scope: scope)
    end
  end

  @doc "Lists Hub Responders with agent preloaded."
  @spec list_responders(map(), keyword()) :: {:ok, [NetperfResponder.t()]} | {:error, term()}
  def list_responders(scope, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfResponder
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.load([:agent])
      |> Ash.Query.sort(name: :asc)
      |> Ash.read(scope: scope)
      |> unwrap_list()
    end
  end

  @doc "Fetches one Hub Responder by ID."
  @spec get_responder(map(), String.t(), keyword()) :: {:ok, NetperfResponder.t()} | {:error, term()}
  def get_responder(scope, id, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      fetch_responder(scope, id)
    end
  end

  @doc "Creates a Hub Responder."
  @spec create_responder(map(), map(), keyword()) :: {:ok, NetperfResponder.t()} | {:error, term()}
  def create_responder(scope, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, created} <- NetperfResponder.create_responder(attrs, scope: scope) do
      reload_responder(created.id, scope)
    end
  end

  @doc """
  Updates a Hub Responder. A change of `:enabled` goes through the enable and
  disable actions, so disabling always bumps the authority epoch.
  """
  @spec update_responder(map(), NetperfResponder.t() | String.t(), map(), keyword()) ::
          {:ok, NetperfResponder.t()} | {:error, term()}
  def update_responder(scope, responder_or_id, attrs, opts \\ [])

  def update_responder(scope, %NetperfResponder{} = responder, attrs, opts) when is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      do_update_responder(scope, responder, attrs)
    end
  end

  def update_responder(scope, id, attrs, opts) when is_binary(id) and is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, responder} <- fetch_responder(scope, id) do
      do_update_responder(scope, responder, attrs)
    end
  end

  defp do_update_responder(_scope, _responder, attrs) when map_size(attrs) == 0, do: {:error, :empty_update}

  defp do_update_responder(scope, responder, attrs) do
    {enabled, field_attrs} = Map.pop(attrs, :enabled)

    Repo.transaction(fn ->
      with {:ok, updated} <- NetperfResponder.update_responder(responder, field_attrs, scope: scope),
           {:ok, updated} <- apply_responder_enabled(scope, updated, enabled),
           {:ok, loaded} <- reload_responder(updated.id, scope) do
        loaded
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp apply_responder_enabled(_scope, responder, nil), do: {:ok, responder}
  defp apply_responder_enabled(_scope, %NetperfResponder{enabled: same} = responder, same), do: {:ok, responder}
  defp apply_responder_enabled(scope, responder, true), do: NetperfResponder.enable_responder(responder, scope: scope)
  defp apply_responder_enabled(scope, responder, false), do: NetperfResponder.disable_responder(responder, scope: scope)

  @doc "Enables or disables a Hub Responder."
  @spec set_responder_enabled(map(), NetperfResponder.t() | String.t(), boolean(), keyword()) ::
          {:ok, NetperfResponder.t()} | {:error, term()}
  def set_responder_enabled(scope, responder_or_id, enabled, opts \\ [])

  def set_responder_enabled(scope, %NetperfResponder{} = responder, enabled, opts) when is_boolean(enabled) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      do_set_responder_enabled(scope, responder, enabled)
    end
  end

  def set_responder_enabled(scope, id, enabled, opts) when is_binary(id) and is_boolean(enabled) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, responder} <- fetch_responder(scope, id) do
      do_set_responder_enabled(scope, responder, enabled)
    end
  end

  defp do_set_responder_enabled(scope, responder, true) do
    with {:ok, updated} <- NetperfResponder.enable_responder(responder, scope: scope) do
      reload_responder(updated.id, scope)
    end
  end

  defp do_set_responder_enabled(scope, responder, false) do
    with {:ok, updated} <- NetperfResponder.disable_responder(responder, scope: scope) do
      reload_responder(updated.id, scope)
    end
  end

  @doc "Toggles a Hub Responder's enabled state."
  @spec toggle_responder(NetperfResponder.t(), map(), keyword()) ::
          {:ok, NetperfResponder.t()} | {:error, term()}
  def toggle_responder(responder, scope, opts \\ [])

  def toggle_responder(%NetperfResponder{enabled: true} = responder, scope, opts),
    do: set_responder_enabled(scope, responder, false, opts)

  def toggle_responder(%NetperfResponder{} = responder, scope, opts),
    do: set_responder_enabled(scope, responder, true, opts)

  @doc "Bumps a Hub Responder's authority epoch."
  @spec bump_authority_epoch(map(), NetperfResponder.t() | String.t(), keyword()) ::
          {:ok, NetperfResponder.t()} | {:error, term()}
  def bump_authority_epoch(scope, responder_or_id, opts \\ [])

  def bump_authority_epoch(scope, %NetperfResponder{} = responder, opts) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, updated} <- NetperfResponder.bump_authority_epoch(responder, scope: scope) do
      reload_responder(updated.id, scope)
    end
  end

  def bump_authority_epoch(scope, id, opts) when is_binary(id) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, responder} <- fetch_responder(scope, id),
         {:ok, updated} <- NetperfResponder.bump_authority_epoch(responder, scope: scope) do
      reload_responder(updated.id, scope)
    end
  end

  @doc "Deletes a Hub Responder."
  @spec delete_responder(map(), NetperfResponder.t() | String.t(), keyword()) :: :ok | {:error, term()}
  def delete_responder(scope, responder_or_id, opts \\ [])

  def delete_responder(scope, %NetperfResponder{} = responder, opts) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfResponder.delete_responder(responder, scope: scope)
    end
  end

  def delete_responder(scope, id, opts) when is_binary(id) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, responder} <- fetch_responder(scope, id) do
      NetperfResponder.delete_responder(responder, scope: scope)
    end
  end

  @doc "Lists Netperf profiles."
  @spec list_profiles(map(), keyword()) :: {:ok, [NetperfProfile.t()]} | {:error, term()}
  def list_profiles(scope, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfProfile
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.sort(name: :asc)
      |> Ash.read(scope: scope)
      |> unwrap_list()
    end
  end

  @doc "Fetches one Netperf profile by ID."
  @spec get_profile(map(), String.t(), keyword()) :: {:ok, NetperfProfile.t()} | {:error, term()}
  def get_profile(scope, id, opts \\ []) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      fetch_profile(scope, id)
    end
  end

  @doc "Creates a Netperf profile."
  @spec create_profile(map(), map(), keyword()) :: {:ok, NetperfProfile.t()} | {:error, term()}
  def create_profile(scope, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfProfile.create_profile(attrs, scope: scope)
    end
  end

  @doc "Updates a Netperf profile."
  @spec update_profile(map(), NetperfProfile.t() | String.t(), map(), keyword()) ::
          {:ok, NetperfProfile.t()} | {:error, term()}
  def update_profile(scope, profile_or_id, attrs, opts \\ [])

  def update_profile(scope, %NetperfProfile{} = profile, attrs, opts) when is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      do_update_profile(scope, profile, attrs)
    end
  end

  def update_profile(scope, id, attrs, opts) when is_binary(id) and is_map(attrs) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, profile} <- fetch_profile(scope, id) do
      do_update_profile(scope, profile, attrs)
    end
  end

  defp do_update_profile(_scope, _profile, attrs) when map_size(attrs) == 0, do: {:error, :empty_update}

  defp do_update_profile(scope, profile, attrs) do
    NetperfProfile.update_profile(profile, attrs, scope: scope)
  end

  @doc "Deletes a Netperf profile."
  @spec delete_profile(map(), NetperfProfile.t() | String.t(), keyword()) :: :ok | {:error, term()}
  def delete_profile(scope, profile_or_id, opts \\ [])

  def delete_profile(scope, %NetperfProfile{} = profile, opts) do
    with {:ok, scope} <- authorize_request(scope, opts) do
      NetperfProfile.delete_profile(profile, scope: scope)
    end
  end

  def delete_profile(scope, id, opts) when is_binary(id) do
    with {:ok, scope} <- authorize_request(scope, opts),
         {:ok, profile} <- fetch_profile(scope, id) do
      NetperfProfile.delete_profile(profile, scope: scope)
    end
  end

  @doc "Dispatches an on-demand `netperf.run` command using the configured command bus."
  @spec dispatch_run(map(), String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def dispatch_run(scope, sender_agent_id, params, opts \\ []) when is_map(params) do
    with {:ok, %{user: user}} <- authorize_request(scope, opts) do
      command_bus = Application.get_env(:serviceradar_web_ng, :netperf_command_bus, AgentCommandBus)
      command_bus.dispatch_netperf_run(sender_agent_id, params, actor: user)
    end
  end

  defp fetch_policy(scope, id) do
    with {:ok, uuid} <- validate_uuid(id) do
      reload_policy(uuid, scope)
    end
  end

  defp fetch_responder(scope, id) do
    with {:ok, uuid} <- validate_uuid(id) do
      reload_responder(uuid, scope)
    end
  end

  defp fetch_profile(scope, id) do
    with {:ok, uuid} <- validate_uuid(id) do
      NetperfProfile
      |> Ash.Query.for_read(:by_id, %{id: uuid})
      |> Ash.read_one(scope: scope)
      |> case do
        {:ok, %NetperfProfile{} = profile} -> {:ok, profile}
        {:ok, nil} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp reload_policy(id, scope) do
    NetperfPolicy
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.Query.load([:profile, :responders])
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %NetperfPolicy{} = policy} -> {:ok, policy}
      {:ok, nil} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reload_responder(id, scope) do
    NetperfResponder
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.Query.load([:agent])
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %NetperfResponder{} = responder} -> {:ok, responder}
      {:ok, nil} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize_request(scope, opts) do
    if Keyword.get(opts, :authorize?, true) do
      authorize(scope)
    else
      case scope do
        %{user: user} when not is_nil(user) -> {:ok, scope}
        _ -> {:error, :forbidden}
      end
    end
  end

  defp authorize(scope) do
    case CurrentUserAuthority.authorize(scope, [@manage_permission]) do
      {:ok, %{user: user, permissions: permissions}} ->
        {:ok, scope |> Map.put(:user, user) |> Map.put(:permissions, permissions)}

      {:error, _reason} ->
        {:error, :forbidden}
    end
  end

  defp validate_uuid(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp validate_uuid(_), do: {:error, :not_found}

  defp unwrap_list({:ok, %Ash.Page.Keyset{results: results}}), do: {:ok, results}
  defp unwrap_list({:ok, results}) when is_list(results), do: {:ok, results}
  defp unwrap_list({:error, reason}), do: {:error, reason}

  defp validate_run_omit_below_duration(omit_sec, duration_sec) when omit_sec < duration_sec, do: :ok

  defp validate_run_omit_below_duration(_omit_sec, _duration_sec),
    do: {:error, {:invalid_run_param, "Omit (s)", "must be less than Duration (s)."}}

  defp parse_run_int(params, key, label, min_val, max_val) do
    case Map.get(params, key) do
      value when is_integer(value) ->
        validate_run_int_range(value, label, min_val, max_val)

      value when is_binary(value) ->
        case String.trim(value) do
          "" ->
            {:error, {:invalid_run_param, label, "is required and must be an integer."}}

          trimmed ->
            case Integer.parse(trimmed) do
              {parsed, ""} ->
                validate_run_int_range(parsed, label, min_val, max_val)

              _ ->
                {:error, {:invalid_run_param, label, "must be a valid integer."}}
            end
        end

      _ ->
        {:error, {:invalid_run_param, label, "is required and must be a valid integer."}}
    end
  end

  defp validate_run_int_range(value, label, min_val, max_val) do
    if value >= min_val and value <= max_val do
      {:ok, value}
    else
      {:error, {:invalid_run_param, label, "must be between #{min_val} and #{max_val}."}}
    end
  end

  defp trim_string(value) when is_binary(value), do: String.trim(value)
  defp trim_string(_), do: ""

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp maybe_put_nonempty(map, _key, nil), do: map
  defp maybe_put_nonempty(map, _key, ""), do: map
  defp maybe_put_nonempty(map, key, value), do: Map.put(map, key, value)
end
