defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Routes do
  @moduledoc false

  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.RoutePreview

  def blank_route_form do
    %{
      mode: :new,
      id: nil,
      record: nil,
      params: %{
        "name" => "",
        "priority" => "100",
        "escalation_policy_id" => "",
        "schedule_id" => "",
        "throttle_seconds" => "",
        "group_wait_seconds" => "0",
        "group_interval_seconds" => "",
        "dedupe_key_template" => "",
        "continue" => "false",
        "combinator" => "all"
      },
      rows: [Predicate.blank_row()],
      raw_expression: false,
      error: nil
    }
  end

  def route_form(route) do
    {combinator, rows, raw?} =
      case Predicate.from_document(route.match_expression) do
        {:ok, {combinator, rows}} -> {combinator, rows, false}
        :unsupported -> {"all", [], true}
      end

    %{
      mode: :edit,
      id: to_string(route.id),
      record: route,
      params: %{
        "name" => route.name || "",
        "priority" => to_string(route.priority),
        "escalation_policy_id" => Form.stringify(route.escalation_policy_id),
        "schedule_id" => Form.stringify(route.schedule_id),
        "throttle_seconds" => Form.stringify(route.throttle_seconds),
        "group_wait_seconds" => to_string(route.group_wait_seconds),
        "group_interval_seconds" => Form.stringify(route.group_interval_seconds),
        "dedupe_key_template" => route.dedupe_key_template || "",
        "continue" => to_string(route.continue),
        "combinator" => combinator
      },
      rows: rows,
      raw_expression: raw?,
      error: nil
    }
  end

  def merge_route_form(nil, params), do: merge_route_form(blank_route_form(), params)

  def merge_route_form(form, params) do
    form
    |> Map.put(:params, Map.merge(form.params, Map.delete(params, "rows")))
    |> Map.put(:rows, Form.indexed_rows(params["rows"], form.rows))
    |> Map.put(:error, nil)
  end

  def route_attrs(params, document) do
    %{
      name: Form.blank_to_nil(params["name"]),
      priority: Form.integer_or_default(params["priority"], 100),
      match_expression: document,
      escalation_policy_id: Form.blank_to_nil(params["escalation_policy_id"]),
      schedule_id: Form.blank_to_nil(params["schedule_id"]),
      throttle_seconds: Form.integer_or_nil(params["throttle_seconds"]),
      group_wait_seconds: Form.integer_or_default(params["group_wait_seconds"], 0),
      group_interval_seconds: Form.integer_or_nil(params["group_interval_seconds"]),
      dedupe_key_template: Form.blank_to_nil(params["dedupe_key_template"]),
      continue: Form.truthy?(params["continue"])
    }
  end

  def save_route(scope, %{mode: :new}, attrs) do
    NotificationRoute
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create()
  end

  def save_route(scope, %{record: record}, attrs) when not is_nil(record) do
    record
    |> Ash.Changeset.for_update(:update, Map.delete(attrs, :enabled), scope: scope)
    |> Ash.update()
  end

  def save_route(_scope, _form, _attrs), do: {:error, :no_route}

  # Runs the engine's own router over recent alerts so the preview cannot drift
  # from dispatch: the order shown is `Router.evaluation_order/1`, and the route
  # marked terminal is the one `Router.match/3` actually halted on.
  def routing_preview(socket) do
    scope = socket.assigns.current_scope

    case {Data.read_routes(scope), Reads.recent_alerts(scope, 1)} do
      {{:error, _reason}, _alerts} ->
        %{description: "Routes could not be read, so no preview is available.", rows: []}

      {{:ok, routes}, [alert | _rest]} ->
        preview(alert, routes, &MibCatalogLoader.lookup_oid/1)

      {{:ok, _routes}, []} ->
        %{description: "No active alert is available to preview against.", rows: []}
    end
  end

  def preview(alert, routes, lookup) do
    {_decision, classified} = RoutePreview.evaluate(alert, routes)
    shown = Presentation.alert_title(alert, lookup)

    %{
      description:
        "Evaluated against the most recent active alert (#{Presentation.truncate(shown.title, 60)}), in the order the routing engine uses.",
      stored_title: shown.stored_title,
      rows: Enum.map(classified, &preview_row/1)
    }
  end

  defp preview_row({route, status}) do
    {label, variant} = preview_status_display(status)

    %{
      name: route.name,
      priority: route.priority,
      status_label: label,
      status_variant: variant,
      note: RoutePreview.note(status) || ""
    }
  end

  defp preview_status_display(:matched_terminal), do: {"Matched - evaluation stops here", "warning"}
  defp preview_status_display(:matched_continue), do: {"Matched", "success"}
  defp preview_status_display(:not_matched), do: {"Did not match", "ghost"}
  defp preview_status_display(:not_evaluated), do: {"Not evaluated", "ghost"}
end
