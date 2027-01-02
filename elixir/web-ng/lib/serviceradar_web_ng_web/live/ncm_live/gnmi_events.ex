defmodule ServiceRadarWebNGWeb.NcmLive.GnmiEvents do
  @moduledoc """
  gNMI capability probe, write-eligibility toggle, dry-run preview, and
  revision inspection handlers for `NcmLive.Events`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3, stream: 4]

  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.NcmLive.Forms

  def handle_preview_script(script_id, params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      raw_vars =
        params["variables_json"] ||
          socket.assigns[:preview_variables_json] ||
          get_in(socket.assigns.launch_script_form.params || %{}, ["variables_json"]) || "{}"

      with {:ok, vars} <- Forms.decode_variables_map(raw_vars),
           {:ok, preview} <- Ncm.preview_script(scope, script_id, vars) do
        {:noreply, assign(socket, :script_preview, preview)}
      else
        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:script_preview, nil)
           |> put_flash(:error, "Preview failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, socket |> assign(:script_preview, nil) |> put_flash(:error, "Not authorized")}
    end
  end

  def handle_preview_diagnostic(diag_id, params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      raw_vars =
        params["variables_json"] ||
          socket.assigns[:preview_variables_json] ||
          get_in(socket.assigns.launch_diagnostic_form.params || %{}, ["variables_json"]) || "{}"

      with {:ok, vars} <- Forms.decode_variables_map(raw_vars),
           {:ok, preview} <- Ncm.preview_diagnostic(scope, diag_id, vars) do
        {:noreply, assign(socket, :diagnostic_preview, preview)}
      else
        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:diagnostic_preview, nil)
           |> put_flash(:error, "Preview failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, socket |> assign(:diagnostic_preview, nil) |> put_flash(:error, "Not authorized")}
    end
  end

  def handle_probe_capabilities(device_uid, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      case Ncm.probe_capabilities(scope, %{"device_uid" => device_uid}) do
        {:ok, report} ->
          socket = assign(socket, :gnmi_capabilities, report)

          cond do
            report["supported"] == true and is_nil(report["error_code"]) ->
              {:noreply, put_flash(socket, :info, "Probed gNMI capabilities for #{device_uid}")}

            report["probe_status"] == "queued" ->
              {:noreply, put_flash(socket, :info, "Queued gNMI capabilities probe for #{device_uid}")}

            true ->
              err = report["error_detail"] || report["error_code"] || "device did not report gNMI support"
              {:noreply, put_flash(socket, :error, "Capability probe unsuccessful: #{err}")}
          end

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Capability probe failed: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_toggle_gnmi_write(device_uid, enabled_str, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.restore") do
      enabled? = enabled_str in [true, "true"]

      case Ncm.set_capabilities_write_enabled(scope, %{"device_uid" => device_uid, "write_enabled" => enabled?}) do
        {:ok, caps} ->
          msg = if enabled?, do: "Enabled gNMI writes for #{device_uid}", else: "Disabled gNMI writes for #{device_uid}"
          {:noreply, socket |> assign(:gnmi_capabilities, caps) |> put_flash(:info, msg)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to update gNMI write eligibility: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  def handle_select_revision(rev_id, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      with {:ok, rev} <- Ncm.get_revision(scope, rev_id),
           {:ok, stanzas} <- Ncm.list_stanzas(scope, rev_id) do
        caps =
          case Ncm.get_capabilities(scope, rev.device_uid) do
            {:ok, c} -> c
            _ -> socket.assigns[:gnmi_capabilities]
          end

        {:noreply,
         socket
         |> assign(:selected_revision, rev)
         |> assign(:gnmi_capabilities, caps)
         |> stream(:stanzas, stanzas, reset: true)}
      else
        _ -> {:noreply, put_flash(socket, :error, "Unable to load revision")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end
end
