defmodule ServiceRadarWebNGWeb.Api.NotificationSilenceController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification silences and maintenance windows.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Notifications.NotificationSilence
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @silence_limit 200

  @states %{
    "scheduled" => :scheduled,
    "active" => :active,
    "expired" => :expired,
    "cancelled" => :cancelled
  }

  def index(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, state} <-
           NotificationsSupport.parse_optional_enum(params["state"], @states, "state"),
         {:ok, silences} <- list_silences(scope, state) do
      summary = Data.suppression_summary(scope, DateTime.shift(DateTime.utc_now(), week: -1))

      json(conn, %{
        data: Enum.map(silences, &NotificationsSupport.silence_to_json/1),
        meta: %{
          suppression: %{
            counts: Map.new(summary.counts, fn {reason, count} -> {to_string(reason), count} end),
            silences: summary.silences,
            sampled: summary.sampled,
            saturated: summary.saturated?
          }
        }
      })
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, silence} <- NotificationsSupport.fetch_by_id(NotificationSilence, id, scope) do
      conn
      |> ConfigurationRequest.put_etag(silence)
      |> json(%{data: NotificationsSupport.silence_to_json(silence)})
    end
  end

  def create(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.silences_manage()),
         {:ok, attrs} <- build_create_attrs(params, scope),
         {:ok, silence} <-
           NotificationSilence
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create(scope: scope) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(silence)
      |> json(%{data: NotificationsSupport.silence_to_json(silence)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.silences_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, silence} <- NotificationsSupport.fetch_by_id(NotificationSilence, id, scope),
         {:ok, attrs} <- build_update_attrs(params),
         {:ok, updated} <-
           silence
           |> Ash.Changeset.for_update(:update, attrs, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result() do
      conn
      |> ConfigurationRequest.put_etag(updated)
      |> json(%{data: NotificationsSupport.silence_to_json(updated)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def cancel(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.silences_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, silence} <- NotificationsSupport.fetch_by_id(NotificationSilence, id, scope),
         {:ok, cancelled} <-
           silence
           |> Ash.Changeset.for_update(:cancel, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result() do
      conn
      |> ConfigurationRequest.put_etag(cancelled)
      |> json(%{data: NotificationsSupport.silence_to_json(cancelled)})
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.silences_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, silence} <- NotificationsSupport.fetch_by_id(NotificationSilence, id, scope),
         :ok <- destroy_silence(silence, scope, mutation_opts) do
      send_resp(conn, :no_content, "")
    end
  end

  defp list_silences(scope, state) do
    NotificationSilence
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> maybe_filter_state(state)
    |> Ash.Query.sort(starts_at: :desc)
    |> Ash.Query.limit(@silence_limit)
    |> Ash.read(scope: scope)
  end

  defp maybe_filter_state(query, nil), do: query
  defp maybe_filter_state(query, state), do: Ash.Query.filter(query, state == ^state)

  defp destroy_silence(silence, scope, mutation_opts) do
    silence
    |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
    |> ConfigurationRequest.constrain(mutation_opts)
    |> Ash.destroy(scope: scope)
    |> ConfigurationRequest.normalize_result()
  end

  # `created_by_user_id` and `created_by` are always server-derived from the
  # authenticated scope; any caller-supplied value is discarded.
  defp build_create_attrs(params, scope) do
    with {:ok, starts_at} <-
           NotificationsSupport.parse_optional_datetime(params["starts_at"], "starts_at"),
         {:ok, ends_at} <-
           NotificationsSupport.parse_optional_datetime(params["ends_at"], "ends_at"),
         {:ok, matchers} <- resolve_matchers(params, default: %{}) do
      comment = NotificationsSupport.blank_to_nil(params["comment"])

      cond do
        is_nil(ends_at) ->
          {:error, :invalid_request, "ends_at is required"}

        is_nil(comment) ->
          {:error, :invalid_request, "comment is required"}

        true ->
          {:ok,
           %{
             name: NotificationsSupport.blank_to_nil(params["name"]),
             comment: comment,
             matchers: matchers,
             starts_at: starts_at || DateTime.utc_now(),
             ends_at: ends_at,
             created_by_user_id: scope.user.id,
             created_by: Map.get(scope.user, :email)
           }}
      end
    end
  end

  defp build_update_attrs(params) do
    with {:ok, starts_at} <-
           NotificationsSupport.parse_optional_datetime(params["starts_at"], "starts_at"),
         {:ok, ends_at} <-
           NotificationsSupport.parse_optional_datetime(params["ends_at"], "ends_at"),
         {:ok, matchers} <- resolve_matchers(params, default: :omit) do
      attrs =
        %{}
        |> maybe_put_param(params, "name", :name, &NotificationsSupport.blank_to_nil/1)
        |> maybe_put_param(params, "comment", :comment, &NotificationsSupport.blank_to_nil/1)
        |> maybe_put_non_nil(:starts_at, starts_at)
        |> maybe_put_non_nil(:ends_at, ends_at)
        |> maybe_put_matchers(matchers)

      {:ok, attrs}
    end
  end

  defp resolve_matchers(params, opts) do
    cond do
      Map.has_key?(params, "matchers") and is_map(params["matchers"]) ->
        {:ok, params["matchers"]}

      Map.has_key?(params, "matchers") ->
        {:error, :invalid_request, "matchers must be a JSON object"}

      Map.has_key?(params, "rows") ->
        combinator = Map.get(params, "combinator", "all")

        case Predicate.to_document(combinator, params["rows"]) do
          {:ok, doc} -> {:ok, doc}
          {:error, reason} -> {:error, :invalid_request, format_predicate_error(reason)}
        end

      true ->
        {:ok, Keyword.fetch!(opts, :default)}
    end
  end

  defp format_predicate_error({:unknown_field, field}), do: "#{field} is not a matchable field"

  defp format_predicate_error({:unknown_operator, op}), do: "#{op} is not a supported operator"

  defp format_predicate_error(reason), do: "invalid matchers (#{inspect(reason)})"

  defp maybe_put_param(attrs, params, key, attr, transform) do
    if Map.has_key?(params, key),
      do: Map.put(attrs, attr, transform.(params[key])),
      else: attrs
  end

  defp maybe_put_non_nil(attrs, _attr, nil), do: attrs
  defp maybe_put_non_nil(attrs, attr, value), do: Map.put(attrs, attr, value)

  defp maybe_put_matchers(attrs, :omit), do: attrs
  defp maybe_put_matchers(attrs, matchers), do: Map.put(attrs, :matchers, matchers)
end
