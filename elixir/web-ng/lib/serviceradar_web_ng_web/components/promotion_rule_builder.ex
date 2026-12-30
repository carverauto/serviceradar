defmodule ServiceRadarWebNGWeb.Components.PromotionRuleBuilder do
  @moduledoc """
  LiveComponent for building log-based EventRule records from log entry details.

  This is a modal-based form that:
  - Pre-populates match conditions from the current log
  - Allows toggling which conditions to include in the rule
  - Provides rule preview/testing against recent logs
  - Creates EventRule records via Ash
  """

  use ServiceRadarWebNGWeb, :live_component

  import ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.RuleForm

  alias Ash.Error.Invalid
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Observability.EventRule
  alias ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.View

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:form, build_form(%{}))
     |> assign(:preview_state, :idle)
     |> assign(:preview_result, nil)
     |> assign(:preview_error, nil)
     |> assign(:saving, false)
     |> assign(:error, nil)
     |> assign(:editing_rule_id, nil)
     |> assign(:mode, :create)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    # Initialize form from log data or existing rule
    socket =
      if is_nil(socket.assigns[:initialized]) do
        cond do
          # Editing an existing rule
          Map.has_key?(assigns, :rule) and not is_nil(assigns.rule) ->
            rule = assigns.rule
            initial_values = rule_to_form_values(rule)

            socket
            |> assign(:form, build_form(initial_values))
            |> assign(:editing_rule_id, rule.id)
            |> assign(:mode, :edit)
            |> assign(:initialized, true)

          # Creating from a log entry
          Map.has_key?(assigns, :log) and not is_nil(assigns.log) ->
            log = assigns.log
            parsed_attributes = log |> parse_log_attributes() |> SecretRedaction.redact_value()

            initial_values = %{
              "name" => generate_rule_name(log),
              "body_contains" =>
                SecretRedaction.redact_log_text(log, Map.get(log, "body") || Map.get(log, "message") || ""),
              "body_contains_enabled" => true,
              "severity_text" => Map.get(log, "severity_text") || "",
              "severity_enabled" => Map.get(log, "severity_text") != nil,
              "service_name" => Map.get(log, "service_name") || "",
              "service_name_enabled" => Map.get(log, "service_name") != nil,
              "attribute_key" => "",
              "attribute_value" => "",
              "attribute_enabled" => false,
              "auto_alert" => false,
              "parsed_attributes" => parsed_attributes
            }

            socket
            |> assign(:form, build_form(initial_values))
            |> assign(:mode, :create)
            |> assign(:initialized, true)

          # Creating a new rule from scratch
          true ->
            initial_values = %{
              "name" => "new-rule-#{:rand.uniform(999)}",
              "body_contains" => "",
              "body_contains_enabled" => false,
              "severity_text" => "",
              "severity_enabled" => false,
              "service_name" => "",
              "service_name_enabled" => false,
              "attribute_key" => "",
              "attribute_value" => "",
              "attribute_enabled" => false,
              "auto_alert" => false,
              "parsed_attributes" => %{}
            }

            socket
            |> assign(:form, build_form(initial_values))
            |> assign(:mode, :create)
            |> assign(:initialized, true)
        end
      else
        socket
      end

    {:ok, socket}
  end

  defp rule_to_form_values(rule) do
    match = rule.match || %{}
    event = rule.event || %{}

    # Extract first attribute if present
    {attr_key, attr_value} =
      case match["attribute_equals"] do
        %{} = attrs when map_size(attrs) > 0 ->
          [{k, v} | _] = Map.to_list(attrs)
          {k, v |> stringify() |> SecretRedaction.redact_text()}

        _ ->
          {"", ""}
      end

    %{
      "name" => rule.name,
      "body_contains" => SecretRedaction.redact_text(match["body_contains"] || ""),
      "body_contains_enabled" => match["body_contains"] != nil,
      "severity_text" => match["severity_text"] || "",
      "severity_enabled" => match["severity_text"] != nil,
      "service_name" => match["service_name"] || "",
      "service_name_enabled" => match["service_name"] != nil,
      "attribute_key" => attr_key,
      "attribute_value" => attr_value,
      "attribute_enabled" => attr_key != "",
      "auto_alert" => event["alert"] == true,
      "parsed_attributes" => %{}
    }
  end

  @impl true
  def render(assigns), do: View.render(assigns)

  @impl true
  def handle_event("validate", %{"rule" => params}, socket) do
    params = normalize_checkbox_params(params, socket.assigns.form)
    form = build_form(params)
    socket = assign(socket, :form, form)

    # Auto-trigger preview if at least one condition is enabled
    # The form debounce handles the delay
    socket =
      if has_enabled_condition?(params) do
        run_preview_query(socket)
      else
        socket
        |> assign(:preview_state, :idle)
        |> assign(:preview_result, nil)
      end

    {:noreply, socket}
  end

  def handle_event("close", _params, socket) do
    send(self(), {:rule_builder_closed})
    {:noreply, socket}
  end

  # Not `value`: the browser overwrites that key with the button's own (empty) value.
  def handle_event("select_attribute", %{"key" => key, "expected" => value}, socket) do
    form_data = form_to_map(socket.assigns.form)

    updated =
      form_data
      |> Map.put("attribute_key", key)
      |> Map.put("attribute_value", value)
      |> Map.put("attribute_enabled", true)

    {:noreply, assign(socket, :form, build_form(updated))}
  end

  def handle_event("test_rule", _params, socket) do
    {:noreply, run_preview_query(socket)}
  end

  def handle_event("save", %{"rule" => params}, socket) do
    params = normalize_checkbox_params(params, socket.assigns.form)

    # Validate at least one condition is enabled
    cond do
      String.trim(params["name"] || "") == "" ->
        {:noreply, assign(socket, :error, "Rule name is required")}

      not has_enabled_condition?(params) ->
        {:noreply, assign(socket, :error, "At least one match condition must be enabled")}

      socket.assigns.mode == :edit ->
        socket = assign(socket, :saving, true)
        update_rule(params, socket)

      true ->
        socket = assign(socket, :saving, true)
        create_rule(params, socket)
    end
  end

  # Private functions
  # Preview query timeout in milliseconds (5 seconds)
  @preview_timeout 5_000

  defp run_preview_query(socket) do
    # Build SRQL query from form data
    query = build_preview_query(socket.assigns.form)
    # Capture the principal before the async boundary: the task closure
    # must not touch the socket, and the catalog gate requires the scope.
    scope = socket.assigns.current_scope

    # Execute query with timeout
    match = socket.assigns.form |> form_to_map() |> build_match_map()

    task =
      Task.async(fn ->
        srql_module().preview_match(query, %{scope: scope}, fn rows ->
          ServiceRadar.Observability.RuleIndexNif.preview_logs(match, rows)
        end)
      end)

    case Task.yield(task, @preview_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %{"results" => results}}} ->
        socket
        |> assign(:preview_state, :done)
        |> assign(:preview_result, %{
          match_count: length(results),
          sample_logs: Enum.take(results, 5)
        })

      {:ok, {:error, reason}} ->
        socket
        |> assign(:preview_state, :error)
        |> assign(:preview_error, format_error(reason))

      nil ->
        socket
        |> assign(:preview_state, :error)
        |> assign(
          :preview_error,
          "Query timed out after 5 seconds. Try narrowing your conditions."
        )

      {:exit, reason} ->
        socket
        |> assign(:preview_state, :error)
        |> assign(:preview_error, "Query failed: #{inspect(reason)}")
    end
  end

  defp create_rule(params, socket) do
    match = build_match_map(params)
    event = build_event_map(params)

    attrs = %{
      name: String.trim(params["name"]),
      enabled: true,
      priority: 100,
      source_type: :log,
      source: %{},
      match: match,
      event: event
    }

    scope = socket.assigns.current_scope

    changeset = Ash.Changeset.for_create(EventRule, :create, attrs, scope: scope)

    case Ash.create(changeset) do
      {:ok, rule} ->
        send(self(), {:rule_created, rule})
        {:noreply, assign(socket, :saving, false)}

      {:error, %Invalid{} = error} ->
        error_message = format_ash_error(error)
        {:noreply, socket |> assign(:saving, false) |> assign(:error, error_message)}

      {:error, reason} ->
        {:noreply, socket |> assign(:saving, false) |> assign(:error, format_error(reason))}
    end
  end

  defp update_rule(params, socket) do
    match = build_match_map(params)
    event = build_event_map(params)

    attrs = %{
      name: String.trim(params["name"]),
      match: match,
      event: event
    }

    scope = socket.assigns.current_scope
    rule_id = socket.assigns.editing_rule_id

    # Fetch the existing rule first
    case Ash.get(EventRule, rule_id, scope: scope) do
      {:ok, rule} ->
        changeset = Ash.Changeset.for_update(rule, :update, attrs, scope: scope)

        case Ash.update(changeset) do
          {:ok, updated_rule} ->
            send(self(), {:rule_updated, updated_rule})
            {:noreply, assign(socket, :saving, false)}

          {:error, %Invalid{} = error} ->
            error_message = format_ash_error(error)
            {:noreply, socket |> assign(:saving, false) |> assign(:error, error_message)}

          {:error, reason} ->
            {:noreply, socket |> assign(:saving, false) |> assign(:error, format_error(reason))}
        end

      {:error, _} ->
        {:noreply, socket |> assign(:saving, false) |> assign(:error, "Rule not found")}
    end
  end

  defp generate_rule_name(log) do
    service = Map.get(log, "service_name") || "unknown"
    severity = Map.get(log, "severity_text") || "log"

    service_short =
      service
      |> String.replace("serviceradar-", "")
      |> String.split("-")
      |> Enum.take(2)
      |> Enum.join("-")

    "#{service_short}-#{String.downcase(severity)}-#{:rand.uniform(999)}"
  end

  defp parse_log_attributes(log) do
    case Map.get(log, "attributes") do
      nil -> %{}
      "" -> %{}
      value when is_map(value) -> value
      value when is_binary(value) -> parse_attribute_string(value)
      _ -> %{}
    end
  end

  defp parse_attribute_string(value) do
    value = String.trim(value)

    cond do
      String.starts_with?(value, "{") ->
        parse_json_attributes(value)

      String.contains?(value, "=") ->
        parse_key_value_attributes(value)

      true ->
        %{}
    end
  end

  defp parse_json_attributes(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp parse_key_value_attributes(value) do
    ~r/(\w+)=(\{[^}]*\}|[^,]+?)(?=,\w+=|$)/
    |> Regex.scan(value)
    |> Enum.reduce(%{}, &parse_key_value_pair/2)
  end

  defp parse_key_value_pair([_full, key, json_value], acc) when binary_part(json_value, 0, 1) == "{" do
    case Jason.decode(json_value) do
      {:ok, decoded} -> Map.put(acc, key, decoded)
      _ -> Map.put(acc, key, json_value)
    end
  end

  defp parse_key_value_pair([_full, key, plain_value], acc) do
    Map.put(acc, key, String.trim(plain_value))
  end

  defp format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp format_ash_error(%Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when is_atom(field) ->
        "#{field}: #{message}"

      %{message: message} ->
        message

      other ->
        inspect(other)
    end)
  end

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end
end
