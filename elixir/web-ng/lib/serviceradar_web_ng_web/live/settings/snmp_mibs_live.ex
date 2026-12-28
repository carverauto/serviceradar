defmodule ServiceRadarWebNGWeb.Settings.SnmpMibsLive do
  @moduledoc """
  Operator MIB upload and catalog management page at `/settings/snmp/mibs`.

  Gated on `settings.snmp_mibs.manage`. Calls `ServiceRadar.SNMP.MibLibrary`
  for all uploads, compilations, activations, removals, and rollbacks.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.UIComponents

  alias ServiceRadar.SNMP.MibLibrary
  alias ServiceRadarWebNG.RBAC

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    can_manage? = RBAC.can?(scope, "settings.snmp_mibs.manage")

    {:ok,
     socket
     |> assign(:page_title, "SNMP MIB Uploads")
     |> assign(:can_manage?, can_manage?)
     |> assign(:mib_uploads, [])
     |> assign(:catalog_status, nil)
     |> assign(:error, nil)
     |> assign(:upload_form, to_form(%{"filename" => "", "content" => ""}, as: :upload))}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    if connected?(socket) and socket.assigns.can_manage? do
      {:noreply, refresh_state(socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("upload_mib", %{"upload" => params}, socket) do
    if socket.assigns.can_manage? do
      payload = %{
        "filename" => String.trim(params["filename"] || ""),
        "content" => params["content"] || ""
      }

      case library_module().upload_and_compile(socket.assigns.current_scope, payload) do
        {:ok, upload} ->
          {:noreply,
           socket
           |> put_flash(:info, "Compiled #{upload.filename} (#{upload.oid_count} OIDs).")
           |> assign(:upload_form, to_form(%{"filename" => "", "content" => ""}, as: :upload))
           |> refresh_state()}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:error, format_error(reason))
           |> put_flash(:error, "MIB compile failed: #{format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions.")}
    end
  end

  def handle_event("activate", %{"id" => id}, socket) do
    case library_module().activate_upload(socket.assigns.current_scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Operator MIB layer activated.")
         |> refresh_state()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Activation failed: #{format_error(reason)}")}
    end
  end

  def handle_event("remove", %{"id" => id}, socket) do
    case library_module().remove_upload(socket.assigns.current_scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Upload removed.")
         |> refresh_state()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Remove failed: #{format_error(reason)}")}
    end
  end

  def handle_event("rollback", _params, socket) do
    case library_module().rollback_operator_layer(socket.assigns.current_scope) do
      {:ok, pointer} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rolled back operator layer to #{String.slice(to_string(pointer["sha256"]), 0, 12)}.")
         |> refresh_state()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Rollback failed: #{format_error(reason)}")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div
        id="snmp-mibs-settings-page"
        class="mx-auto flex w-full max-w-6xl flex-col gap-5 px-4 py-6 sm:px-6"
      >
        <header class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-xl font-semibold tracking-tight text-sr-ink">SNMP MIB Uploads</h1>
            <p class="text-sm text-sr-muted">
              Compile operator MIB modules in the isolated compiler process and manage active operator layers.
            </p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.link
              navigate={~p"/diagnostics/mibs"}
              class="inline-flex items-center rounded-sr-control border border-sr-line px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-subtle/40"
            >
              Open MIB Browser
            </.link>
            <.ui_button
              :if={@can_manage?}
              id="snmp-mib-rollback-btn"
              type="button"
              variant="outline"
              size="sm"
              phx-click="rollback"
            >
              Rollback Operator Layer
            </.ui_button>
          </div>
        </header>

        <div :if={not @can_manage?} id="snmp-mibs-forbidden" class={ui_alert_class(variant: "error")}>
          <p>
            You do not have permission to manage SNMP MIBs (<code>settings.snmp_mibs.manage</code>
            required).
          </p>
        </div>

        <div :if={@can_manage?} class="space-y-5">
          <div :if={@error} id="snmp-mibs-error" class={ui_alert_class(variant: "error")}>
            <p>{@error}</p>
          </div>

          <section class="rounded-sr-surface border border-sr-line bg-sr-surface p-5 shadow-sr-surface space-y-4">
            <h2 class="text-sm font-semibold text-sr-ink">Upload MIB Module</h2>
            <.form
              for={@upload_form}
              id="snmp-mib-upload-form"
              phx-submit="upload_mib"
              class="space-y-3"
            >
              <.input
                field={@upload_form[:filename]}
                type="text"
                label="Filename"
                placeholder="SYNTH-EXAMPLE-MIB.mib"
              />
              <.input field={@upload_form[:content]} type="textarea" label="MIB Definition" rows="8" />
              <.ui_button id="snmp-mib-compile-btn" type="submit" variant="primary" size="sm">
                Compile Upload
              </.ui_button>
            </.form>
          </section>

          <section class="rounded-sr-surface border border-sr-line bg-sr-surface p-5 shadow-sr-surface space-y-3">
            <h2 class="text-sm font-semibold text-sr-ink">Uploaded Modules</h2>
            <p :if={@mib_uploads == []} id="snmp-mib-uploads-empty" class="text-sm text-sr-muted">
              No operator MIB uploads recorded yet.
            </p>
            <div
              :if={@mib_uploads != []}
              class="overflow-x-auto rounded-sr-control border border-sr-line"
            >
              <table
                id="snmp-mib-uploads-table"
                class="min-w-full divide-y divide-sr-line text-left text-sm"
              >
                <thead class="bg-sr-subtle/40 text-xs font-medium uppercase tracking-wide text-sr-muted">
                  <tr>
                    <th class="px-3 py-2">File</th>
                    <th class="px-3 py-2">Status</th>
                    <th class="px-3 py-2">Modules</th>
                    <th class="px-3 py-2">OIDs</th>
                    <th class="px-3 py-2">SHA-256</th>
                    <th class="px-3 py-2">Actions</th>
                  </tr>
                </thead>
                <tbody class="divide-y divide-sr-line">
                  <tr :for={upload <- @mib_uploads} id={"mib-upload-#{upload.id}"}>
                    <td class="px-3 py-2 font-mono text-xs text-sr-ink">{upload.filename}</td>
                    <td class="px-3 py-2">
                      <.ui_badge variant={status_variant(upload.status)}>{upload.status}</.ui_badge>
                    </td>
                    <td class="px-3 py-2 font-mono text-xs">{upload.module_count}</td>
                    <td class="px-3 py-2 font-mono text-xs">{upload.oid_count}</td>
                    <td class="px-3 py-2 font-mono text-xs text-sr-muted">
                      {if(upload.catalog_sha256,
                        do: String.slice(upload.catalog_sha256, 0, 12),
                        else: "—"
                      )}
                    </td>
                    <td class="px-3 py-2">
                      <div class="flex items-center gap-2">
                        <.ui_button
                          :if={upload.status in ["compiled", "superseded"]}
                          type="button"
                          size="xs"
                          variant="primary"
                          phx-click="activate"
                          phx-value-id={upload.id}
                        >
                          Activate
                        </.ui_button>
                        <.ui_button
                          :if={upload.status != "removed"}
                          type="button"
                          size="xs"
                          variant="outline"
                          phx-click="remove"
                          phx-value-id={upload.id}
                        >
                          Remove
                        </.ui_button>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp refresh_state(socket) do
    scope = socket.assigns.current_scope

    uploads =
      case library_module().list_uploads(scope) do
        {:ok, list} -> list
        _ -> []
      end

    status =
      case library_module().catalog_status(scope) do
        {:ok, s} -> s
        _ -> nil
      end

    socket
    |> assign(:mib_uploads, uploads)
    |> assign(:catalog_status, status)
    |> assign(:error, nil)
  end

  defp status_variant("active"), do: "success"
  defp status_variant("compiled"), do: "info"
  defp status_variant("failed"), do: "error"
  defp status_variant(_), do: "outline"

  defp library_module do
    Application.get_env(:serviceradar_web_ng, :snmp_mib_library_module, MibLibrary)
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
