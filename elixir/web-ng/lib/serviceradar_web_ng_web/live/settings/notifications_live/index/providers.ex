defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Providers do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Notifications.Declarative.Definition
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderVersions

  require Ash.Query

  def toggle_provider(socket, id, action, message) do
    scope = socket.assigns.current_scope

    with provider when not is_nil(provider) <- Reads.fetch_provider(scope, id),
         {:ok, _updated} <-
           provider |> Ash.Changeset.for_update(action, %{}, scope: scope) |> Ash.update() do
      {:noreply,
       socket
       |> put_flash(:info, message)
       |> assign(:confirmation, nil)
       |> Loading.do_load_tab("providers")}
    else
      nil ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, "Provider unavailable.")}

      {:error, reason} ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, Form.error_message(reason))}
    end
  end

  def channels_for_provider(scope, provider_id) do
    scope
    |> Data.list_channels()
    |> Enum.filter(&(to_string(&1.provider_id) == to_string(provider_id)))
  end

  # Every upload and version event resolves its provider the same way: the row is
  # read with the viewer's scope, and a tier that carries no uploadable document
  # is refused by name rather than producing an Ash error the operator cannot
  # act on. `:native` is resolved from a compile-time allowlist and `:wasm_plugin`
  # ships as a signed package, so neither is authorable here.
  def with_declarative_provider(socket, id, fun) do
    case Reads.fetch_provider(socket.assigns.current_scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "That provider is not available.")}

      %{provider_type: :declarative} = provider ->
        fun.(provider)

      provider ->
        {:noreply, put_flash(socket, :error, not_declarative_message(provider))}
    end
  end

  defp not_declarative_message(provider) do
    "#{provider.display_name} is a #{Presentation.provider_type_label(provider.provider_type)} " <>
      "provider, so it carries no uploaded definition. Only a declarative provider is authored " <>
      "by uploading a document."
  end

  def upload_form(socket, params) do
    socket.assigns.provider_upload
    |> ProviderUpload.merge(params)
    |> ProviderUpload.validate()
  end

  # A blank document has no validation errors to show, so pressing save on one
  # would otherwise do nothing and say nothing.
  def nothing_to_save(%{errors: [], error: nil} = form) do
    Map.put(form, :error, "Paste a YAML or JSON definition document first.")
  end

  def nothing_to_save(form), do: form

  def save_definition(socket, form, definition) do
    scope = socket.assigns.current_scope

    case provider_for_key(scope, definition.key) do
      nil ->
        create_definition(socket, form, definition)

      %{provider_type: :declarative} = provider ->
        update_definition(socket, form, definition, provider)

      provider ->
        {:noreply, assign(socket, :provider_upload, Map.put(form, :error, key_taken(provider)))}
    end
  end

  defp key_taken(provider) do
    "The key #{provider.provider_key} already belongs to a " <>
      "#{Presentation.provider_type_label(provider.provider_type)} provider. Choose another key: " <>
      "an uploaded document never replaces a provider from another tier."
  end

  defp create_definition(socket, form, definition) do
    definition
    |> ProviderUpload.create_changeset(socket.assigns.current_scope)
    |> Ash.create()
    |> case do
      {:ok, provider} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "#{provider.display_name} saved as version #{provider.definition_version}. It starts as a draft; activate it to bind channels to it."
         )
         |> assign(:provider_upload, nil)
         |> Loading.do_load_tab("providers")}

      {:error, reason} ->
        {:noreply, assign(socket, :provider_upload, Map.put(form, :error, Form.error_message(reason)))}
    end
  end

  defp update_definition(socket, form, definition, provider) do
    provider
    |> ProviderUpload.replace_changeset(definition, socket.assigns.current_scope)
    |> Ash.update()
    |> case do
      {:ok, updated} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "#{updated.display_name} saved as version #{updated.definition_version}. Deliveries already recorded keep naming the version that rendered them."
         )
         |> assign(:provider_upload, nil)
         |> refresh_version_panel(updated)
         |> Loading.do_load_tab("providers")}

      {:error, reason} ->
        {:noreply, assign(socket, :provider_upload, Map.put(form, :error, Form.error_message(reason)))}
    end
  end

  def roll_back(socket, provider, number) do
    scope = socket.assigns.current_scope
    entries = version_entries(scope, provider)

    with entry when not is_nil(entry) <- entries |> ProviderVersions.supersedable() |> ProviderVersions.find(number),
         {:ok, definition} <- Definition.parse(entry.definition),
         {:ok, updated} <-
           provider |> ProviderUpload.replace_changeset(definition, scope) |> Ash.update() do
      {:noreply,
       socket
       |> put_flash(
         :info,
         "Rolled back to version #{entry.number}, saved as version #{updated.definition_version}."
       )
       |> assign(:confirmation, nil)
       |> refresh_version_panel(updated)
       |> Loading.do_load_tab("providers")}
    else
      nil ->
        {:noreply,
         socket
         |> assign(:confirmation, nil)
         |> put_flash(:error, "That provider version is not available.")}

      # `Declarative.Definition` answers with a list of path/message maps. A
      # stored document that no longer validates means the validator got stricter
      # since it was uploaded, and re-applying it would store a document the
      # engine cannot run.
      {:error, [%{path: _path, message: _message} | _rest] = errors} ->
        {:noreply,
         socket
         |> assign(:confirmation, nil)
         |> put_flash(
           :error,
           "Version #{number} is no longer a valid definition: #{Definition.describe_errors(errors)}"
         )}

      {:error, reason} ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, Form.error_message(reason))}
    end
  end

  def rollback_confirmation(provider, entry, channels) do
    %{
      title: "Roll back to version #{entry.number}?",
      message:
        "Version #{entry.number} of #{provider.display_name} is re-uploaded as version " <>
          "#{ProviderUpload.next_version(provider.definition_version)}. Nothing already delivered " <>
          "changes: every recorded delivery keeps naming the version that rendered it. These " <>
          "channels start rendering from the restored document:",
      event: "rollback_provider",
      confirm_label: "Roll back",
      id: to_string(provider.id),
      version: to_string(entry.number),
      items: Enum.map(channels, & &1.name)
    }
  end

  def version_panel(socket, provider) do
    scope = socket.assigns.current_scope

    %{
      provider: provider,
      entries: version_entries(scope, provider),
      channels: channels_for_provider(scope, provider.id)
    }
  end

  defp version_entries(scope, provider) do
    scope
    |> Data.list_provider_versions(provider.id)
    |> ProviderVersions.history(provider.definition_version)
  end

  # The panel is only refreshed when it is open on the provider that changed, so
  # a save from the upload editor does not open a panel nobody asked for.
  defp refresh_version_panel(socket, provider) do
    case socket.assigns.provider_versions do
      %{provider: %{id: open_id}} ->
        if to_string(open_id) == to_string(provider.id) do
          assign(socket, :provider_versions, version_panel(socket, provider))
        else
          socket
        end

      _other ->
        socket
    end
  end

  defp provider_for_key(scope, key) do
    NotificationProvider
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(provider_key == ^key)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> Reads.first_or_nil()
  end
end
