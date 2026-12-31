defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Silences do
  @moduledoc false

  alias ServiceRadar.Notifications.MatchExpression.Evaluator
  alias ServiceRadar.Notifications.NotificationSilence
  alias ServiceRadar.Notifications.Router, as: NotificationRouter
  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  @preview_alert_limit 200
  @preview_sample 5

  def blank_silence_form do
    now = DateTime.utc_now()

    %{
      mode: :new,
      id: nil,
      record: nil,
      params: %{
        "name" => "",
        "comment" => "",
        "starts_at" => local_input(now),
        "ends_at" => local_input(DateTime.shift(now, hour: 1)),
        "combinator" => "all"
      },
      rows: [Predicate.blank_row()],
      preview: nil,
      error: nil
    }
  end

  def silence_form(silence) do
    {combinator, rows} =
      case Predicate.from_document(silence.matchers) do
        {:ok, {combinator, rows}} -> {combinator, rows}
        :unsupported -> {"all", []}
      end

    %{
      mode: :edit,
      id: to_string(silence.id),
      record: silence,
      params: %{
        "name" => silence.name || "",
        "comment" => silence.comment || "",
        "starts_at" => local_input(silence.starts_at),
        "ends_at" => local_input(silence.ends_at),
        "combinator" => combinator
      },
      rows: rows,
      preview: nil,
      error: nil
    }
  end

  def merge_silence_form(nil, params), do: merge_silence_form(blank_silence_form(), params)

  def merge_silence_form(form, params) do
    form
    |> Map.put(:params, Map.merge(form.params, Map.delete(params, "rows")))
    |> Map.put(:rows, Form.indexed_rows(params["rows"], form.rows))
    |> Map.put(:error, nil)
  end

  # `created_by_user_id` is taken from the authenticated scope. A submitted value
  # is never read, so a crafted parameter naming another user is discarded rather
  # than stored.
  def silence_attrs(params, matchers, scope) do
    with {:ok, starts_at} <- parse_datetime(params["starts_at"], DateTime.utc_now()),
         {:ok, ends_at} <- parse_datetime(params["ends_at"], nil) do
      {:ok,
       %{
         name: Form.blank_to_nil(params["name"]),
         comment: Form.blank_to_nil(params["comment"]),
         matchers: matchers,
         starts_at: starts_at,
         ends_at: ends_at,
         created_by_user_id: Form.scope_user_id(scope),
         created_by: Form.scope_user_label(scope)
       }}
    end
  end

  def save_silence(scope, %{mode: :new}, attrs) do
    NotificationSilence
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create()
  end

  def save_silence(scope, %{record: record}, attrs) when not is_nil(record) do
    record
    |> Ash.Changeset.for_update(:update, attrs, scope: scope)
    |> Ash.update()
  end

  def save_silence(_scope, _form, _attrs), do: {:error, :no_silence}

  def silence_error(:missing_datetime), do: "Both the start and the end of the window are required."

  def silence_error(:invalid_datetime), do: "The window timestamps could not be read."
  def silence_error(reason), do: Form.predicate_error(reason)

  # The blast radius an operator is about to commit to, computed with the
  # engine's own evaluator over the recent active alerts.
  def with_blast_radius(form, scope) do
    case Predicate.to_document(form.params["combinator"], form.rows) do
      {:ok, document} ->
        alerts = Reads.recent_alerts(scope, @preview_alert_limit)

        Map.put(form, :preview, preview(document, alerts, &MibCatalogLoader.lookup_oid/1))

      {:error, _reason} ->
        Map.put(form, :preview, nil)
    end
  end

  def preview(document, alerts, lookup) do
    matched =
      Enum.filter(alerts, fn alert ->
        match?(
          {:ok, true},
          Evaluator.evaluate(document, NotificationRouter.subject(alert))
        )
      end)

    %{
      count: length(matched),
      considered: length(alerts),
      sample: matched |> Enum.take(@preview_sample) |> Enum.map(&Presentation.alert_title(&1, lookup))
    }
  end

  defp parse_datetime(nil, nil), do: {:error, :missing_datetime}
  defp parse_datetime(nil, default), do: {:ok, default}

  defp parse_datetime(value, default) when is_binary(value) do
    case String.trim(value) do
      "" when is_nil(default) -> {:error, :missing_datetime}
      "" -> {:ok, default}
      trimmed -> parse_naive(trimmed)
    end
  end

  defp parse_datetime(_value, default) when not is_nil(default), do: {:ok, default}
  defp parse_datetime(_value, _default), do: {:error, :invalid_datetime}

  # `datetime-local` submits `YYYY-MM-DDTHH:MM`, which is not a full ISO 8601
  # timestamp; the seconds are appended before parsing rather than left to a
  # parser that would reject it.
  defp parse_naive(value) do
    normalized = if String.length(value) == 16, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(normalized) do
      {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
      {:error, _reason} -> {:error, :invalid_datetime}
    end
  end

  defp local_input(%DateTime{} = at) do
    at |> DateTime.truncate(:second) |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()
  end

  defp local_input(_at), do: ""
end
