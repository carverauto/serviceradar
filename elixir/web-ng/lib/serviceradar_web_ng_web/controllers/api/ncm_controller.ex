defmodule ServiceRadarWebNGWeb.Api.NcmController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for Network Configuration
  Management (`/api/v1/ncm/...`).

  Delegates all authorization, validation, and orchestration to
  `ServiceRadarWebNG.Ncm`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Ncm

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def list_profiles(conn, _params) do
    respond(conn, Ncm.list_profiles(scope(conn)), &Enum.map(&1, fn p -> profile_json(p) end))
  end

  def create_profile(conn, params) do
    attrs =
      take_atoms(
        params,
        ~w(name description enabled target_query vendor_syntax config_kinds schedule_cron transport port addon_agent_id addon_instance timeout_seconds credential_rule_id metadata)
      )

    respond(conn, Ncm.create_profile(scope(conn), attrs), &profile_json/1, :created)
  end

  def update_profile(conn, %{"id" => id} = params) do
    attrs =
      take_atoms(
        params,
        ~w(description enabled target_query vendor_syntax config_kinds schedule_cron transport port addon_agent_id addon_instance timeout_seconds credential_rule_id metadata)
      )

    respond(conn, Ncm.update_profile(scope(conn), id, attrs), &profile_json/1)
  end

  def list_revisions(conn, params) do
    opts = [device_uid: params["device_uid"], limit: parse_limit(params["limit"])]
    respond(conn, Ncm.list_revisions(scope(conn), opts), &Enum.map(&1, fn r -> revision_json(r, false) end))
  end

  def show_revision(conn, %{"id" => id}) do
    respond(conn, Ncm.get_revision(scope(conn), id), &revision_json(&1, true))
  end

  def list_captures(conn, params) do
    opts = [
      device_uid: params["device_uid"],
      changed_only: params["changed"] == "true",
      limit: parse_limit(params["limit"])
    ]

    respond(conn, Ncm.list_captures(scope(conn), opts), &Enum.map(&1, fn c -> capture_json(c) end))
  end

  def list_stanzas(conn, %{"revision_id" => revision_id}) do
    respond(conn, Ncm.list_stanzas(scope(conn), revision_id), &Enum.map(&1, fn s -> stanza_json(s) end))
  end

  def list_stanzas(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "revision_id is required"})
  end

  def diff(conn, %{"from" => from_id, "to" => to_id} = params) do
    opts = [
      context_lines: parse_limit(params["context"], 3),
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
         {:ok, limit} <- parse_strict_limit(params["limit"], 50) do
      opts = [
        target: target,
        stanza_kind: stanza_kind,
        device_uid: device_uid,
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
        |> json(%{"data" => %{"execution" => execution_json(exec), "targets" => Enum.map(targets, &target_json/1)}})

      error ->
        handle_error(conn, error)
    end
  end

  def capture(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{"error" => "device_uid is required"})
  end

  def list_scripts(conn, _params) do
    respond(conn, Ncm.list_scripts(scope(conn)), &Enum.map(&1, fn s -> script_json(s) end))
  end

  def create_script(conn, params) do
    attrs =
      take_atoms(
        params,
        ~w(name description cli_template variables vendor_syntaxes pre_backup post_backup approval_required rollback_on_failure timeout_seconds metadata)
      )

    respond(conn, Ncm.create_script(scope(conn), attrs), &script_json/1, :created)
  end

  def list_diagnostics(conn, _params) do
    respond(conn, Ncm.list_diagnostics(scope(conn)), &Enum.map(&1, fn d -> diagnostic_json(d) end))
  end

  def create_diagnostic(conn, params) do
    attrs = take_atoms(params, ~w(name description cli_template variables vendor_syntaxes timeout_seconds metadata))
    respond(conn, Ncm.create_diagnostic(scope(conn), attrs), &diagnostic_json/1, :created)
  end

  def list_executions(conn, _params) do
    respond(conn, Ncm.list_executions(scope(conn)), &Enum.map(&1, fn e -> execution_json(e) end))
  end

  def show_execution(conn, %{"id" => id}) do
    respond(conn, Ncm.get_execution(scope(conn), id), fn %{execution: e, targets: ts} ->
      %{"execution" => execution_json(e), "targets" => Enum.map(ts, &target_json/1)}
    end)
  end

  def create_execution(conn, params) do
    with {:ok, kind} <- parse_generic_execution_kind(params["kind"]),
         {:ok, devices} <- parse_execution_devices(params),
         {:ok, variables} <- parse_execution_variables(params),
         {:ok, canary_count} <- parse_optional_int(params["canary_count"], 1, :invalid_canary_count),
         {:ok, max_concurrency} <-
           parse_optional_int(params["max_concurrency"], 4, :invalid_max_concurrency) do
      attrs = %{
        kind: kind,
        script_id: params["script_id"],
        diagnostic_id: params["diagnostic_id"],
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
          |> json(%{"data" => %{"execution" => execution_json(exec), "targets" => Enum.map(targets, &target_json/1)}})

        error ->
          handle_error(conn, error)
      end
    else
      {:error, reason} ->
        handle_error(conn, {:error, reason})
    end
  end

  def approve_execution(conn, %{"id" => id}), do: respond(conn, Ncm.approve_execution(scope(conn), id), &execution_json/1)

  def pause_execution(conn, %{"id" => id}), do: respond(conn, Ncm.pause_execution(scope(conn), id), &execution_json/1)

  def resume_execution(conn, %{"id" => id}), do: respond(conn, Ncm.resume_execution(scope(conn), id), &execution_json/1)

  def cancel_execution(conn, %{"id" => id}), do: respond(conn, Ncm.cancel_execution(scope(conn), id), &execution_json/1)

  def restore(conn, %{"revision_id" => rev_id, "device_uid" => device_uid}) do
    case Ncm.restore_revision(scope(conn), rev_id, device_uid) do
      {:ok, exec, targets} ->
        conn
        |> put_status(:accepted)
        |> json(%{"data" => %{"execution" => execution_json(exec), "targets" => Enum.map(targets, &target_json/1)}})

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

  defp parse_generic_execution_kind("script"), do: {:ok, :script}
  defp parse_generic_execution_kind("diagnostic"), do: {:ok, :diagnostic}
  defp parse_generic_execution_kind("backup"), do: {:ok, :backup}
  defp parse_generic_execution_kind("restore"), do: {:error, :use_restore_endpoint}
  defp parse_generic_execution_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp take_atoms(params, keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      case Map.fetch(params, key) do
        {:ok, value} -> Map.put(acc, String.to_existing_atom(key), value)
        :error -> acc
      end
    end)
  end

  defp profile_json(p) do
    %{
      "id" => p.id,
      "name" => p.name,
      "description" => p.description,
      "enabled" => p.enabled,
      "target_query" => p.target_query,
      "vendor_syntax" => p.vendor_syntax,
      "config_kinds" => p.config_kinds,
      "schedule_cron" => p.schedule_cron,
      "transport" => p.transport,
      "port" => p.port,
      "timeout_seconds" => p.timeout_seconds,
      "last_run_at" => p.last_run_at
    }
  end

  defp revision_json(r, include_body?) do
    base = %{
      "id" => r.id,
      "device_uid" => r.device_uid,
      "source" => r.source,
      "config_kind" => r.config_kind,
      "vendor_syntax" => r.vendor_syntax,
      "parser_version" => r.parser_version,
      "content_hash" => r.content_hash,
      "stanza_count" => r.stanza_count,
      "retrieved_at" => r.retrieved_at,
      "last_verified_at" => r.last_verified_at
    }

    if include_body?, do: Map.put(base, "body", r.body), else: base
  end

  defp capture_json(c) do
    %{
      "id" => c.id,
      "device_uid" => c.device_uid,
      "config_kind" => c.config_kind,
      "source" => c.source,
      "revision_id" => c.revision_id,
      "previous_revision_id" => c.previous_revision_id,
      "captured_at" => c.captured_at,
      "changed" => c.changed,
      "lines_added" => c.lines_added,
      "lines_removed" => c.lines_removed,
      "return_id" => c.return_id
    }
  end

  defp stanza_json(s) do
    %{
      "id" => s.id,
      "revision_id" => s.revision_id,
      "device_uid" => s.device_uid,
      "stanza_kind" => s.stanza_kind,
      "stanza_key" => s.stanza_key,
      "parent_stanza_key" => s.parent_stanza_key,
      "ordinal" => s.ordinal,
      "line_start" => s.line_start,
      "line_end" => s.line_end,
      "body_hash" => s.body_hash,
      "body" => s.body,
      "facts" => s.facts
    }
  end

  defp script_json(s) do
    %{
      "id" => s.id,
      "name" => s.name,
      "description" => s.description,
      "cli_template" => s.cli_template,
      "variables" => s.variables,
      "vendor_syntaxes" => s.vendor_syntaxes,
      "pre_backup" => s.pre_backup,
      "post_backup" => s.post_backup,
      "approval_required" => s.approval_required,
      "rollback_on_failure" => s.rollback_on_failure,
      "timeout_seconds" => s.timeout_seconds
    }
  end

  defp diagnostic_json(d) do
    %{
      "id" => d.id,
      "name" => d.name,
      "description" => d.description,
      "cli_template" => d.cli_template,
      "variables" => d.variables,
      "vendor_syntaxes" => d.vendor_syntaxes,
      "timeout_seconds" => d.timeout_seconds
    }
  end

  defp execution_json(e) do
    %{
      "id" => e.id,
      "kind" => e.kind,
      "state" => e.state,
      "script_id" => e.script_id,
      "diagnostic_id" => e.diagnostic_id,
      "restore_revision_id" => e.restore_revision_id,
      "target_query" => e.target_query,
      "vendor_syntax" => e.vendor_syntax,
      "canary_count" => e.canary_count,
      "max_concurrency" => e.max_concurrency,
      "rollback_on_failure" => e.rollback_on_failure,
      "started_at" => e.started_at,
      "completed_at" => e.completed_at,
      "error_summary" => e.error_summary,
      "inserted_at" => e.inserted_at
    }
  end

  defp target_json(t) do
    %{
      "id" => t.id,
      "execution_id" => t.execution_id,
      "device_uid" => t.device_uid,
      "host" => t.host,
      "vendor_syntax" => t.vendor_syntax,
      "is_canary" => t.is_canary,
      "state" => t.state,
      "return_id" => t.return_id,
      "attempt_count" => t.attempt_count,
      "pre_revision_id" => t.pre_revision_id,
      "post_revision_id" => t.post_revision_id,
      "output_body" => t.output_body,
      "redacted_trace" => t.redacted_trace,
      "last_error" => t.last_error,
      "started_at" => t.started_at,
      "completed_at" => t.completed_at
    }
  end
end
