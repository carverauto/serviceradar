defmodule ServiceRadarWebNGWeb.Api.NotificationProviderController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification providers, declarative uploads,
  definition version history, and append-only rollbacks.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Palisade.OutboundURLPolicy
  alias ServiceRadar.Notifications.Declarative.Definition
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderVersions

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @provider_limit 200

  @statuses %{
    "draft" => :draft,
    "active" => :active,
    "disabled" => :disabled
  }

  @provider_types %{
    "native" => :native,
    "declarative" => :declarative,
    "wasm_plugin" => :wasm_plugin,
    "stream" => :stream
  }

  def index(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_view()),
         {:ok, status} <-
           NotificationsSupport.parse_optional_enum(params["status"], @statuses, "status"),
         {:ok, provider_type} <-
           NotificationsSupport.parse_optional_enum(
             params["provider_type"],
             @provider_types,
             "provider_type"
           ),
         {:ok, providers} <- list_providers(scope, status, provider_type) do
      json(conn, %{data: Enum.map(providers, &NotificationsSupport.provider_to_json/1)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_view()),
         {:ok, provider} <- NotificationsSupport.fetch_by_id(NotificationProvider, id, scope) do
      conn
      |> ConfigurationRequest.put_etag(provider)
      |> json(%{data: NotificationsSupport.provider_to_json(provider)})
    end
  end

  def enable(conn, %{"id" => id}), do: set_state(conn, id, :activate)
  def disable(conn, %{"id" => id}), do: set_state(conn, id, :disable)

  def upload(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.providers_manage()),
         {:ok, dry_run} <-
           NotificationsSupport.parse_optional_boolean(params["dry_run"], "dry_run"),
         {:ok, document} <- extract_document(params),
         {:ok, definition} <- parse_definition(document),
         :ok <- validate_literal_url(definition),
         {:ok, preview} <- render_preview(definition) do
      if dry_run == true do
        json(conn, %{
          data: %{
            definition: Definition.to_map(definition),
            preview: serialize_preview(preview)
          },
          meta: %{dry_run: true}
        })
      else
        persist_definition(conn, scope, definition, preview)
      end
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :validation_errors, errors} ->
        NotificationsSupport.unprocessable(
          conn,
          "invalid_definition",
          Definition.describe_errors(errors),
          %{errors: errors}
        )

      {:error, :preview_failed, message} ->
        NotificationsSupport.unprocessable(conn, "preview_failed", message)

      other ->
        other
    end
  end

  def versions(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.providers_manage()),
         {:ok, provider} <- fetch_declarative_provider(id, scope),
         {:ok, channels} <- channels_for_provider(scope, provider.id) do
      entries =
        scope
        |> Data.list_provider_versions(provider.id)
        |> ProviderVersions.history(provider.definition_version)

      json(conn, %{
        data: %{
          provider: NotificationsSupport.provider_to_json(provider),
          versions: Enum.map(entries, &serialize_version_entry/1),
          channels: Enum.map(channels, &%{id: &1.id, name: &1.name, enabled: &1.enabled})
        }
      })
    else
      {:error, :not_declarative, message} ->
        NotificationsSupport.unprocessable(conn, "not_declarative", message)

      other ->
        other
    end
  end

  def rollback(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.providers_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, version_number} <- parse_version(params["version"]),
         {:ok, provider} <- fetch_declarative_provider(id, scope),
         {:ok, entry} <- find_version_entry(scope, provider, version_number),
         {:ok, definition} <- parse_definition(entry.definition),
         attrs = ProviderUpload.update_attrs(definition, provider.definition_version),
         {:ok, updated} <-
           provider
           |> Ash.Changeset.for_update(:update, attrs, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result() do
      conn
      |> ConfigurationRequest.put_etag(updated)
      |> json(%{
        data: NotificationsSupport.provider_to_json(updated),
        meta: %{rolled_back_from: entry.number}
      })
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :not_declarative, message} ->
        NotificationsSupport.unprocessable(conn, "not_declarative", message)

      {:error, :version_not_found} ->
        {:error, :not_found}

      {:error, :validation_errors, errors} ->
        NotificationsSupport.unprocessable(
          conn,
          "invalid_definition",
          Definition.describe_errors(errors),
          %{errors: errors}
        )

      other ->
        other
    end
  end

  # --- queries & mutations ---------------------------------------------------

  defp list_providers(scope, status, provider_type) do
    NotificationProvider
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> maybe_filter_status(status)
    |> maybe_filter_type(provider_type)
    |> Ash.Query.sort(display_name: :asc)
    |> Ash.Query.limit(@provider_limit)
    |> Ash.read(scope: scope)
  end

  defp maybe_filter_status(query, nil), do: query
  defp maybe_filter_status(query, status), do: Ash.Query.filter(query, status == ^status)

  defp maybe_filter_type(query, nil), do: query
  defp maybe_filter_type(query, type), do: Ash.Query.filter(query, provider_type == ^type)

  defp set_state(conn, id, action) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.providers_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, provider} <- NotificationsSupport.fetch_by_id(NotificationProvider, id, scope),
         {:ok, updated} <-
           provider
           |> Ash.Changeset.for_update(action, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result() do
      conn
      |> ConfigurationRequest.put_etag(updated)
      |> json(%{data: NotificationsSupport.provider_to_json(updated)})
    end
  end

  defp fetch_declarative_provider(id, scope) do
    with {:ok, provider} <- NotificationsSupport.fetch_by_id(NotificationProvider, id, scope) do
      if provider.provider_type == :declarative do
        {:ok, provider}
      else
        {:error, :not_declarative,
         "#{provider.display_name} is a #{Presentation.provider_type_label(provider.provider_type)} provider, so it carries no uploaded definition"}
      end
    end
  end

  defp channels_for_provider(scope, provider_id) do
    NotificationChannel
    |> Ash.Query.for_read(:by_provider, %{provider_id: provider_id}, scope: scope)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, channels} -> {:ok, channels}
      {:error, %Ash.Error.Forbidden{}} -> {:ok, []}
      {:error, error} -> {:error, error}
    end
  end

  defp find_version_entry(scope, provider, version_number) do
    entries =
      scope
      |> Data.list_provider_versions(provider.id)
      |> ProviderVersions.history(provider.definition_version)

    case ProviderVersions.find(entries, version_number) do
      nil -> {:error, :version_not_found}
      entry -> {:ok, entry}
    end
  end

  # --- upload parsing & persistence ------------------------------------------

  defp extract_document(%{"document" => document}) when is_binary(document) do
    cond do
      String.trim(document) == "" ->
        {:error, :invalid_request, "document must not be blank"}

      byte_size(document) > ProviderUpload.max_document_bytes() ->
        {:error, :invalid_request, "document exceeds the #{ProviderUpload.max_document_bytes()} byte limit"}

      true ->
        {:ok, document}
    end
  end

  defp extract_document(%{"document" => document}) when is_map(document) and not is_struct(document) do
    {:ok, document}
  end

  defp extract_document(_params) do
    {:error, :invalid_request, "document is required (YAML/JSON string or JSON object)"}
  end

  defp parse_definition(document) do
    case Definition.parse(document) do
      {:ok, definition} -> {:ok, definition}
      {:error, errors} -> {:error, :validation_errors, errors}
    end
  end

  defp validate_literal_url(%Definition{request: %{url: url}}) when is_binary(url) do
    trimmed = String.trim(url)

    case Regex.run(~r{^([a-zA-Z][a-zA-Z0-9+.-]*)://([^/?#]+)(.*)$}, trimmed) do
      [_full, scheme, authority, _rest] ->
        if String.contains?(authority, "{{") do
          if String.downcase(scheme) == "https",
            do: :ok,
            else:
              {:error, :validation_errors,
               [%{path: "request.url", message: "refused by outbound URL policy (disallowed_scheme)"}]}
        else
          probe = "#{scheme}://#{authority}/" <> if(String.contains?(trimmed, "{{"), do: "placeholder", else: "")
          target = if String.contains?(trimmed, "{{"), do: probe, else: trimmed

          case OutboundURLPolicy.validate_https_public_url(target) do
            {:ok, _uri} ->
              :ok

            {:error, :dns_resolution_failed} ->
              :ok

            {:error, reason} ->
              {:error, :validation_errors,
               [%{path: "request.url", message: "refused by outbound URL policy (#{reason})"}]}
          end
        end

      nil ->
        if String.starts_with?(trimmed, "{{") do
          :ok
        else
          {:error, :validation_errors, [%{path: "request.url", message: "refused by outbound URL policy (invalid_url)"}]}
        end
    end
  end

  defp render_preview(definition) do
    case ProviderUpload.preview(definition) do
      {:ok, preview} -> {:ok, preview}
      {:error, message} -> {:error, :preview_failed, message}
    end
  end

  defp persist_definition(conn, scope, definition, preview) do
    case provider_for_key(scope, definition.key) do
      {:ok, nil} ->
        create_declarative_provider(conn, scope, definition, preview)

      {:ok, %{provider_type: :declarative} = existing} ->
        update_declarative_provider(conn, scope, existing, definition, preview)

      {:ok, other_tier} ->
        NotificationsSupport.unprocessable(
          conn,
          "provider_key_conflict",
          "The key #{other_tier.provider_key} already belongs to a " <>
            "#{Presentation.provider_type_label(other_tier.provider_type)} provider"
        )

      {:error, error} ->
        {:error, error}
    end
  end

  defp create_declarative_provider(conn, scope, definition, preview) do
    attrs = ProviderUpload.create_attrs(definition)

    NotificationProvider
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create(scope: scope)
    |> case do
      {:ok, provider} ->
        conn
        |> put_status(:created)
        |> ConfigurationRequest.put_etag(provider)
        |> json(%{
          data: NotificationsSupport.provider_to_json(provider),
          meta: %{preview: serialize_preview(preview)}
        })

      {:error, error} ->
        {:error, error}
    end
  end

  defp update_declarative_provider(conn, scope, existing, definition, preview) do
    attrs = ProviderUpload.update_attrs(definition, existing.definition_version)

    existing
    |> Ash.Changeset.for_update(:update, attrs, scope: scope)
    |> Ash.update(scope: scope)
    |> case do
      {:ok, updated} ->
        conn
        |> ConfigurationRequest.put_etag(updated)
        |> json(%{
          data: NotificationsSupport.provider_to_json(updated),
          meta: %{preview: serialize_preview(preview)}
        })

      {:error, error} ->
        {:error, error}
    end
  end

  defp provider_for_key(scope, key) do
    NotificationProvider
    |> Ash.Query.for_read(:by_provider_key, %{provider_key: key}, scope: scope)
    |> Ash.read_one(scope: scope)
  end

  defp parse_version(raw) do
    case NotificationsSupport.parse_optional_integer(raw, "version") do
      {:ok, value} when is_integer(value) and value > 0 -> {:ok, value}
      {:ok, _other} -> {:error, :invalid_request, "version must be a positive integer"}
      {:error, :invalid_request, msg} -> {:error, :invalid_request, msg}
    end
  end

  defp serialize_preview(preview) do
    %{
      method: preview.method,
      url: preview.url,
      headers: Map.new(preview.headers),
      body_format: preview.body_format,
      body: preview.body,
      fields: preview.fields,
      success: preview.success,
      retryable: preview.retryable,
      unresolved: preview.unresolved
    }
  end

  defp serialize_version_entry(entry) do
    %{
      version: entry.number,
      definition: entry.definition,
      recorded_at: NotificationsSupport.format_datetime(entry.recorded_at),
      action: entry.action,
      current: entry.current?
    }
  end
end
