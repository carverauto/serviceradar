defmodule ServiceRadarWebNGWeb.Api.NorthboundActionController do
  @moduledoc """
  HTTP/JSON API for listing and launching provider-neutral northbound device actions.

  * `GET /api/v1/northbound-actions` (`northbound.actions.view`)
  * `POST /api/v1/northbound-actions/launch` (`northbound.actions.launch`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Forbidden
  alias ServiceRadar.Automation.Northbound.Catalog, as: NorthboundCatalog
  alias ServiceRadar.Automation.Northbound.InvocationService, as: NorthboundInvocationService
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.UidBatches
  alias ServiceRadarWebNG.Northbound.ActionForm, as: NorthboundActionForm
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  plug RequireJsonObjectBody when action in [:launch]

  @view_permission "northbound.actions.view"
  @launch_permission "northbound.actions.launch"
  @max_targets 1_000
  @target_scope "device"
  @launch_keys ~w(descriptor_id device_uids input stop_on_error)

  @doc "GET /api/v1/northbound-actions"
  def index(conn, _params) do
    with {:ok, scope} <- authorize(conn, @view_permission),
         {:ok, actions} <- list_actions(scope, access: :view) do
      json(conn, %{"data" => Enum.map(actions, &serialize_action/1)})
    else
      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing northbound.actions.view permission")

      {:error, :catalog_unavailable} ->
        send_catalog_unavailable(conn)
    end
  end

  @doc "POST /api/v1/northbound-actions/launch"
  def launch(conn, _params) do
    body = RequireJsonObjectBody.json_body(conn)

    with {:ok, fresh_scope} <- authorize(conn, @launch_permission),
         :ok <- reject_unknown_keys(body),
         {:ok, targets} <- parse_targets(body),
         {:ok, on_error} <- parse_on_error(body),
         {:ok, raw_input} <- parse_raw_input(body),
         {:ok, action} <- find_action(fresh_scope, body),
         {:ok, input_values} <- parse_input(action, raw_input) do
      dispatch_batches(conn, fresh_scope, action, targets, input_values, on_error)
    else
      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing northbound.actions.launch permission")

      {:error, :action_not_found} ->
        send_error(conn, :not_found, "action_not_found", "Launchable northbound action not found")

      {:error, :catalog_unavailable} ->
        send_catalog_unavailable(conn)

      {:error, {:invalid_request, code, message}} ->
        send_error(conn, :bad_request, code, message)

      {:error, {:validation, message}} ->
        send_error(conn, :unprocessable_entity, "validation_error", message)
    end
  end

  defp dispatch_batches(conn, scope, action, device_uids, input_values, on_error) do
    actor = scope_actor(scope)

    {status_tag, summary} =
      UidBatches.each(
        device_uids,
        fn batch ->
          case invocation_service_module().create_and_dispatch(
                 %{
                   descriptor_id: Map.get(action, :descriptor_id),
                   targets: Enum.map(batch, &%{kind: "device", device_uid: &1}),
                   input_values: input_values,
                   source: :user,
                   metadata: %{
                     "api_surface" => "northbound_actions",
                     "selected_target_count" => length(batch)
                   }
                 },
                 actor: actor
               ) do
            {:ok, invocation} -> {:ok, length(batch), invocation_summary(invocation, batch)}
            {:error, reason} -> {:error, reason}
          end
        end,
        on_error: on_error
      )

    invocations = summary.extras

    errors =
      Enum.map(summary.errors, &%{reason: &1, message: NorthboundActionForm.format_launch_error(&1, @target_scope)})

    cond do
      summary.applied > 0 ->
        conn
        |> put_status(:accepted)
        |> json(%{
          "data" => %{
            "status" => if(summary.failed == 0 and status_tag == :ok, do: "accepted", else: "partial"),
            "applied" => summary.applied,
            "failed" => summary.failed,
            "total" => summary.total,
            "invocations" => invocations,
            "errors" => Enum.map(errors, & &1.message)
          }
        })

      match?([%{reason: :credential_rule_permission_required} | _], errors) ->
        send_error(
          conn,
          :forbidden,
          "credential_rule_permission_required",
          hd(errors).message
        )

      match?([%{reason: %Forbidden{}} | _], errors) ->
        send_error(conn, :forbidden, "forbidden", hd(errors).message)

      match?([%{reason: :descriptor_not_found} | _], errors) ->
        send_error(conn, :not_found, "descriptor_not_found", hd(errors).message)

      true ->
        send_error(
          conn,
          :unprocessable_entity,
          "launch_failed",
          errors |> List.first() |> then(&((&1 && &1.message) || "Failed to launch northbound action"))
        )
    end
  end

  defp invocation_summary(invocation, batch) do
    %{
      "id" => invocation.id,
      "descriptor_id" => invocation.descriptor_id,
      "action_id" => invocation.action_id,
      "state" => to_string(invocation.state),
      "target_count" => length(batch)
    }
  end

  defp authorize(conn, permission) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp reject_unknown_keys(body) do
    case body |> Map.keys() |> Enum.reject(&(&1 in @launch_keys)) |> Enum.sort() do
      [] -> :ok
      unknown -> {:error, {:invalid_request, "unknown_fields", "Unknown request fields: #{Enum.join(unknown, ", ")}"}}
    end
  end

  defp parse_targets(%{"device_uids" => uids}) when is_list(uids) and uids != [] do
    cond do
      length(uids) > @max_targets ->
        {:error, {:invalid_request, "too_many_targets", "device_uids exceeds maximum of #{@max_targets}"}}

      Enum.all?(uids, &(is_binary(&1) and String.trim(&1) != "")) ->
        {:ok, uids |> Enum.map(&String.trim/1) |> Enum.uniq()}

      true ->
        {:error, {:invalid_request, "invalid_device_uids", "device_uids must contain only non-blank strings"}}
    end
  end

  defp parse_targets(_params) do
    {:error, {:invalid_request, "targets_required", "device_uids must be a non-empty array of device UIDs"}}
  end

  defp parse_on_error(params) do
    case Map.get(params, "stop_on_error", false) do
      true -> {:ok, :halt}
      false -> {:ok, :continue}
      _ -> {:error, {:invalid_request, "invalid_stop_on_error", "stop_on_error must be a boolean"}}
    end
  end

  defp parse_raw_input(params) do
    case Map.fetch(params, "input") do
      :error -> {:ok, %{}}
      {:ok, %{} = input} -> {:ok, input}
      {:ok, _} -> {:error, {:invalid_request, "invalid_input", "input must be a JSON object"}}
    end
  end

  defp find_action(scope, params) do
    with {:ok, descriptor_id} <- requested_descriptor_id(params),
         {:ok, actions} <- list_actions(scope, []) do
      case Enum.find(actions, &(Map.get(&1, :descriptor_id) == descriptor_id)) do
        nil -> {:error, :action_not_found}
        action -> {:ok, action}
      end
    end
  end

  defp list_actions(scope, opts) do
    case catalog_module().list_device_actions(scope, opts) do
      {:ok, actions} -> {:ok, actions}
      {:error, _reason} -> {:error, :catalog_unavailable}
    end
  end

  defp requested_descriptor_id(params) do
    case Map.fetch(params, "descriptor_id") do
      {:ok, value} -> descriptor_uuid(value)
      :error -> {:error, {:invalid_request, "action_required", "descriptor_id is required"}}
    end
  end

  defp descriptor_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid_request, "invalid_action", "descriptor_id must be a UUID"}}
    end
  end

  defp descriptor_uuid(_value), do: {:error, {:invalid_request, "invalid_action", "descriptor_id must be a UUID"}}

  defp parse_input(action, raw_input) do
    case NorthboundActionForm.validate_api_input(action, raw_input) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, reason} -> {:error, {:validation, NorthboundActionForm.format_launch_error(reason, @target_scope)}}
    end
  end

  defp serialize_action(action) do
    %{
      "id" => action.id,
      "descriptor_id" => action.descriptor_id,
      "label" => action.label,
      "description" => action.description,
      "provider_type" => action.provider_type,
      "provider_name" => action.provider_name,
      "scope" => action.scope,
      "input_schema" => action.input_schema,
      "safety_classification" => action.safety_classification,
      "requires_confirmation" => action.requires_confirmation,
      "timeout_seconds" => action.timeout_seconds,
      "metadata" => action.metadata || %{}
    }
  end

  defp scope_actor(%{user: user, permissions: %MapSet{} = permissions}) when not is_nil(user) do
    user
    |> Map.take([:id, :email, :role, :role_profile_id])
    |> Map.put(:permissions, permissions)
  end

  defp scope_actor(%{user: user}) when not is_nil(user), do: user
  defp scope_actor(_scope), do: nil

  defp catalog_module do
    Application.get_env(:serviceradar_web_ng, :northbound_catalog_module, NorthboundCatalog)
  end

  defp invocation_service_module do
    Application.get_env(
      :serviceradar_web_ng,
      :northbound_invocation_service_module,
      NorthboundInvocationService
    )
  end

  defp send_catalog_unavailable(conn) do
    send_error(conn, :service_unavailable, "catalog_unavailable", "Northbound action catalog is unavailable")
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
