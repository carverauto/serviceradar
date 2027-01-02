defmodule ServiceRadarWebNGWeb.NcmLive.Events do
  @moduledoc """
  Event handler logic and async tab loading for `NcmLive.Index`, delegating all
  authorization and mutations through `ServiceRadarWebNG.Ncm`.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3, stream: 4]

  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.NcmLive.Forms
  alias ServiceRadarWebNGWeb.NcmLive.GnmiEvents
  alias ServiceRadarWebNGWeb.NcmLive.ProfileEvents

  def load_tab_async(socket, tab) do
    scope = socket.assigns.current_scope
    device_uid = socket.assigns.device_uid
    revision_filters = Map.get(socket.assigns, :revision_filters) || Forms.default_revision_filters()

    socket
    |> assign(:loading, true)
    |> maybe_load_effective_credential()
    |> start_async({:ncm_load, tab}, fn ->
      case tab do
        "backups" ->
          revs = Ncm.list_revisions(scope, revision_query_opts(device_uid, revision_filters))

          caps =
            if is_binary(device_uid) and device_uid != "", do: Ncm.get_capabilities(scope, device_uid), else: {:ok, nil}

          {revs, caps}

        "compare" ->
          Ncm.list_revisions(scope, device_uid: device_uid)

        "changes" ->
          Ncm.list_captures(scope, device_uid: device_uid)

        "scripts" ->
          Ncm.list_scripts(scope)

        "diagnostics" ->
          Ncm.list_diagnostics(scope)

        "executions" ->
          Ncm.list_executions(scope)

        "compliance" ->
          {Ncm.list_compliance_packs(scope), Ncm.list_compliance_results(scope, device_uid: device_uid)}

        "profiles" ->
          Ncm.list_profiles(scope)

        _ ->
          {:ok, []}
      end
    end)
  end

  def apply_loaded(socket, "backups", {{:ok, rows}, {:ok, caps}}),
    do: socket |> assign(:revisions, rows) |> assign(:gnmi_capabilities, caps)

  def apply_loaded(socket, "backups", {{:ok, rows}, _}), do: assign(socket, :revisions, rows)
  def apply_loaded(socket, "backups", {{:error, reason}, _}), do: assign(socket, :error, inspect(reason))
  def apply_loaded(socket, "backups", {:ok, rows}), do: assign(socket, :revisions, rows)
  def apply_loaded(socket, "compare", {:ok, rows}), do: assign(socket, :revisions, rows)
  def apply_loaded(socket, "changes", {:ok, rows}), do: assign(socket, :captures, rows)

  def apply_loaded(socket, "scripts", {:ok, rows}) do
    socket
    |> assign(:script_options, Enum.map(rows, &{&1.name, &1.id}))
    |> stream(:scripts, rows, reset: true)
  end

  def apply_loaded(socket, "diagnostics", {:ok, rows}) do
    socket
    |> assign(:diagnostic_options, Enum.map(rows, &{&1.name, &1.id}))
    |> stream(:diagnostics, rows, reset: true)
  end

  def apply_loaded(socket, "executions", {:ok, rows}), do: assign(socket, :executions, rows)

  def apply_loaded(socket, "compliance", {{:ok, packs}, {:ok, results}}) do
    socket
    |> stream(:compliance_packs, packs, reset: true)
    |> assign(:compliance_results, results)
  end

  def apply_loaded(socket, "compliance", {{:error, reason}, _}), do: assign(socket, :error, inspect(reason))

  def apply_loaded(socket, "compliance", {_, {:error, reason}}), do: assign(socket, :error, inspect(reason))

  def apply_loaded(socket, "profiles", {:ok, rows}), do: assign(socket, :profiles, rows)

  def apply_loaded(socket, _tab, {:error, reason}), do: assign(socket, :error, inspect(reason))
  def apply_loaded(socket, _tab, _), do: socket

  def handle_search(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      q = params["q"] || ""
      target = if params["target"] == "revisions", do: :revisions, else: :stanzas

      case Ncm.search_configs(scope, q, target: target, device_uid: socket.assigns.device_uid) do
        {:ok, rows} ->
          {:noreply,
           socket
           |> assign(:search_form, to_form(params, as: :search))
           |> assign(:search_results, rows)
           |> assign(:error, nil)}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:search_form, to_form(params, as: :search))
           |> assign(:search_results, [])
           |> assign(:error, inspect(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_diff(%{"from" => from_id, "to" => to_id} = params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      opts = [
        mode: socket.assigns[:diff_mode] || "unified",
        stanza_kind: params["stanza_kind"],
        parent_stanza_key: params["parent_stanza_key"],
        stanza_key: params["stanza_key"]
      ]

      case Ncm.diff_revisions(scope, from_id, to_id, opts) do
        {:ok, result} ->
          {:noreply,
           socket
           |> assign(:diff_form, to_form(params, as: :diff))
           |> assign(:diff_result, result)
           |> assign(:error, nil)}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:diff_form, to_form(params, as: :diff))
           |> assign(:diff_result, nil)
           |> assign(:error, format_diff_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_backup_now(device_uid, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      case Ncm.trigger_capture(scope, device_uid, %{}) do
        {:ok, _exec, _targets} ->
          {:noreply,
           socket
           |> put_flash(:info, "Queued Chasm backup for #{device_uid}")
           |> load_tab_async("executions")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Backup failed: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_restore(rev_id, device_uid, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.restore") do
      case Ncm.restore_revision(scope, rev_id, device_uid) do
        {:ok, exec, _targets} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             "Queued literal restore rollout #{String.slice(to_string(exec.id), 0, 8)}"
           )
           |> assign(:active_tab, "executions")
           |> load_tab_async("executions")}

        {:error, :cannot_restore_masked_revision} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Cannot restore a revision whose secrets are masked. Capture an unmasked revision first."
           )}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Restore failed: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  defdelegate handle_toggle_supersede_external_ncm(id, enabled_str, socket), to: ProfileEvents

  def handle_filter_revisions(params, socket) when is_map(params) do
    filters =
      Forms.default_revision_filters()
      |> Map.merge(
        Map.take(params, [
          "transport_used",
          "secrets_masked",
          "external_revision_id",
          "sort_by",
          "sort_dir"
        ])
      )

    {:noreply,
     socket
     |> assign(:revision_filters, filters)
     |> assign(:revision_filter_form, to_form(filters, as: :revision_filters))
     |> load_tab_async("backups")}
  end

  defp revision_query_opts(device_uid, filters) do
    [
      device_uid: device_uid,
      transport_used: Ncm.non_blank(filters["transport_used"]),
      secrets_masked: parse_filter_bool(filters["secrets_masked"]),
      external_revision_id: Ncm.non_blank(filters["external_revision_id"]),
      sort_by: Ncm.non_blank(filters["sort_by"]) || "retrieved_at",
      sort_dir: Ncm.non_blank(filters["sort_dir"]) || "desc"
    ]
  end

  defp parse_filter_bool("true"), do: true
  defp parse_filter_bool("false"), do: false
  defp parse_filter_bool(_), do: nil

  def handle_save_script(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      with {:ok, vars} <- Forms.decode_variables_list(params["variables_json"]),
           {:ok, gnmi_ops} <- Forms.decode_gnmi_ops_from_params(params),
           attrs = %{
             name: params["name"],
             execution_kind: params["execution_kind"] || "cli_chasm",
             cli_template: params["cli_template"] || "",
             gnmi_operations: gnmi_ops,
             vendor_syntaxes: Forms.parse_syntaxes(params["vendor_syntaxes"]),
             variables: vars
           },
           {:ok, _script} <- Ncm.create_script(scope, attrs) do
        {:noreply,
         socket
         |> assign(:gnmi_op_rows, [])
         |> put_flash(:info, "Command script saved")
         |> load_tab_async("scripts")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save script: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_launch_script(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      with {:ok, target_query} <-
             Forms.require_target_query(params["target_query"], socket.assigns.device_uid),
           {:ok, vars} <- Forms.decode_variables_map(params["variables_json"]),
           {:ok, exec, _targets} <-
             Ncm.launch_execution(
               scope,
               %{
                 kind: :script,
                 script_id: params["script_id"],
                 target_query: target_query,
                 vendor_syntax: params["vendor_syntax"],
                 variables: vars,
                 canary_count: Forms.parse_int(params["canary_count"], 1),
                 max_concurrency: Forms.parse_int(params["max_concurrency"], 4)
               },
               []
             ) do
        {:noreply,
         socket
         |> put_flash(:info, "Launched script rollout #{String.slice(to_string(exec.id), 0, 8)}")
         |> assign(:active_tab, "executions")
         |> load_tab_async("executions")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Script launch failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_save_diagnostic(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      gnmi_paths = Forms.decode_gnmi_paths_from_params(params)

      with {:ok, vars} <- Forms.decode_variables_list(params["variables_json"]),
           attrs = %{
             name: params["name"],
             execution_kind: params["execution_kind"] || "cli_chasm",
             cli_template: params["cli_template"] || "",
             gnmi_origin: params["gnmi_origin"] || "openconfig",
             gnmi_paths: gnmi_paths,
             gnmi_data_type: params["gnmi_data_type"] || "CONFIG",
             gnmi_encoding: params["gnmi_encoding"] || "json_ietf",
             vendor_syntaxes: Forms.parse_syntaxes(params["vendor_syntaxes"]),
             variables: vars
           },
           {:ok, _diag} <- Ncm.create_diagnostic(scope, attrs) do
        {:noreply,
         socket
         |> assign(:gnmi_diag_paths, [])
         |> put_flash(:info, "Diagnostic saved")
         |> load_tab_async("diagnostics")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save diagnostic: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_launch_diagnostic(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      with {:ok, target_query} <-
             Forms.require_target_query(params["target_query"], socket.assigns.device_uid),
           {:ok, vars} <- Forms.decode_variables_map(params["variables_json"]),
           {:ok, exec, _targets} <-
             Ncm.launch_execution(
               scope,
               %{
                 kind: :diagnostic,
                 diagnostic_id: params["diagnostic_id"],
                 target_query: target_query,
                 vendor_syntax: params["vendor_syntax"],
                 variables: vars,
                 canary_count: 0,
                 max_concurrency: 4
               },
               []
             ) do
        {:noreply,
         socket
         |> put_flash(:info, "Launched diagnostic #{String.slice(to_string(exec.id), 0, 8)}")
         |> assign(:active_tab, "executions")
         |> load_tab_async("executions")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Diagnostic launch failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  defdelegate handle_preview_script(script_id, params, socket), to: GnmiEvents
  defdelegate handle_preview_diagnostic(diag_id, params, socket), to: GnmiEvents
  defdelegate handle_probe_capabilities(device_uid, socket), to: GnmiEvents
  defdelegate handle_toggle_gnmi_write(device_uid, enabled_str, socket), to: GnmiEvents
  defdelegate handle_select_revision(rev_id, socket), to: GnmiEvents

  def handle_inspect_execution(id, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      case Ncm.get_execution(scope, id) do
        {:ok, %{execution: exec, targets: targets}} ->
          {:noreply,
           socket
           |> assign(:selected_execution, exec)
           |> stream(:selected_execution_targets, targets, reset: true)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, Forms.format_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def maybe_load_effective_credential(
        %{assigns: %{device_uid: uid, current_scope: scope, effective_credential: current}} = socket
      )
      when is_binary(uid) and uid != "" and (is_nil(current) or (is_tuple(current) and elem(current, 0) == :error)) do
    start_async(socket, :ncm_effective_credential, fn ->
      Ncm.effective_credential_for_device(scope, uid)
    end)
  end

  def maybe_load_effective_credential(socket), do: socket

  def reload_effective_credential(socket) do
    socket
    |> assign(:effective_credential, nil)
    |> maybe_load_effective_credential()
  end

  def handle_test_access(device_uid, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      case Ncm.test_device_access(scope, device_uid) do
        {:ok, %{execution: exec}} ->
          {:noreply,
           socket
           |> put_flash(:info, "Queued access test #{String.slice(to_string(exec.id), 0, 8)}")
           |> assign(:active_tab, "executions")
           |> load_tab_async("executions")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Access test failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_save_credential_override(params, socket) do
    scope = socket.assigns.current_scope
    device_uid = socket.assigns.device_uid

    if RBAC.can?(scope, "settings.credentials.manage") and is_binary(device_uid) do
      case Ncm.create_device_credential_override(scope, device_uid, params) do
        {:ok, _rule} ->
          {:noreply,
           socket
           |> assign(:show_override_form, false)
           |> put_flash(:info, "Device-specific credential override saved")
           |> reload_effective_credential()}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save override: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires settings.credentials.manage permission")}
    end
  end

  def run_execution_action(socket, id, message, fun) do
    case fun.(socket.assigns.current_scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, message)
         |> maybe_refresh_selected_execution(id)
         |> load_tab_async("executions")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Forms.format_error(reason))}
    end
  end

  defp maybe_refresh_selected_execution(
         %{assigns: %{selected_execution: %{id: selected_id}, current_scope: scope}} = socket,
         id
       ) do
    if to_string(selected_id) == to_string(id) do
      case Ncm.get_execution(scope, id) do
        {:ok, %{execution: exec, targets: targets}} ->
          socket
          |> assign(:selected_execution, exec)
          |> stream(:selected_execution_targets, targets, reset: true)

        _ ->
          socket
      end
    else
      socket
    end
  end

  defp maybe_refresh_selected_execution(socket, _id), do: socket

  defp format_diff_error(:stanza_not_found), do: "Requested stanza was not found in either revision"
  defp format_diff_error(reason), do: inspect(reason)
end
