defmodule ServiceRadarWebNG.Webhooks do
  @moduledoc """
  Shared management of inbound GitHub webhook endpoints for the Settings
  LiveView and the JSON API. Every caller gets the same permission checks,
  input validation and audit records.
  """

  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.Receipt

  require Ash.Query

  @view "settings.webhooks.view"
  @manage "settings.webhooks.manage"
  @credentials "settings.credentials.manage"
  @plugins "settings.plugins.manage"
  @history "settings.webhooks.deliveries.view"

  @receipt_limit 25

  def can_view?(scope), do: can?(scope, @view) or can?(scope, @manage)
  def can_manage?(scope), do: can?(scope, @manage)
  def can_manage_keys?(scope), do: can_manage?(scope) and can?(scope, @credentials)
  def can_assign_agents?(scope), do: can_manage_keys?(scope) and can?(scope, @plugins)
  def can_view_history?(scope), do: can?(scope, @history)

  defp can?(%{user: user, permissions: %MapSet{} = permissions}, permission) when not is_nil(user),
    do: CoreRBAC.Catalog.holds?(permissions, permission)

  defp can?(%{user: user}, permission) when not is_nil(user), do: CoreRBAC.has_permission?(user, permission)
  defp can?(_, _), do: false

  def list_endpoints(scope) do
    with :ok <- allow(can_view?(scope)) do
      Endpoint |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def get_endpoint(scope, id) do
    with :ok <- allow(can_view?(scope)),
         {:ok, id} <- cast(id),
         {:ok, %Endpoint{} = endpoint} <- Ash.get(Endpoint, id, scope: scope, not_found_error?: false) do
      {:ok, endpoint}
    else
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  def credential_options(scope) do
    if can_manage_keys?(scope) do
      NetworkCredentialSecret
      |> Ash.Query.filter(
        provider == "github-webhook" and credential_kind == :opaque and source_type == :internal_encrypted
      )
      |> Ash.read!(scope: scope)
      |> Enum.map(&{&1.name, &1.id})
    else
      []
    end
  end

  def assignment_options(scope) do
    if can_assign_agents?(scope) do
      AddonAssignment
      |> Ash.Query.filter(enabled and addon_id == "webhook")
      |> Ash.Query.load(:addon_package)
      |> Ash.read!(scope: scope)
      |> Enum.filter(&Edge.relay_approved?(&1.addon_package))
      |> Enum.map(&{&1.agent_uid, &1.id})
    else
      []
    end
  end

  def list_receipts(scope, %Endpoint{id: id}) do
    with :ok <- allow(can_view_history?(scope)) do
      Receipt
      |> Ash.Query.filter(endpoint_id == ^id)
      |> Ash.Query.sort(received_at: :desc)
      |> Ash.Query.limit(@receipt_limit)
      |> Ash.read(scope: scope)
    end
  end

  @doc """
  Redacted receiver health: the latest verified ping and, for an agent
  receiver, its effective assignment state. A disabled assignment or a package
  without relay approval is `:revoked`: the agent stops receiving routes, and
  any status row belongs to that agent rather than this assignment.
  """
  def health(scope, %Endpoint{} = endpoint) do
    %{pinged_at: endpoint.pinged_at, receiver: receiver(scope, endpoint)}
  end

  defp receiver(scope, %{assignment_id: id}) when is_binary(id) do
    case Ash.get(AddonAssignment, id, scope: scope, load: [:addon_package]) do
      {:ok, %{enabled: true, agent_uid: uid, addon_package: package, params: params}} ->
        if Edge.relay_approved?(package), do: assigned(scope, id, uid, params), else: revoked()

      _ ->
        revoked()
    end
  end

  defp receiver(_, _), do: nil

  defp assigned(scope, id, uid, params) do
    endpoints =
      Endpoint
      |> Ash.Query.filter(enabled and assignment_id == ^id)
      |> Ash.read!(scope: scope)

    status =
      case AddonStatus |> Ash.Query.filter(agent_uid == ^uid and addon_id == "webhook") |> Ash.read_one(scope: scope) do
        {:ok, status} -> status
        _ -> nil
      end

    %{state: :assigned, desired: Edge.revision(endpoints, Edge.port(params)), status: status, backlog: backlog(status)}
  end

  defp revoked, do: %{state: :revoked, desired: nil, status: nil, backlog: nil}

  defp backlog(%{degradation_reason: "queued records: " <> count}) do
    case Integer.parse(count) do
      {n, _} when n >= 0 -> n
      _ -> nil
    end
  end

  defp backlog(%{state: "running"}), do: 0
  defp backlog(_), do: nil

  def create_endpoint(scope, params) do
    audited(scope, :create, "new", fn ->
      with :ok <- allow(can_manage_keys?(scope)),
           {:ok, attrs} <- settings(params),
           {:ok, credential} <- credential(scope, params["credential_id"]),
           {:ok, action, attrs} <- placement(scope, params, Map.put(attrs, :credential_id, credential)) do
        Ash.create(Endpoint, attrs, action: action, scope: scope)
      end
    end)
  end

  def update_endpoint(scope, ref, params) do
    audited(scope, :update, ref, fn ->
      with :ok <- allow(can_manage?(scope)),
           {:ok, endpoint} <- fetch(scope, ref),
           {:ok, attrs} <- settings(params) do
        Ash.update(endpoint, attrs, action: :update, scope: scope)
      end
    end)
  end

  def delete_endpoint(scope, ref) do
    audited(scope, :delete, ref, fn ->
      with :ok <- allow(can_manage?(scope)),
           {:ok, endpoint} <- fetch(scope, ref),
           :ok <- Ash.destroy(endpoint, scope: scope) do
        {:ok, endpoint}
      end
    end)
  end

  def rotate(scope, ref, key) do
    audited(scope, :rotate, ref, fn ->
      with :ok <- allow(can_manage_keys?(scope)),
           {:ok, endpoint} <- fetch(scope, ref),
           {:ok, key} <- credential(scope, key),
           true <- key != endpoint.credential_id || {:error, {:invalid, "Select a different signing credential."}} do
        Ash.update(endpoint, %{credential_id: key}, action: :rotate, scope: scope)
      end
    end)
  end

  def finish_rotation(scope, ref) do
    audited(scope, :finish_rotation, ref, fn ->
      with :ok <- allow(can_manage_keys?(scope)),
           {:ok, endpoint} <- fetch(scope, ref) do
        Ash.update(endpoint, %{}, action: :finish_rotation, scope: scope)
      end
    end)
  end

  defp fetch(_scope, %Endpoint{} = endpoint), do: {:ok, endpoint}
  defp fetch(scope, id), do: get_endpoint(scope, id)

  defp allow(true), do: :ok
  defp allow(_), do: {:error, :forbidden}

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  defp credential(scope, id) do
    if is_binary(id) and Enum.any?(credential_options(scope), fn {_, known} -> known == id end),
      do: {:ok, id},
      else: {:error, {:invalid, "Choose an authorized GitHub signing credential."}}
  end

  defp placement(scope, params, attrs) do
    assignment = params["assignment_id"]
    base = String.trim_trailing(String.trim(params["external_base"] || ""), "/")
    edge = assignment not in [nil, ""]

    cond do
      edge and not (is_binary(assignment) and Enum.any?(assignment_options(scope), &(elem(&1, 1) == assignment))) ->
        {:error, :forbidden}

      (edge or base != "") and not valid_base?(base) ->
        {:error, {:invalid, "Enter the external HTTPS origin for the receiver."}}

      edge ->
        {:ok, :create_edge, Map.merge(attrs, %{external_base: base, assignment_id: assignment})}

      true ->
        {:ok, :create, Map.put(attrs, :external_base, base)}
    end
  end

  @lists ~w(organizations repositories cidrs)

  defp settings(params) when is_map(params) do
    attrs =
      [
        {"name", :name, &Function.identity/1},
        {"enabled", :enabled, &boolean/1},
        {"organizations", :organizations, &split/1},
        {"repositories", :repositories, &split/1},
        {"subscriptions", :subscriptions, &List.wrap/1},
        {"cidrs", :cidrs, &split/1},
        {"rate_limit", :rate_limit, &Function.identity/1},
        {"max_bytes", :max_bytes, &Function.identity/1}
      ]
      |> Enum.filter(fn {key, _, _} -> Map.has_key?(params, key) end)
      |> Map.new(fn {key, field, cast} -> {field, params |> Map.get(key) |> cast_value(key, cast)} end)

    cond do
      Map.get(attrs, :enabled) == :invalid ->
        {:error, {:invalid, "Enabled must be true or false."}}

      not (is_nil(params["external_base"]) or is_binary(params["external_base"])) ->
        {:error, {:invalid, "Enter the external HTTPS origin as text."}}

      Enum.any?(@lists, &(params |> Map.get(&1) |> invalid_list?())) ->
        {:error, {:invalid, "Organizations, repositories and source CIDRs must be text or lists of text."}}

      not Enum.all?(Map.get(attrs, :cidrs, []), &valid_cidr?/1) ->
        {:error, {:invalid, "Enter valid source CIDRs."}}

      true ->
        {:ok, attrs}
    end
  end

  defp settings(_), do: {:error, {:invalid, "Expected an object."}}

  defp boolean(value) when value in [true, "true"], do: true
  defp boolean(value) when value in [false, "false"], do: false
  defp boolean(_), do: :invalid

  defp cast_value(nil, "subscriptions", _), do: []
  defp cast_value(nil, key, _) when key in @lists, do: []
  defp cast_value(value, _, cast), do: cast.(value)

  defp invalid_list?(nil), do: false
  defp invalid_list?(value) when is_binary(value), do: false
  defp invalid_list?(values) when is_list(values), do: not Enum.all?(values, &is_binary/1)
  defp invalid_list?(_), do: true

  defp split(values) when is_list(values), do: values |> Enum.filter(&is_binary/1) |> Enum.flat_map(&split/1)
  defp split(text) when is_binary(text), do: String.split(String.downcase(text), ~r/[,\s]+/, trim: true)
  defp split(_), do: []

  defp valid_cidr?(value), do: Joiner.cidr_contains_ip?(value, hd(String.split(value, "/")))

  defp valid_base?(base) do
    case URI.new(base) do
      {:ok, %URI{scheme: "https", host: host, path: nil, userinfo: nil, query: nil, fragment: nil}} ->
        is_binary(host) and host != ""

      _ ->
        false
    end
  end

  # Every attempted mutation is recorded once, with only its outcome class:
  # never submitted values, secrets or raw errors.
  defp audited(scope, action, ref, fun) do
    result = fun.()
    {status, outcome, id} = outcome(result, ref)

    AuditWriter.write_async(
      actor: scope && scope.user,
      action: action,
      resource_type: "webhook_endpoint",
      resource_id: id,
      status: status,
      details: %{result: outcome}
    )

    result
  end

  defp outcome({:ok, %Endpoint{id: id}}, _ref), do: {:success, "success", id}
  defp outcome(error, ref), do: {:failure, failure(error), ref_id(ref)}

  defp failure({:error, :forbidden}), do: "forbidden"
  defp failure({:error, :not_found}), do: "not_found"
  defp failure({:error, {:invalid, _}}), do: "invalid"
  defp failure(_), do: "failed"

  defp ref_id(%Endpoint{id: id}), do: id
  defp ref_id("new"), do: "new"

  defp ref_id(ref) do
    case Ecto.UUID.cast(ref) do
      {:ok, id} -> id
      :error -> "unknown"
    end
  end
end
