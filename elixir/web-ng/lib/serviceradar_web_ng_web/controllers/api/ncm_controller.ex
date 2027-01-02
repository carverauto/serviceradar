defmodule ServiceRadarWebNGWeb.Api.NcmController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for Network Configuration
  Management (`/api/v1/ncm/...`).

  Delegates all authorization, validation, and orchestration to
  `ServiceRadarWebNG.Ncm`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNGWeb.Api.NcmController.Presenters

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def list_profiles(conn, _params) do
    respond(conn, Ncm.list_profiles(scope(conn)), &Enum.map(&1, fn p -> Presenters.profile_json(p) end))
  end

  def create_profile(conn, params) do
    attrs =
      take_atoms(
        params,
        ~w(name description enabled target_query vendor_syntax config_kinds schedule_cron transport port addon_agent_id addon_instance timeout_seconds credential_rule_id gnmi_encoding gnmi_origin gnmi_paths gnmi_tls_mode gnmi_port gnmi_server_name gnmi_write_enabled supersede_external_ncm metadata)
      )

    respond(conn, Ncm.create_profile(scope(conn), attrs), &Presenters.profile_json/1, :created)
  end

  def update_profile(conn, %{"id" => id} = params) do
    attrs =
      take_atoms(
        params,
        ~w(description enabled target_query vendor_syntax config_kinds schedule_cron transport port addon_agent_id addon_instance timeout_seconds credential_rule_id gnmi_encoding gnmi_origin gnmi_paths gnmi_tls_mode gnmi_port gnmi_server_name gnmi_write_enabled supersede_external_ncm metadata)
      )

    respond(conn, Ncm.update_profile(scope(conn), id, attrs), &Presenters.profile_json/1)
  end

  def list_revisions(conn, params) do
    opts = [
      device_uid: params["device_uid"],
      config_format: params["config_format"],
      transport_used: params["transport_used"],
      secrets_masked: parse_optional_bool(params["secrets_masked"]),
      external_revision_id: params["external_revision_id"],
      sort_by: params["sort_by"],
      sort_dir: params["sort_dir"],
      limit: parse_limit(params["limit"])
    ]

    respond(conn, Ncm.list_revisions(scope(conn), opts), &Enum.map(&1, fn r -> Presenters.revision_json(r, false) end))
  end

  def show_revision(conn, %{"id" => id}) do
    respond(conn, Ncm.get_revision(scope(conn), id), &Presenters.revision_json(&1, true))
  end

  def list_captures(conn, params) do
    opts = [
      device_uid: params["device_uid"],
      config_format: params["config_format"],
      transport_used: params["transport_used"],
      secrets_masked: parse_optional_bool(params["secrets_masked"]),
      external_revision_id: params["external_revision_id"],
      changed_only: params["changed"] == "true",
      limit: parse_limit(params["limit"])
    ]

    respond(conn, Ncm.list_captures(scope(conn), opts), &Enum.map(&1, fn c -> Presenters.capture_json(c) end))
  end

  def list_stanzas(conn, %{"revision_id" => revision_id} = params) do
    opts = [config_format: params["config_format"], yang_path: params["yang_path"]]
    respond(conn, Ncm.list_stanzas(scope(conn), revision_id, opts), &Enum.map(&1, fn s -> Presenters.stanza_json(s) end))
  end

  def list_stanzas(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "revision_id is required"})
  end

  def diff(conn, %{"from" => from_id, "to" => to_id} = params) do
    opts = [
      context_lines: parse_limit(params["context"], 3),
      mode: params["mode"] || "unified",
      stanza_kind: params["stanza_kind"],
      parent_stanza_key: params["parent_stanza_key"],
      stanza_key: params["stanza_key"]
    ]

    respond(conn, Ncm.diff_revisions(scope(conn), from_id, to_id, opts), & &1)
  end

  def diff(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "from and to revision IDs are required"})
  end

  def search(conn, params) do
    with {:ok, query} <- parse_optional_string(params["q"], "", :invalid_search_query),
         {:ok, target} <- parse_search_target(params["target"]),
         {:ok, stanza_kind} <- parse_optional_string(params["stanza_kind"], nil, :invalid_stanza_kind),
         {:ok, device_uid} <- parse_optional_string(params["device_uid"], nil, :invalid_device_uid),
         {:ok, config_format} <- parse_optional_string(params["config_format"], nil, :invalid_config_format),
         {:ok, transport_used} <- parse_optional_string(params["transport_used"], nil, :invalid_transport_used),
         {:ok, yang_path} <- parse_optional_string(params["yang_path"], nil, :invalid_yang_path),
         {:ok, limit} <- parse_strict_limit(params["limit"], 50) do
      opts = [
        target: target,
        stanza_kind: stanza_kind,
        device_uid: device_uid,
        config_format: config_format,
        transport_used: transport_used,
        yang_path: yang_path,
        limit: limit
      ]

      respond(conn, Ncm.search_configs(scope(conn), query, opts), & &1)
    else
      {:error, reason} -> handle_error(conn, {:error, reason})
    end
  end

  def capture(conn, %{"device_uid" => device_uid} = params) do
    case Ncm.trigger_capture(scope(conn), device_uid, params) do
      {:ok, exec, targets} ->
        conn
        |> put_status(:accepted)
        |> json(%{
          "data" => %{
            "execution" => Presenters.execution_json(exec),
            "targets" => Enum.map(targets, &Presenters.target_json/1)
          }
        })

      error ->
        handle_error(conn, error)
    end
  end

  def capture(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "device_uid is required"})
  end

  def list_scripts(conn, _params) do
    respond(conn, Ncm.list_scripts(scope(conn)), &Enum.map(&1, fn s -> Presenters.script_json(s) end))
  end

  def show_capabilities(conn, %{"device_uid" => device_uid}) do
    respond(conn, Ncm.get_capabilities(scope(conn), device_uid), & &1)
  end

  def show_capabilities(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "device_uid is required"})
  end

  def probe_capabilities(conn, params) do
    case Ncm.probe_capabilities(scope(conn), params) do
      {:ok, report} ->
        json(conn, %{"data" => report})

      {:error, :raw_credentials_not_allowed} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          "error" => "raw_credentials_not_allowed",
          "message" => "Raw gNMI credentials are not accepted; use Settings -> Networks -> Credentials"
        })

      error ->
        handle_error(conn, error)
    end
  end

  def update_capabilities(conn, params) do
    respond(conn, Ncm.set_capabilities_write_enabled(scope(conn), params), & &1)
  end

  def preview_script(conn, %{"id" => id} = params) do
    case parse_execution_variables(params) do
      {:ok, variables} -> respond(conn, Ncm.preview_script(scope(conn), id, variables), & &1)
      {:error, reason} -> handle_error(conn, {:error, reason})
    end
  end

  def create_script(conn, params) do
    attrs =
      take_atoms(
        params,
        ~w(name description execution_kind cli_template gnmi_operations variables vendor_syntaxes pre_backup post_backup approval_required rollback_on_failure timeout_seconds metadata)
      )

    respond(conn, Ncm.create_script(scope(conn), attrs), &Presenters.script_json/1, :created)
  end

  def list_diagnostics(conn, _params) do
    respond(conn, Ncm.list_diagnostics(scope(conn)), &Enum.map(&1, fn d -> Presenters.diagnostic_json(d) end))
  end

  def preview_diagnostic(conn, %{"id" => id} = params) do
    case parse_execution_variables(params) do
      {:ok, variables} -> respond(conn, Ncm.preview_diagnostic(scope(conn), id, variables), & &1)
      {:error, reason} -> handle_error(conn, {:error, reason})
    end
  end

  def create_diagnostic(conn, params) do
    attrs =
      take_atoms(
        params,
        ~w(name description execution_kind cli_template gnmi_origin gnmi_paths gnmi_data_type gnmi_encoding variables vendor_syntaxes timeout_seconds metadata)
      )

    respond(conn, Ncm.create_diagnostic(scope(conn), attrs), &Presenters.diagnostic_json/1, :created)
  end

  def list_executions(conn, _params) do
    respond(conn, Ncm.list_executions(scope(conn)), &Enum.map(&1, fn e -> Presenters.execution_json(e) end))
  end

  def show_execution(conn, %{"id" => id}) do
    respond(conn, Ncm.get_execution(scope(conn), id), fn %{execution: e, targets: ts} ->
      %{"execution" => Presenters.execution_json(e), "targets" => Enum.map(ts, &Presenters.target_json/1)}
    end)
  end

  def create_execution(conn, params) do
    with {:ok, kind} <- Ncm.normalize_generic_kind(params["kind"]),
         {:ok, devices} <- parse_execution_devices(params),
         {:ok, variables} <- parse_execution_variables(params),
         {:ok, canary_count} <- parse_optional_int(params["canary_count"], 1, :invalid_canary_count),
         {:ok, max_concurrency} <-
           parse_optional_int(params["max_concurrency"], 4, :invalid_max_concurrency) do
      attrs = %{
        kind: kind,
        script_id: params["script_id"],
        diagnostic_id: params["diagnostic_id"],
        restore_revision_id: params["restore_revision_id"],
        target_query: params["target_query"],
        vendor_syntax: params["vendor_syntax"],
        config_kind: params["config_kind"],
        variables: variables,
        canary_count: canary_count,
        max_concurrency: max_concurrency,
        rollback_on_failure: Map.get(params, "rollback_on_failure"),
        approval_required: Map.get(params, "approval_required")
      }

      case Ncm.launch_execution(scope(conn), attrs, devices) do
        {:ok, exec, targets} ->
          conn
          |> put_status(:accepted)
          |> json(%{
            "data" => %{
              "execution" => Presenters.execution_json(exec),
              "targets" => Enum.map(targets, &Presenters.target_json/1)
            }
          })

        error ->
          handle_error(conn, error)
      end
    else
      {:error, reason} ->
        handle_error(conn, {:error, reason})
    end
  end

  def approve_execution(conn, %{"id" => id}),
    do: respond(conn, Ncm.approve_execution(scope(conn), id), &Presenters.execution_json/1)

  def pause_execution(conn, %{"id" => id}),
    do: respond(conn, Ncm.pause_execution(scope(conn), id), &Presenters.execution_json/1)

  def resume_execution(conn, %{"id" => id}),
    do: respond(conn, Ncm.resume_execution(scope(conn), id), &Presenters.execution_json/1)

  def cancel_execution(conn, %{"id" => id}),
    do: respond(conn, Ncm.cancel_execution(scope(conn), id), &Presenters.execution_json/1)

  def restore(conn, %{"revision_id" => rev_id, "device_uid" => device_uid}) do
    case Ncm.restore_revision(scope(conn), rev_id, device_uid) do
      {:ok, exec, targets} ->
        conn
        |> put_status(:accepted)
        |> json(%{
          "data" => %{
            "execution" => Presenters.execution_json(exec),
            "targets" => Enum.map(targets, &Presenters.target_json/1)
          }
        })

      error ->
        handle_error(conn, error)
    end
  end

  def restore(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "revision_id and device_uid are required"})
  end

  def list_compliance_packs(conn, _params) do
    respond(conn, Ncm.list_compliance_packs(scope(conn)), fn packs ->
      Enum.map(packs, fn p ->
        %{
          "id" => p.id,
          "name" => p.name,
          "description" => p.description,
          "vendor_syntaxes" => p.vendor_syntaxes,
          "rules" => p.rules,
          "enabled" => p.enabled,
          "builtin" => p.builtin
        }
      end)
    end)
  end

  def create_compliance_pack(conn, params) do
    attrs = take_atoms(params, ~w(name description vendor_syntaxes rules enabled))

    respond(
      conn,
      Ncm.create_compliance_pack(scope(conn), attrs),
      fn p ->
        %{
          "id" => p.id,
          "name" => p.name,
          "description" => p.description,
          "vendor_syntaxes" => p.vendor_syntaxes,
          "rules" => p.rules,
          "enabled" => p.enabled,
          "builtin" => p.builtin
        }
      end,
      :created
    )
  end

  def list_compliance_results(conn, params) do
    respond(conn, Ncm.list_compliance_results(scope(conn), device_uid: params["device_uid"]), fn rows ->
      Enum.map(rows, fn r ->
        %{
          "id" => r.id,
          "pack_id" => r.pack_id,
          "pack_name" => r.pack_name,
          "device_uid" => r.device_uid,
          "revision_id" => r.revision_id,
          "status" => r.status,
          "passed_count" => r.passed_count,
          "failed_count" => r.failed_count,
          "findings" => r.findings,
          "evaluated_at" => r.evaluated_at
        }
      end)
    end)
  end

  defp respond(conn, result, formatter, status \\ :ok)

  defp respond(conn, {:ok, value}, formatter, status) do
    conn |> put_status(status) |> json(%{"data" => formatter.(value)})
  end

  defp respond(conn, error, _formatter, _status), do: handle_error(conn, error)

  defp handle_error(conn, {:error, :forbidden}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
  end

  defp handle_error(conn, {:error, %Ash.Error.Forbidden{}}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
  end

  defp handle_error(conn, {:error, :stanza_not_found}) do
    conn |> put_status(:not_found) |> json(%{"error" => "stanza_not_found"})
  end

  defp handle_error(conn, {:error, :cannot_restore_masked_revision}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      "error" => "cannot_restore_masked_revision",
      "message" => "Cannot restore a revision whose secrets are masked"
    })
  end

  defp handle_error(conn, {:error, reason}) do
    conn |> put_status(:unprocessable_entity) |> json(%{"error" => inspect(reason)})
  end

  defp scope(conn), do: conn.assigns[:current_scope]

  defp parse_limit(val, default \\ 100)
  defp parse_limit(nil, default), do: default

  defp parse_limit(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} when n >= 0 -> min(n, 500)
      _ -> default
    end
  end

  defp parse_limit(val, _default) when is_integer(val) and val >= 0, do: min(val, 500)
  defp parse_limit(_, default), do: default

  defp parse_strict_limit(nil, default), do: {:ok, default}

  defp parse_strict_limit(val, _default) when is_integer(val) and val >= 1 and val <= 500, do: {:ok, val}

  defp parse_strict_limit(val, _default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 1 and n <= 500 -> {:ok, n}
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_strict_limit(_, _default), do: {:error, :invalid_limit}

  defp parse_optional_string(nil, default, _err), do: {:ok, default}
  defp parse_optional_string(val, _default, _err) when is_binary(val), do: {:ok, val}
  defp parse_optional_string(_, _default, err), do: {:error, err}

  defp parse_search_target(nil), do: {:ok, :stanzas}
  defp parse_search_target("stanzas"), do: {:ok, :stanzas}
  defp parse_search_target("revisions"), do: {:ok, :revisions}
  defp parse_search_target(other), do: {:error, {:invalid_search_target, other}}

  defp parse_execution_devices(params) do
    case Map.get(params, "devices") do
      nil -> {:ok, []}
      list when is_list(list) -> {:ok, list}
      _ -> {:error, :invalid_devices}
    end
  end

  defp parse_execution_variables(params) do
    case Map.get(params, "variables") do
      nil -> {:ok, %{}}
      map when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_variables}
    end
  end

  defp parse_optional_int(nil, default, _err), do: {:ok, default}
  defp parse_optional_int(v, _default, _err) when is_integer(v), do: {:ok, v}
  defp parse_optional_int(_, _default, err), do: {:error, err}

  defp parse_optional_bool(true), do: true
  defp parse_optional_bool(false), do: false
  defp parse_optional_bool("true"), do: true
  defp parse_optional_bool("false"), do: false
  defp parse_optional_bool(_), do: nil

  defp take_atoms(params, keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      case Map.fetch(params, key) do
        {:ok, value} -> Map.put(acc, String.to_existing_atom(key), value)
        :error -> acc
      end
    end)
  end
end
