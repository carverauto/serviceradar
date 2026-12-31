defmodule ServiceRadarWebNGWeb.Settings.AuthUserLive.Show do
  @moduledoc """
  Admin user detail page.

  This is intentionally separate from the Accounts table so admins can inspect
  and edit an account without cramming everything into one row.
  """

  use ServiceRadarWebNGWeb, :live_view

  use Permit.Phoenix.LiveView,
    authorization_module: ServiceRadarWebNGWeb.Authorization,
    resource_module: ServiceRadar.Identity.User

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserAuthEvent
  alias ServiceRadarWebNG.AdminApi
  alias ServiceRadarWebNG.Auth.TokenRevocation

  @event_page_limit 50

  @impl true
  defdelegate render(assigns), to: ServiceRadarWebNGWeb.Settings.AuthUserLive.Show.View

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    scope = socket.assigns.current_scope

    if ServiceRadarWebNG.RBAC.can?(scope, "settings.auth.manage") do
      socket =
        socket
        |> assign(:page_title, "Account")
        |> assign(:user, nil)
        |> assign(:role_profiles, [])
        |> assign(:editing, false)
        |> assign(:form, to_form(%{}, as: :user))
        |> assign(:show_password_modal, false)
        |> assign(:password_form, to_form(%{"password" => ""}, as: :password))
        |> assign(:events_page, nil)
        |> assign(:events, [])
        |> assign(:role_mapping_event, nil)

      if connected?(socket) do
        initial =
          [
            role_profiles: fn ->
              case AdminApi.list_role_profiles(scope) do
                {:ok, profiles} -> profiles
                {:error, _} -> []
              end
            end,
            user_result: fn -> AdminApi.get_user(scope, id) end
          ]
          |> Task.async_stream(
            fn {key, fun} -> {key, fun.()} end,
            max_concurrency: 2,
            ordered: true,
            timeout: :infinity
          )
          |> Map.new(fn {:ok, pair} -> pair end)

        role_profiles = initial.role_profiles

        case initial.user_result do
          {:ok, user} ->
            details =
              [
                events_result: fn -> load_events(scope, user.id, nil, nil) end,
                role_mapping_event: fn -> load_role_mapping_event(scope, user.id) end
              ]
              |> Task.async_stream(
                fn {key, fun} -> {key, fun.()} end,
                max_concurrency: 2,
                ordered: true,
                timeout: :infinity
              )
              |> Map.new(fn {:ok, pair} -> pair end)

            {events, events_page} = details.events_result

            {:ok,
             socket
             |> assign(:role_profiles, role_profiles)
             |> assign(:user, user)
             |> assign(:form, to_form(default_form(user, role_profiles), as: :user))
             |> assign(:events, events)
             |> assign(:events_page, events_page)
             |> assign(:role_mapping_event, details.role_mapping_event)}

          {:error, error} ->
            {:ok,
             socket
             |> put_flash(:error, user_load_error_message(error))
             |> push_navigate(to: ~p"/settings/auth/users")}
        end
      else
        {:ok, socket}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, "You don't have permission to access Settings.")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_event("toggle_edit", _params, socket) do
    editing = not socket.assigns.editing
    user = socket.assigns.user

    socket =
      socket
      |> assign(:editing, editing)
      |> assign(:form, to_form(default_form(user, socket.assigns.role_profiles), as: :user))

    {:noreply, socket}
  end

  def handle_event("validate", %{"user" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params, as: :user))}
  end

  def handle_event("save", %{"user" => params}, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user

    display_name = Map.get(params, "display_name")
    role_profile_id = normalize_profile_id(Map.get(params, "role_profile_id"))

    attrs =
      %{display_name: display_name}
      |> maybe_put(:role_profile_id, role_profile_id)
      |> derive_role_from_profile(role_profile_id, socket.assigns.role_profiles)

    case AdminApi.update_user(scope, user.id, attrs) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> put_flash(:info, "Account updated")
         |> assign(:user, updated)
         |> assign(:editing, false)
         |> assign(:form, to_form(default_form(updated, socket.assigns.role_profiles), as: :user))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, format_ash_error(error))}
    end
  end

  def handle_event("events_next", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user
    page = socket.assigns.events_page

    after_token = if page, do: Map.get(page, :after)
    {events, page} = load_events(scope, user.id, after_token, nil)

    {:noreply, socket |> assign(:events, events) |> assign(:events_page, page)}
  end

  def handle_event("events_prev", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user
    page = socket.assigns.events_page

    before_token = if page, do: Map.get(page, :before)
    {events, page} = load_events(scope, user.id, nil, before_token)

    {:noreply, socket |> assign(:events, events) |> assign(:events_page, page)}
  end

  def handle_event("deactivate", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user

    case AdminApi.deactivate_user(scope, user.id) do
      {:ok, updated} ->
        {:noreply, socket |> put_flash(:info, "User deactivated") |> assign(:user, updated)}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, format_ash_error(error))}
    end
  end

  def handle_event("reactivate", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user

    case AdminApi.reactivate_user(scope, user.id) do
      {:ok, updated} ->
        {:noreply, socket |> put_flash(:info, "User reactivated") |> assign(:user, updated)}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, format_ash_error(error))}
    end
  end

  def handle_event("toggle_local_login", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user

    if ServiceRadarWebNG.RBAC.can?(scope, "settings.auth.manage") do
      enabled = user.local_login_enabled != true

      case AdminApi.set_user_local_login(scope, user.id, enabled) do
        {:ok, updated} ->
          message =
            if enabled,
              do: "Local password login enabled",
              else: "Local password login disabled (SSO-only)"

          {:noreply,
           socket
           |> put_flash(:info, message)
           |> assign(:user, updated)}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, format_ash_error(error))}
      end
    else
      {:noreply, put_flash(socket, :error, "You don't have permission to manage authentication.")}
    end
  end

  def handle_event("open_password_modal", _params, socket) do
    if ServiceRadarWebNG.RBAC.can?(socket.assigns.current_scope, "settings.auth.manage") do
      {:noreply,
       socket
       |> assign(:show_password_modal, true)
       |> assign(:password_form, to_form(%{"password" => ""}, as: :password))}
    else
      {:noreply, put_flash(socket, :error, "You don't have permission to manage authentication.")}
    end
  end

  def handle_event("close_password_modal", _params, socket) do
    {:noreply, assign(socket, :show_password_modal, false)}
  end

  def handle_event("set_password", %{"password" => params}, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.user
    password = to_string(params["password"] || "")

    cond do
      not ServiceRadarWebNG.RBAC.can?(scope, "settings.auth.manage") ->
        {:noreply, put_flash(socket, :error, "You don't have permission to manage authentication.")}

      String.length(password) < 12 ->
        {:noreply, put_flash(socket, :error, "Password must be at least 12 characters")}

      true ->
        result =
          with {:ok, record} <- Ash.get(User, user.id, scope: scope),
               {:ok, _updated} <-
                 record
                 |> Ash.Changeset.for_update(:admin_set_password, %{password: password}, scope: scope)
                 |> Ash.update(scope: scope) do
            TokenRevocation.end_user_sessions(record.id, :password_reset)
          end

        case result do
          :ok ->
            {:noreply,
             socket
             |> put_flash(:info, "Password updated. This user is signed out.")
             |> assign(:show_password_modal, false)}

          {:error, error} ->
            {:noreply, put_flash(socket, :error, format_ash_error(error))}
        end
    end
  end

  @impl true
  def event_mapping do
    Map.merge(Permit.Phoenix.LiveView.default_event_mapping(), %{
      "toggle_edit" => :update,
      "validate" => :read,
      "save" => :update,
      "deactivate" => :update,
      "reactivate" => :update,
      "events_next" => :read,
      "events_prev" => :read,
      "open_password_modal" => :update,
      "close_password_modal" => :read,
      "set_password" => :update,
      "toggle_local_login" => :update
    })
  end

  @impl true
  def skip_preload do
    # Permit.Phoenix.LiveView uses Permit.Ecto preloading by default for singular actions like :show.
    # This app uses Ash resources (not Ecto schemas) and loads the record in mount/3 via AdminApi,
    # so we must skip preloading to avoid a false :not_found and a 404.
    [:index, :show, :edit, :read, :create, :update, :delete]
  end

  @impl true
  def handle_unauthorized(_action, socket) do
    socket =
      socket
      |> put_flash(:error, "Admin access required")
      |> push_navigate(to: ~p"/settings/profile")

    {:halt, socket}
  end

  defp default_form(user, role_profiles) do
    %{
      "display_name" => user.display_name || "",
      "role_profile_id" => effective_profile_id(user, role_profiles) || ""
    }
  end

  defp effective_profile_id(user, profiles) do
    profile_id = Map.get(user, :role_profile_id)

    if is_binary(profile_id) and profile_id != "" do
      profile_id
    else
      role = Map.get(user, :role, :viewer)
      system_name = to_string(role)

      case Enum.find(profiles, &(&1.system_name == system_name)) do
        nil -> nil
        profile -> profile.id
      end
    end
  end

  defp normalize_profile_id(nil), do: nil
  defp normalize_profile_id(""), do: nil
  defp normalize_profile_id(value), do: value

  defp maybe_put(attrs, _key, nil), do: attrs
  defp maybe_put(attrs, _key, ""), do: attrs
  defp maybe_put(attrs, key, value), do: Map.put(attrs, key, value)

  defp derive_role_from_profile(attrs, nil, _profiles), do: attrs

  defp derive_role_from_profile(attrs, role_profile_id, profiles) when is_binary(role_profile_id) do
    role =
      case Enum.find(profiles, &(&1.id == role_profile_id)) do
        %{system: true, system_name: "admin"} -> :admin
        %{system: true, system_name: "operator"} -> :operator
        %{system: true, system_name: "helpdesk"} -> :helpdesk
        %{system: true, system_name: "viewer"} -> :viewer
        _ -> :viewer
      end

    Map.put(attrs, :role, role)
  end

  # What the identity provider last granted this user, and which mappings did it.
  # The events feed shows that a role_mapping event happened but not what was in
  # it, which is the half that answers "why does this user have this access".
  defp load_role_mapping_event(scope, user_id) do
    case UserAuthEvent.latest_of_type(user_id, "role_mapping", scope: scope) do
      {:ok, [event | _]} -> event
      _ -> nil
    end
  end

  defp load_events(scope, user_id, after_token, before_token) do
    query = Ash.Query.for_read(UserAuthEvent, :for_user, %{user_id: user_id}, scope: scope)

    page_opts =
      [limit: @event_page_limit]
      |> maybe_put_page(:after, after_token)
      |> maybe_put_page(:before, before_token)

    case Ash.read(query, scope: scope, page: page_opts) do
      {:ok, %Ash.Page.Keyset{} = page} -> {page.results, page}
      {:ok, results} when is_list(results) -> {results, nil}
      {:error, _} -> {[], nil}
    end
  end

  defp maybe_put_page(opts, _key, nil), do: opts
  defp maybe_put_page(opts, _key, ""), do: opts
  defp maybe_put_page(opts, key, value), do: Keyword.put(opts, key, value)

  defp format_ash_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{message: message} -> message
      _ -> "Validation error"
    end)
  end

  defp format_ash_error({:http_error, status, body}) do
    message =
      case body do
        %{"error" => error} -> error
        %{"message" => error} -> error
        _ -> "Request failed"
      end

    "HTTP #{status}: #{message}"
  end

  defp format_ash_error(_), do: "Unexpected error"

  defp user_load_error_message({:http_error, 404, _}), do: "User not found"
  defp user_load_error_message({:http_error, 403, _}), do: "Not authorized"

  defp user_load_error_message({:http_error, status, _}) when is_integer(status),
    do: "Failed to load user (HTTP #{status})"

  defp user_load_error_message(_), do: "Failed to load user"
end
