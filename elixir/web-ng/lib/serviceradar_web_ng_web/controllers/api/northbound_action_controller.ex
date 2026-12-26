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
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Northbound.ActionForm, as: NorthboundActionForm
  alias ServiceRadarWebNG.RBAC

  @view_permission "northbound.actions.view"
  @launch_permission "northbound.actions.launch"
  @max_targets 1_000
  @target_scope "device"

  @doc "GET /api/v1/northbound-actions"
  def index(conn, _params) do
    case authorize(conn, @view_permission) do
      {:ok, scope} ->
        actions = catalog_module().viewable_device_actions(scope)
        json(conn, %{"data" => Enum.map(actions, &serialize_action/1)})

      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing northbound.actions.view permission")
    end
  end

  @doc "POST /api/v1/northbound-actions/launch"
  def launch(conn, params) when is_map(params) do
    with {:ok, fresh_scope} <- authorize(conn, @launch_permission),
         {:ok, targets} <- parse_targets(params),
         {:ok, on_error} <- parse_on_error(params),
         {:ok, raw_input} <- parse_raw_input(params),
         {:ok, action} <- find_action(fresh_scope, params),
         {:ok, input_values} <- parse_input(action, raw_input) do
      dispatch_batches(conn, fresh_scope, action, targets, input_values, on_error)
    else
      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing northbound.actions.launch permission")

      {:error, :action_not_found} ->
        send_error(conn, :not_found, "action_not_found", "Launchable northbound action not found")

      {:error, {:invalid_request, code, message}} ->
        send_error(conn, :bad_request, code, message)

      {:error, {:validation, message}} ->
        send_error(conn, :unprocessable_entity, "validation_error", message)
    end
  end

  defp dispatch_batches(conn, scope, action, targets, input_values, on_error) do
    actor = scope_actor(scope)

    {status_tag, summary} =
      targets
      |> Enum.chunk_every(NorthboundActionForm.launch_batch_size())
      |> Enum.reduce_while(
        {:ok, %{applied: 0, failed: 0, total: length(targets), errors: [], invocations: []}},
        fn batch, {:ok, acc} ->
          case invocation_service_module().create_and_dispatch(
                 %{
                   descriptor_id: Map.get(action, :descriptor_id),
                   targets: batch,
                   input_values: input_values,
                   source: :user,
                   metadata: %{
                     "api_surface" => "northbound_actions",
                     "selected_target_count" => length(batch)
                   }
                 },
                 actor: actor
               ) do
            {:ok, invocation} ->
              inv_summary = %{
                "id" => invocation.id,
                "descriptor_id" => invocation.descriptor_id,
                "action_id" => invocation.action_id,
                "state" => to_string(invocation.state),
                "target_count" => length(batch)
              }

              {:cont,
               {:ok,
                %{
                  acc
                  | applied: acc.applied + length(batch),
                    invocations: [inv_summary | acc.invocations]
                }}}

            {:error, reason} ->
              formatted = NorthboundActionForm.format_launch_error(reason, @target_scope)

              next_acc = %{
                acc
                | failed: acc.failed + length(batch),
                  errors: [%{reason: reason, message: formatted} | acc.errors]
              }

              if on_error == :halt do
                {:halt, {:error, next_acc}}
              else
                {:cont, {:ok, next_acc}}
              end
          end
        end
      )

    invocations = Enum.reverse(summary.invocations)
    errors = Enum.reverse(summary.errors)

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

  defp parse_targets(%{"device_uids" => uids}) when is_list(uids) and uids != [] do
    cond do
      length(uids) > @max_targets ->
        {:error, {:invalid_request, "too_many_targets", "device_uids exceeds maximum of #{@max_targets}"}}

      Enum.all?(uids, &(is_binary(&1) and String.trim(&1) != "")) ->
        {:ok, uids |> Enum.map(&String.trim/1) |> Enum.uniq() |> Enum.map(&%{kind: "device", device_uid: &1})}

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
    with {:ok, field, value} <- requested_action_id(params) do
      scope
      |> catalog_module().eligible_device_actions()
      |> Enum.find(&(Map.get(&1, field) == value))
      |> case do
        nil -> {:error, :action_not_found}
        action -> {:ok, action}
      end
    end
  end

  defp requested_action_id(params) do
    case {Map.fetch(params, "descriptor_id"), Map.fetch(params, "action_id")} do
      {{:ok, _}, {:ok, _}} ->
        {:error, {:invalid_request, "invalid_action", "Provide descriptor_id or action_id, not both"}}

      {{:ok, value}, :error} ->
        descriptor_uuid(value)

      {:error, {:ok, value}} ->
        with {:ok, id} <- nonblank_id(value, "action_id"), do: {:ok, :id, id}

      {:error, :error} ->
        {:error, {:invalid_request, "action_required", "descriptor_id or action_id is required"}}
    end
  end

  defp descriptor_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, :descriptor_id, uuid}
      :error -> {:error, {:invalid_request, "invalid_action", "descriptor_id must be a UUID"}}
    end
  end

  defp descriptor_uuid(_value), do: {:error, {:invalid_request, "invalid_action", "descriptor_id must be a UUID"}}

  defp nonblank_id(value, field) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, {:invalid_request, "invalid_action", "#{field} must be a non-blank string"}}
      trimmed -> {:ok, trimmed}
    end
  end

  defp nonblank_id(_value, field),
    do: {:error, {:invalid_request, "invalid_action", "#{field} must be a non-blank string"}}

  defp parse_input(action, raw_input) do
    case NorthboundActionForm.parse_input(action, %{"input" => raw_input}) do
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
    |> Map.put(:permissions, CoreRBAC.permissions_for_user(user, fresh?: true) || permissions)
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

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
