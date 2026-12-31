defmodule ServiceRadarWebNGWeb.UserLive.Settings do
  @moduledoc """
  LiveView for user account settings.

  Uses AshPhoenix.Form for form handling with the User Ash resource.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.TimeZone
  alias ServiceRadarWebNG.Accounts
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Auth.ClaimDiagnostics

  # Viewing the profile must not require sudo mode. Sensitive submits
  # re-check sudo: the password POST in UserSessionController.update_password/2
  # and the email change via Accounts.sudo_mode?/2 in handle_event/3 below.
  @password_manage_permission Constants.password_manage_permission()

  @impl true
  defdelegate render(assigns), to: ServiceRadarWebNGWeb.UserLive.Settings.View

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    socket =
      case Accounts.update_user_email(socket.assigns.current_scope.user, token) do
        {:ok, _user} ->
          put_flash(socket, :info, "Email changed successfully.")

        {:error, _} ->
          put_flash(socket, :error, "Email change link is invalid or it has expired.")
      end

    {:ok, push_navigate(socket, to: ~p"/settings/profile")}
  end

  def mount(_params, session, socket) do
    scope = socket.assigns.current_scope
    user = scope.user
    idp_managed_identity = User.idp_managed_identity?(user)
    can_change_password = not idp_managed_identity and RBAC.can?(scope, @password_manage_permission)
    email_ash_form = if !idp_managed_identity, do: build_email_form(user, scope)
    password_ash_form = if can_change_password, do: build_password_form(user, scope)
    timezone_ash_form = build_timezone_form(user, scope)
    {timezone_catalog, timezone_catalog_warning} = timezone_catalog(socket, user)

    socket =
      socket
      |> assign(:idp_managed_identity, idp_managed_identity)
      |> assign(:can_change_password, can_change_password)
      |> assign(:current_email, user.email)
      |> assign(:email_ash_form, email_ash_form)
      |> assign(:password_ash_form, password_ash_form)
      |> assign(:timezone_ash_form, timezone_ash_form)
      |> assign(:email_form, if(email_ash_form, do: to_form(email_ash_form)))
      |> assign(:password_form, if(password_ash_form, do: to_form(password_ash_form)))
      |> assign(:timezone_form, to_form(timezone_ash_form))
      |> assign(:timezone_catalog, timezone_catalog)
      |> assign(:timezone_catalog_warning, timezone_catalog_warning)
      |> assign(:timezone_preview_at, DateTime.utc_now())
      |> assign_homepage(user)
      |> assign_sso_diagnosis(scope)
      |> assign(:trigger_submit, false)
      |> assign(:sudo_at, mount_sudo_at(session))

    {:ok, socket}
  end

  # Dashboard options need a database read, so they load only once the socket
  # is connected; the disconnected render shows the current choice alone.
  defp assign_homepage(socket, user) do
    current = Homepage.encode_choice(ServiceRadar.Identity.Homepage.stored(user.homepage))

    dashboards =
      if connected?(socket), do: Homepage.dashboard_choices(socket.assigns.current_scope), else: []

    options = [{"Inherit (group or deployment default)", ""}] ++ Homepage.page_choices() ++ dashboards

    options =
      if current == "" or List.keymember?(options, current, 1),
        do: options,
        else: options ++ [{"Unavailable dashboard (skipped at sign-in)", current}]

    socket
    |> assign(:homepage_options, options)
    |> assign(:homepage_form, to_form(%{"choice" => current}, as: "homepage"))
  end

  # The claims come from this session; the mappings they resolve against and the
  # names of what they grant are database reads, so those load once connected. The
  # system actor reads them because a viewer may not read authorization settings,
  # which would otherwise show every SSO user "no mapping matched".
  defp assign_sso_diagnosis(socket, scope) do
    claims = scope.identity_claims || %{}
    sso_session? = Map.get(claims, "service_radar_auth_method") == "oidc"

    {diagnosis, labels} =
      if sso_session? and connected?(socket) do
        actor = SystemActor.system(:profile_access_panel)
        diagnosis = ClaimDiagnostics.diagnose(claims, actor: actor)
        {diagnosis, grant_labels(diagnosis, actor)}
      else
        {nil, %{profiles: %{}, groups: %{}}}
      end

    socket
    |> assign(:sso_session?, sso_session?)
    |> assign(:sso_diagnosis, diagnosis)
    |> assign(:sso_grant_labels, labels)
  end

  defp grant_labels(%{resolution: %{matched: []}}, _actor), do: %{profiles: %{}, groups: %{}}

  defp grant_labels(_diagnosis, actor) do
    %{profiles: names_by_id(RoleProfile, actor), groups: names_by_id(UserGroup, actor)}
  end

  defp names_by_id(resource, actor) do
    case Ash.read(resource, actor: actor) do
      {:ok, records} -> Map.new(records, &{to_string(&1.id), &1.name})
      {:error, _reason} -> %{}
    end
  end

  defp mount_sudo_at(session) do
    case session["sudo_authenticated_at"] do
      at when is_integer(at) -> DateTime.from_unix!(at)
      _ -> nil
    end
  end

  defp build_email_form(user, scope) do
    AshPhoenix.Form.for_update(user, :update_email,
      domain: ServiceRadar.Identity,
      as: "user",
      scope: scope
    )
  end

  # Build AshPhoenix.Form for password change
  defp build_password_form(user, scope) do
    AshPhoenix.Form.for_update(user, :change_password,
      domain: ServiceRadar.Identity,
      as: "user",
      scope: scope
    )
  end

  defp build_timezone_form(user, scope) do
    AshPhoenix.Form.for_update(user, :update_timezone_preference,
      domain: ServiceRadar.Identity,
      as: "timezone_preference",
      scope: scope
    )
  end

  defp timezone_catalog(socket, user) do
    extras = [user.timezone]

    if connected?(socket) do
      case TimeZone.profile_timezones() do
        {:ok, zones} ->
          {TimeZone.profile_picker_zones(zones, extras), nil}

        {:error, :catalog_unavailable} ->
          {TimeZone.profile_picker_zones([], extras), "Timezone choices are temporarily unavailable."}
      end
    else
      {TimeZone.profile_picker_zones([], extras), nil}
    end
  end

  @impl true
  def handle_event("validate_email", _params, %{assigns: %{idp_managed_identity: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("validate_email", %{"user" => user_params}, socket) do
    ash_form = AshPhoenix.Form.validate(socket.assigns.email_ash_form, user_params)

    {:noreply,
     socket
     |> assign(:email_ash_form, ash_form)
     |> assign(:email_form, to_form(ash_form))}
  end

  def handle_event("update_email", _params, %{assigns: %{idp_managed_identity: true}} = socket) do
    {:noreply,
     socket
     |> put_flash(:error, "Email for this account is managed by your identity provider.")
     |> push_navigate(to: ~p"/settings/profile")}
  end

  def handle_event("update_email", %{"user" => user_params}, socket) do
    user = socket.assigns.current_scope.user

    if Accounts.sudo_mode?(user, socket.assigns.sudo_at) do
      ash_form = AshPhoenix.Form.validate(socket.assigns.email_ash_form, user_params)

      case AshPhoenix.Form.submit(ash_form, params: user_params) do
        {:ok, _updated_user} ->
          # Email verification could use Guardian tokens in the future
          info = "Email updated successfully."
          {:noreply, put_flash(socket, :info, info)}

        {:error, ash_form} ->
          {:noreply,
           socket
           |> assign(:email_ash_form, ash_form)
           |> assign(:email_form, to_form(ash_form))}
      end
    else
      {:noreply,
       socket
       |> put_flash(:error, "Sudo mode required. Please re-authenticate.")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  def handle_event("update_timezone", %{"timezone_preference" => params}, socket) do
    ash_form = AshPhoenix.Form.validate(socket.assigns.timezone_ash_form, params)

    case AshPhoenix.Form.submit(ash_form, params: params) do
      {:ok, updated_user} ->
        updated_scope = %{socket.assigns.current_scope | user: updated_user}
        timezone_ash_form = build_timezone_form(updated_user, updated_scope)

        {:noreply,
         socket
         |> assign(:current_scope, updated_scope)
         |> assign(:timezone_ash_form, timezone_ash_form)
         |> assign(:timezone_form, to_form(timezone_ash_form))
         |> put_flash(:info, "Timezone updated successfully.")}

      {:error, timezone_ash_form} ->
        {:noreply,
         socket
         |> assign(:timezone_ash_form, timezone_ash_form)
         |> assign(:timezone_form, to_form(timezone_ash_form))}
    end
  end

  def handle_event("update_homepage", %{"homepage" => %{"choice" => choice}}, socket) do
    scope = socket.assigns.current_scope

    with {:ok, homepage} <- Homepage.decode_choice(choice),
         {:ok, updated_user} <- Homepage.set_user_homepage(scope, homepage) do
      {:noreply,
       socket
       |> assign(:current_scope, %{scope | user: updated_user})
       |> assign_homepage(updated_user)
       |> put_flash(:info, "Homepage updated successfully.")}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Homepage was not saved: #{homepage_error(reason)}")}
    end
  end

  def handle_event("validate_password", _params, %{assigns: %{can_change_password: false}} = socket) do
    {:noreply, socket}
  end

  def handle_event("validate_password", %{"user" => user_params}, socket) do
    ash_form = AshPhoenix.Form.validate(socket.assigns.password_ash_form, user_params)

    {:noreply,
     socket
     |> assign(:password_ash_form, ash_form)
     |> assign(:password_form, to_form(ash_form))}
  end

  def handle_event("update_password", _params, %{assigns: %{can_change_password: false}} = socket) do
    {:noreply,
     socket
     |> put_flash(:error, "You are not allowed to change the password for this account.")
     |> push_navigate(to: ~p"/settings/profile")}
  end

  def handle_event("update_password", %{"user" => user_params}, socket) do
    user = socket.assigns.current_scope.user

    if Accounts.sudo_mode?(user, socket.assigns.sudo_at) do
      ash_form = AshPhoenix.Form.validate(socket.assigns.password_ash_form, user_params)

      # Important: do not submit the Ash action here.
      # The browser POSTs to UserSessionController, which performs the password
      # change and then revokes sessions/tokens.
      if ash_form.valid? do
        {:noreply,
         socket
         |> assign(:password_ash_form, ash_form)
         |> assign(:password_form, to_form(ash_form))
         |> assign(:trigger_submit, true)}
      else
        {:noreply,
         socket
         |> assign(:password_ash_form, ash_form)
         |> assign(:password_form, to_form(ash_form))
         |> assign(:trigger_submit, false)}
      end
    else
      {:noreply,
       socket
       |> put_flash(:error, "Sudo mode required. Please re-authenticate.")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  defp homepage_error(message) when is_binary(message), do: "homepage " <> message
  defp homepage_error(%{errors: [_ | _] = errors}), do: Enum.map_join(errors, "; ", &Exception.message/1)
  defp homepage_error(reason), do: inspect(reason)
end
