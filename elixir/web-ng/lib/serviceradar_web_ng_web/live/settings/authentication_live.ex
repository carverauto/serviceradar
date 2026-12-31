defmodule ServiceRadarWebNGWeb.Settings.AuthenticationLive do
  @moduledoc """
  LiveView for configuring authentication settings.

  Allows administrators to configure:
  - Authentication mode (Password Only, Direct SSO, Gateway Proxy)
  - OIDC provider settings
  - Gateway/Proxy JWT settings
  - Claim mappings
  - How long mobile sign-ins last
  """
  use ServiceRadarWebNGWeb, :live_view

  use Permit.Phoenix.LiveView,
    authorization_module: ServiceRadarWebNGWeb.Authorization,
    resource_module: ServiceRadar.Identity.AuthSettings

  import ServiceRadarWebNGWeb.Settings.AuthenticationLive.Panels, only: [sso_enabled?: 2]

  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Settings.AuthenticationLive.MobileSessions

  require Logger

  @modes [
    {"Password Only", :password_only, "Users authenticate with email and password."},
    {"Direct SSO (OIDC)", :active_sso, "Users are redirected to an OpenID Connect identity provider."},
    {"Gateway Proxy", :passive_proxy, "Authentication is handled by an API gateway."}
  ]

  @pkce_modes [
    {"Auto (recommended)", :auto,
     "Send S256 when the identity provider advertises it, or when discovery omits PKCE methods."},
    {"Required", :required, "Always send S256. Login fails if discovery lists PKCE methods without S256."},
    {"Disabled", :disabled, "Never send PKCE. Use only if the provider rejects code_verifier on token exchange."}
  ]

  @impl true
  defdelegate render(assigns), to: ServiceRadarWebNGWeb.Settings.AuthenticationLive.View

  @impl true
  def event_mapping do
    Map.merge(Permit.Phoenix.LiveView.default_event_mapping(), %{
      "save" => :update,
      "validate" => :read,
      "reset" => :update,
      "apply_idp_preset" => :read,
      "test_oidc" => :update
    })
  end

  @impl true
  def skip_preload do
    [:index, :read, :create, :update, :delete]
  end

  @impl true
  def handle_unauthorized(_action, socket) do
    socket =
      socket
      |> put_flash(:error, "You don't have permission to access Settings.")
      |> push_navigate(to: ~p"/dashboard")

    {:halt, socket}
  end

  # Form-assign overrides applied when an IdP preset button is clicked. These only
  # prefill scopes + claim mappings (and trigger the discovery-URL hint); they never
  # auto-submit the form.
  defp idp_preset_overrides("entra") do
    %{
      "oidc_scopes" => "openid email profile",
      "claim_mappings" => %{"email" => "preferred_username", "name" => "name", "sub" => "oid"}
    }
  end

  defp idp_preset_overrides("authentik") do
    %{
      "oidc_scopes" => "openid email profile offline_access",
      "claim_mappings" => %{"email" => "email", "name" => "name", "sub" => "sub"}
    }
  end

  # "generic" (and any unknown preset) restores the stock OIDC defaults.
  defp idp_preset_overrides(_generic) do
    %{
      "oidc_scopes" => "openid profile email",
      "claim_mappings" => %{"email" => "email", "name" => "name", "sub" => "sub"}
    }
  end

  # Entra has a distinct email mapping; other persisted mappings remain generic
  # because Authentik shares the generic email mapping.
  defp infer_idp_preset(settings) when is_map(settings) do
    mappings = Map.get(settings, :claim_mappings) || %{}

    if Map.get(mappings, "email") == "preferred_username", do: "entra", else: "generic"
  end

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if ServiceRadarWebNG.RBAC.can?(scope, "settings.auth.manage") do
      socket =
        socket
        |> assign(:loading, true)
        |> assign(:modes, @modes)
        |> assign(:pkce_modes, @pkce_modes)
        |> assign(:idp_preset, "generic")
        |> assign(:form, nil)

      # Load settings asynchronously
      send(self(), :load_settings)

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "You don't have permission to access Settings.")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_info(:load_settings, socket) do
    user = socket.assigns.current_scope.user

    settings = load_or_create_settings(user)
    form_data = settings_to_form_data(settings)

    {:noreply,
     socket
     |> assign(:loading, false)
     |> assign(:settings, settings)
     |> assign(:idp_preset, infer_idp_preset(settings))
     |> assign(:form, to_form(form_data, as: :settings))}
  end

  @impl true
  def handle_event("validate", %{"settings" => params}, socket) do
    form_data = merge_form_params(socket.assigns.form.source, params)
    {:noreply, assign(socket, :form, to_form(form_data, as: :settings))}
  end

  def handle_event("save", %{"settings" => params}, socket) do
    user = socket.assigns.current_scope.user
    settings = socket.assigns.settings

    # Build the update params
    update_params = build_update_params(params)

    # Validate configuration if SSO is being enabled
    case validate_before_enable(params, update_params) do
      :ok ->
        case update_settings(settings, update_params, user) do
          {:ok, updated_settings} ->
            # Invalidate the config cache
            ConfigCache.invalidate()

            {:noreply,
             socket
             |> assign(:settings, updated_settings)
             |> assign(:form, to_form(settings_to_form_data(updated_settings), as: :settings))
             |> put_flash(:info, "Authentication settings saved successfully.")}

          {:error, error} ->
            Logger.error("Failed to save auth settings: #{inspect(error)}")
            form_data = merge_form_params(socket.assigns.form.source, params)
            errors = MobileSessions.form_errors(error)

            {:noreply,
             socket
             |> assign(:form, to_form(form_data, as: :settings, errors: errors))
             |> put_flash(:error, "Failed to save settings. Please check your configuration.")}
        end

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("reset", _params, socket) do
    settings = socket.assigns.settings
    form_data = settings_to_form_data(settings)

    {:noreply,
     socket
     |> assign(:form, to_form(form_data, as: :settings))
     |> assign(:idp_preset, infer_idp_preset(settings))
     |> put_flash(:info, "Form reset to saved values.")}
  end

  def handle_event("apply_idp_preset", %{"preset" => preset}, socket) do
    form_data = Map.merge(socket.assigns.form.source, idp_preset_overrides(preset))

    {:noreply,
     socket
     |> assign(:form, to_form(form_data, as: :settings))
     |> assign(:idp_preset, preset)}
  end

  def handle_event("test_oidc", _params, socket) do
    discovery_url = socket.assigns.form.source["oidc_discovery_url"]

    if discovery_url && discovery_url != "" do
      case test_oidc_discovery(discovery_url) do
        {:ok, endpoints} ->
          {:noreply, put_flash(socket, :info, "OIDC configuration valid. Found endpoints: #{Enum.join(endpoints, ", ")}")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "OIDC configuration test failed: #{reason}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Please enter a discovery URL first.")}
    end
  end

  # Validate the OIDC configuration before enabling direct SSO
  defp validate_before_enable(params, %{is_enabled: true, mode: :active_sso}), do: validate_oidc_config(params)
  defp validate_before_enable(_params, _update_params), do: :ok

  defp validate_oidc_config(params) do
    discovery_url = params["oidc_discovery_url"]
    client_id = params["oidc_client_id"]

    cond do
      is_nil(discovery_url) or discovery_url == "" ->
        {:error, "OIDC Discovery URL is required to enable SSO."}

      is_nil(client_id) or client_id == "" ->
        {:error, "OIDC Client ID is required to enable SSO."}

      true ->
        # Validate the discovery URL is accessible
        case test_oidc_discovery(discovery_url) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            {:error, "OIDC configuration validation failed: #{reason}. Please verify your settings and try again."}
        end
    end
  end

  defp test_oidc_discovery(url) do
    case Palisade.OutboundFetch.get(url) do
      {:ok, response} ->
        case response do
          %{status: 200, body: body} when is_map(body) ->
            # Check for required OIDC endpoints
            required = ["authorization_endpoint", "token_endpoint", "issuer"]
            found = Enum.filter(required, &Map.has_key?(body, &1))

            if length(found) == length(required) do
              {:ok, found}
            else
              missing = required -- found
              {:error, "Missing required endpoints: #{Enum.join(missing, ", ")}"}
            end

          %{status: 200, body: body} when is_binary(body) ->
            # Try to parse as JSON
            case Jason.decode(body) do
              {:ok, parsed} ->
                test_oidc_discovery_body(parsed)

              {:error, _} ->
                {:error, "Response is not valid JSON"}
            end

          %{status: status} ->
            {:error, "HTTP #{status} response"}
        end

      {:error, :disallowed_scheme} ->
        {:error, "URL must use HTTPS"}

      {:error, :disallowed_host} ->
        {:error, "URL host is not allowed"}

      {:error, :invalid_url} ->
        {:error, "URL is invalid"}

      {:error, %{reason: reason}} ->
        {:error, "Connection failed: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end

  defp test_oidc_discovery_body(body) when is_map(body) do
    required = ["authorization_endpoint", "token_endpoint", "issuer"]
    found = Enum.filter(required, &Map.has_key?(body, &1))

    if length(found) == length(required) do
      {:ok, found}
    else
      missing = required -- found
      {:error, "Missing required endpoints: #{Enum.join(missing, ", ")}"}
    end
  end

  defp load_or_create_settings(user) do
    case AuthSettings.get_settings(actor: user) do
      {:ok, settings} ->
        settings

      {:error, _} ->
        # Create default settings
        case AuthSettings.create(%{mode: :password_only}, actor: user) do
          {:ok, settings} -> settings
          {:error, _} -> %{mode: :password_only, is_enabled: false}
        end
    end
  end

  defp settings_to_form_data(settings) when is_map(settings) do
    mode = Map.get(settings, :mode, :password_only)

    settings
    |> MobileSessions.form_data()
    |> Map.merge(%{
      "is_enabled" => sso_enabled?(Map.get(settings, :is_enabled, false), mode),
      "sso_auto_provision" => Map.get(settings, :sso_auto_provision, false),
      "mode" => mode,
      # OIDC settings
      "oidc_discovery_url" => Map.get(settings, :oidc_discovery_url),
      "oidc_client_id" => Map.get(settings, :oidc_client_id),
      "oidc_client_secret" => "",
      "oidc_scopes" => Map.get(settings, :oidc_scopes, "openid profile email"),
      "oidc_pkce_mode" => Map.get(settings, :oidc_pkce_mode, :auto),
      # JWT/Proxy settings
      "jwt_header_name" => Map.get(settings, :jwt_header_name, "Authorization"),
      "jwt_jwks_url" => Map.get(settings, :jwt_jwks_url),
      "jwt_public_key_pem" => Map.get(settings, :jwt_public_key_pem),
      "jwt_issuer" => Map.get(settings, :jwt_issuer),
      "jwt_audience" => Map.get(settings, :jwt_audience),
      "claim_mappings" => Map.get(settings, :claim_mappings, %{"email" => "email", "name" => "name", "sub" => "sub"})
    })
  end

  defp merge_form_params(existing, new_params) do
    form_data = Map.merge(existing, new_params)

    form_data
    |> Map.put(
      "is_enabled",
      sso_enabled?(
        Map.get(new_params, "is_enabled", Map.get(existing, "is_enabled", false)),
        Map.get(form_data, "mode")
      )
    )
    |> Map.put(
      "sso_auto_provision",
      new_params["sso_auto_provision"] == "true" || new_params["sso_auto_provision"] == true
    )
  end

  defp build_update_params(params) do
    mode = String.to_existing_atom(params["mode"] || "password_only")

    base = %{
      is_enabled: sso_enabled?(params["is_enabled"], mode),
      sso_auto_provision: params["sso_auto_provision"] == "true",
      mode: mode
    }

    # Direct SSO is OIDC, the only supported identity provider protocol.
    base = if mode == :active_sso, do: Map.put(base, :provider_type, :oidc), else: base

    # OIDC settings
    base =
      base
      |> maybe_put(:oidc_discovery_url, params["oidc_discovery_url"])
      |> maybe_put(:oidc_client_id, params["oidc_client_id"])
      |> maybe_put(:oidc_scopes, params["oidc_scopes"])
      |> maybe_put_pkce_mode(params["oidc_pkce_mode"])

    # Only update secret if provided
    base =
      if params["oidc_client_secret"] && params["oidc_client_secret"] != "" do
        Map.put(base, :oidc_client_secret, params["oidc_client_secret"])
      else
        base
      end

    # JWT/Proxy settings
    base =
      base
      |> maybe_put(:jwt_header_name, params["jwt_header_name"])
      |> maybe_put(:jwt_jwks_url, params["jwt_jwks_url"])
      |> maybe_put(:jwt_public_key_pem, params["jwt_public_key_pem"])
      |> maybe_put(:jwt_issuer, params["jwt_issuer"])
      |> maybe_put(:jwt_audience, params["jwt_audience"])

    # Claim mappings
    claim_mappings = %{
      "email" => params["claim_email"] || "email",
      "name" => params["claim_name"] || "name",
      "sub" => params["claim_sub"] || "sub"
    }

    base
    |> Map.put(:claim_mappings, claim_mappings)
    |> Map.merge(MobileSessions.update_params(params))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_pkce_mode(map, mode) when mode in ["auto", "required", "disabled"] do
    Map.put(map, :oidc_pkce_mode, String.to_existing_atom(mode))
  end

  defp maybe_put_pkce_mode(map, mode) when mode in [:auto, :required, :disabled] do
    Map.put(map, :oidc_pkce_mode, mode)
  end

  defp maybe_put_pkce_mode(map, _mode), do: map

  defp update_settings(settings, params, user) when is_struct(settings) do
    AuthSettings.update(settings, params, actor: user)
  end

  defp update_settings(_settings, params, user) do
    # Settings is a map (not loaded from DB), create new
    AuthSettings.create(params, actor: user)
  end
end
