defmodule ServiceRadarWebNGWeb.Api.NorthboundActionController do
  @moduledoc """
  HTTP/JSON API for listing and launching provider-neutral northbound actions.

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
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Helpers

  @view_permission "northbound.actions.view"
  @launch_permission "northbound.actions.launch"
  @max_targets 1_000

  @doc "GET /api/v1/northbound-actions"
  def index(conn, params) do
    with {:ok, scope} <- authorize_view(conn),
         {:ok, action_scope} <- parse_action_scope(params["scope"]) do
      actions = load_actions(scope, action_scope)
      json(conn, %{"data" => Enum.map(actions, &serialize_action/1)})
    else
      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing northbound.actions.view permission")

      {:error, :invalid_scope} ->
        send_error(conn, :bad_request, "invalid_scope", "scope must be device, interface, or all")
    end
  end

  @doc "POST /api/v1/northbound-actions/launch"
  def launch(conn, params) when is_map(params) do
    with {:ok, fresh_scope} <- authorize_launch(conn),
         {:ok, targets} <- parse_targets(params),
         target_scope = infer_target_scope(targets),
         {:ok, action} <- find_action(fresh_scope, params, target_scope),
         {:ok, input_values} <- parse_input(action, params, target_scope) do
      on_error = Helpers.on_error_mode(Helpers.stop_on_error?(params["stop_on_error"]))
      dispatch_batches(conn, fresh_scope, action, targets, input_values, on_error, target_scope)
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

  defp dispatch_batches(conn, scope, action, targets, input_values, on_error, target_scope) do
    actor = scope_actor(scope)

    {status_tag, summary} =
      targets
      |> Enum.chunk_every(Helpers.uid_write_batch())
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
                "status" => to_string(invocation.status),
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
              formatted = NorthboundActionForm.format_launch_error(reason, target_scope)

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

  defp authorize_view(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        if RBAC.can?(scope, @view_permission), do: {:ok, scope}, else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp authorize_launch(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [@launch_permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp parse_action_scope(nil), do: {:ok, :all}
  defp parse_action_scope(""), do: {:ok, :all}
  defp parse_action_scope("all"), do: {:ok, :all}
  defp parse_action_scope("device"), do: {:ok, :device}
  defp parse_action_scope("interface"), do: {:ok, :interface}
  defp parse_action_scope(_), do: {:error, :invalid_scope}

  defp load_actions(scope, :device), do: catalog_module().eligible_device_actions(scope)
  defp load_actions(scope, :interface), do: catalog_module().eligible_interface_actions(scope)

  defp load_actions(scope, :all) do
    catalog_module().eligible_device_actions(scope) ++
      catalog_module().eligible_interface_actions(scope)
  end

  defp parse_targets(%{"targets" => targets}) when is_list(targets) and targets != [] do
    if length(targets) > @max_targets do
      {:error, {:invalid_request, "too_many_targets", "targets exceeds maximum of #{@max_targets}"}}
    else
      targets
      |> Enum.reduce_while({:ok, []}, fn target, {:ok, acc} ->
        case normalize_target(target) do
          {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
          {:error, msg} -> {:halt, {:error, {:invalid_request, "invalid_targets", msg}}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end
  end

  defp parse_targets(%{"device_uids" => uids}) when is_list(uids) and uids != [] do
    if length(uids) > @max_targets do
      {:error, {:invalid_request, "too_many_targets", "device_uids exceeds maximum of #{@max_targets}"}}
    else
      cleaned =
        uids
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()

      if cleaned == [] do
        {:error, {:invalid_request, "targets_required", "At least one target is required"}}
      else
        {:ok, Enum.map(cleaned, &%{kind: "device", device_uid: &1})}
      end
    end
  end

  defp parse_targets(_params) do
    {:error, {:invalid_request, "targets_required", "targets or device_uids must be a non-empty array"}}
  end

  defp normalize_target(%{"kind" => kind} = target) when kind in ["device", "interface"] do
    device_uid = trimmed(target["device_uid"])
    interface_uid = trimmed(target["interface_uid"])

    cond do
      kind == "device" and is_binary(device_uid) ->
        {:ok, %{kind: "device", device_uid: device_uid}}

      kind == "interface" and is_binary(device_uid) and is_binary(interface_uid) ->
        {:ok, %{kind: "interface", device_uid: device_uid, interface_uid: interface_uid}}

      kind == "interface" and is_binary(interface_uid) ->
        {:ok, %{kind: "interface", interface_uid: interface_uid}}

      true ->
        {:error, "target of kind '#{kind}' is missing required identifier fields"}
    end
  end

  defp normalize_target(%{} = _target), do: {:error, "each target requires kind ('device' or 'interface')"}
  defp normalize_target(_), do: {:error, "each target must be an object"}

  defp infer_target_scope([%{kind: "interface"} | _]), do: "interface"
  defp infer_target_scope(_), do: "device"

  defp find_action(scope, params, target_scope) do
    raw_id = trimmed(params["descriptor_id"]) || trimmed(params["action_id"])

    if is_nil(raw_id) do
      {:error, {:invalid_request, "action_required", "descriptor_id or action_id is required"}}
    else
      actions =
        case target_scope do
          "interface" -> catalog_module().eligible_interface_actions(scope)
          _ -> catalog_module().eligible_device_actions(scope)
        end

      normalized_descriptor_id = String.replace_prefix(raw_id, "northbound:", "")

      case Enum.find(actions, fn a ->
             a.id == raw_id or a.descriptor_id == raw_id or a.descriptor_id == normalized_descriptor_id
           end) do
        nil -> {:error, :action_not_found}
        action -> {:ok, action}
      end
    end
  end

  defp parse_input(action, params, target_scope) do
    raw_input =
      case params["input_values"] || params["input"] do
        %{} = map -> map
        nil -> %{}
        _ -> :invalid
      end

    if raw_input == :invalid do
      {:error, {:invalid_request, "invalid_input", "input must be a JSON object"}}
    else
      case NorthboundActionForm.parse_input(action, %{"input" => raw_input}) do
        {:ok, parsed} -> {:ok, parsed}
        {:error, reason} -> {:error, {:validation, NorthboundActionForm.format_launch_error(reason, target_scope)}}
      end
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

  defp trimmed(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      s -> s
    end
  end

  defp trimmed(_), do: nil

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
