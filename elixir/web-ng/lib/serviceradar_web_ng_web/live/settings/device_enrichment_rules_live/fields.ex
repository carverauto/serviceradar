defmodule ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Fields do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadarWebNGWeb.SnmpDisplay

  @match_field_defs [
    {"sys_descr", :all_sys_descr, :any_sys_descr},
    {"sys_name", :all_sys_name, :any_sys_name},
    {"hostname", :all_hostname, :any_hostname},
    {"source", :all_source, :any_source},
    {"sys_object_id_prefixes", :all_sys_object_id_prefixes, :any_sys_object_id_prefixes},
    {"ip_forwarding", :all_ip_forwarding, :any_ip_forwarding}
  ]

  @set_keys ~w(vendor_name model type type_id model_from_sys_descr_prefix)

  @match_keys ~w(sys_descr sys_name hostname source sys_object_id_prefixes ip_forwarding)

  @set_field_defs [
    {"vendor_name", :set_vendor_name},
    {"model", :set_model},
    {"type", :set_type},
    {"type_id", :set_type_id},
    {"model_from_sys_descr_prefix", :set_model_from_sys_descr_prefix}
  ]

  def oid_prefixes(form, lookup \\ &MibCatalogLoader.lookup_oid/1) do
    for field <- [:all_sys_object_id_prefixes, :any_sys_object_id_prefixes], into: %{} do
      entries = for prefix <- csv_values(form[field].value), do: {prefix, SnmpDisplay.object_name(prefix, lookup)}
      {field, entries}
    end
  end

  attr :rule_form, :any, required: true
  attr :prefixes, :map, required: true
  attr :show_rule_editor, :boolean, required: true
  attr :show_discard_rule_modal, :boolean, default: false
  attr :editing_index, :integer, default: nil

  def editor(assigns) do
    columns =
      for {title, position} <- [{"ALL", 1}, {"ANY", 2}] do
        {title, Enum.map(@match_field_defs, &{elem(&1, 0), elem(&1, position)})}
      end

    assigns = assign(assigns, columns: columns, set_field_defs: @set_field_defs)

    ~H"""
    <.ui_modal
      id="rule-editor-modal"
      open={@show_rule_editor}
      size="2xl"
      on_cancel="attempt_close_rule_editor"
      phx-window-keydown="rule_editor_escape"
      phx-key="escape"
    >
      <:title>
        {if is_nil(@editing_index), do: "New Rule", else: "Edit Rule"}
      </:title>

      <.form
        for={@rule_form}
        phx-change="rule_form_changed"
        phx-submit="save_rule"
        id="rule-editor-form"
        class="space-y-4"
      >
        <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
          <.input field={@rule_form[:id]} type="text" label="Rule ID" />
          <.input field={@rule_form[:reason]} type="text" label="Reason" />
          <.input field={@rule_form[:priority]} type="number" label="Priority" />
          <.input field={@rule_form[:confidence]} type="number" label="Confidence (0-100)" />
        </div>

        <div class="flex flex-col gap-1.5">
          <label class="flex cursor-pointer items-center gap-2 justify-start gap-2">
            <input
              type="checkbox"
              name="rule[enabled]"
              class={ui_checkbox_class()}
              checked={checkbox_checked?(@rule_form[:enabled].value)}
            />
            <span class="text-sm font-medium text-sr-ink">Enabled</span>
          </label>
        </div>

        <div class="sr-ui-divider">Match Conditions</div>
        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <div :for={{title, fields} <- @columns} class="space-y-2">
            <h4 class="text-sm font-semibold text-sr-ink">{title}</h4>
            <%= for {key, field} <- fields do %>
              <.input field={@rule_form[field]} type="text" label={"#{key} (comma-separated)"} />
              <ul
                :if={key == "sys_object_id_prefixes"}
                id={"rule-#{field}-names"}
                class="space-y-1 pl-1"
              >
                <li :for={{prefix, name} <- Map.get(@prefixes, field, [])}>
                  <SnmpDisplay.oid value={prefix} name={name} />
                </li>
              </ul>
            <% end %>
          </div>
        </div>

        <div class="sr-ui-divider">Set Values</div>
        <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
          <%= for {key, set_field} <- @set_field_defs do %>
            <.input field={@rule_form[set_field]} type="text" label={key} />
          <% end %>
        </div>

        <div class="flex justify-end gap-2 pt-1">
          <.ui_button type="button" phx-click="cancel_rule" size="sm" variant="neutral">
            Cancel
          </.ui_button>
          <.ui_button type="submit" size="sm" variant="primary">Save Rule</.ui_button>
        </div>
      </.form>
    </.ui_modal>
    <.ui_modal
      id="discard-rule-modal"
      open={@show_discard_rule_modal}
      size="sm"
      on_cancel="keep_editing_rule"
    >
      <:title>Discard unsaved changes?</:title>
      <p class="text-sm text-sr-muted">
        You have unsaved edits in this rule. Leaving now will lose those changes.
      </p>
      <:actions>
        <.ui_button type="button" phx-click="keep_editing_rule" size="sm" variant="outline">
          Keep Editing
        </.ui_button>
        <.ui_button type="button" phx-click="discard_rule_changes" size="sm" variant="danger">
          Discard Changes
        </.ui_button>
      </:actions>
    </.ui_modal>
    """
  end

  defp checkbox_checked?(value), do: to_bool(value)

  defp to_bool(value) when value in [true, "true", "on", "1", 1], do: true
  defp to_bool(_), do: false

  defp csv_values(value) do
    value
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_csv_for_key(key, value) do
    values = csv_values(value)

    case key do
      "ip_forwarding" ->
        Enum.map(values, &parse_ip_forwarding_candidate/1)

      _ ->
        values
    end
  end

  defp parse_ip_forwarding_candidate(candidate) do
    case Integer.parse(candidate) do
      {int, ""} -> int
      _ -> candidate
    end
  end

  def default_rule_form do
    add_default_match_fields(%{
      "id" => "",
      "enabled" => "true",
      "priority" => "1000",
      "confidence" => "90",
      "reason" => "",
      "set_vendor_name" => "",
      "set_model" => "",
      "set_type" => "",
      "set_type_id" => "",
      "set_model_from_sys_descr_prefix" => ""
    })
  end

  def default_simulation_payload do
    Jason.encode!(
      %{
        "hostname" => "switch.example.test",
        "source" => "mapper",
        "metadata" => %{
          "sys_object_id" => ".1.3.6.1.4.1.32473.9",
          "sys_descr" => "Example Switch",
          "sys_name" => "switch.example.test",
          "ip_forwarding" => "1"
        }
      },
      pretty: true
    )
  end

  defp add_default_match_fields(map) do
    Enum.reduce(@match_field_defs, map, fn {_key, all_field, any_field}, acc ->
      acc
      |> Map.put(to_string(all_field), "")
      |> Map.put(to_string(any_field), "")
    end)
  end

  def rule_to_form(rule) do
    base =
      default_rule_form()
      |> Map.put("id", to_string(Map.get(rule, "id", "")))
      |> Map.put("enabled", if(Map.get(rule, "enabled", true), do: "true", else: "false"))
      |> Map.put("priority", to_string(Map.get(rule, "priority", 0)))
      |> Map.put("confidence", to_string(Map.get(rule, "confidence", 50)))
      |> Map.put("reason", to_string(Map.get(rule, "reason", "")))
      |> Map.put("set_vendor_name", to_string(get_in(rule, ["set", "vendor_name"]) || ""))
      |> Map.put("set_model", to_string(get_in(rule, ["set", "model"]) || ""))
      |> Map.put("set_type", to_string(get_in(rule, ["set", "type"]) || ""))
      |> Map.put("set_type_id", to_string(get_in(rule, ["set", "type_id"]) || ""))
      |> Map.put(
        "set_model_from_sys_descr_prefix",
        to_string(get_in(rule, ["set", "model_from_sys_descr_prefix"]) || "")
      )

    Enum.reduce(@match_field_defs, base, fn {key, all_field, any_field}, acc ->
      all_value = rule |> get_in(["match", "all", key]) |> value_to_csv()
      any_value = rule |> get_in(["match", "any", key]) |> value_to_csv()

      acc
      |> Map.put(to_string(all_field), all_value)
      |> Map.put(to_string(any_field), any_value)
    end)
  end

  defp value_to_csv(nil), do: ""
  defp value_to_csv(list) when is_list(list), do: Enum.map_join(list, ", ", &to_string/1)
  defp value_to_csv(value), do: to_string(value)

  def duplicate_rule(rule, existing_rules) do
    base_id = to_string(Map.get(rule, "id", "rule"))
    next_id = next_duplicate_id(base_id, existing_rules, 1)

    rule
    |> Map.put("id", next_id)
    |> Map.put("enabled", false)
    |> Map.put("reason", "#{Map.get(rule, "reason", "Duplicated")} (copy)")
  end

  defp next_duplicate_id(base_id, existing_rules, attempt) do
    candidate = "#{base_id}-copy-#{attempt}"

    if Enum.any?(existing_rules, fn rule -> to_string(Map.get(rule, "id", "")) == candidate end) do
      next_duplicate_id(base_id, existing_rules, attempt + 1)
    else
      candidate
    end
  end

  def close_rule_editor(socket) do
    if socket.assigns.rule_form_dirty do
      {:noreply, assign(socket, :show_discard_rule_modal, true)}
    else
      {:noreply, reset_rule_editor(socket)}
    end
  end

  def reset_rule_editor(socket) do
    socket
    |> assign(:show_rule_editor, false)
    |> assign(:show_discard_rule_modal, false)
    |> assign(:editing_index, nil)
    |> assign(:rule_form_dirty, false)
  end

  def form_to_rule(params) do
    id = String.trim(Map.get(params, "id", ""))

    if id == "" do
      {:error, "Rule ID is required"}
    else
      with {:ok, priority} <- parse_int_field(params, "priority", "Priority"),
           {:ok, confidence} <- parse_int_field(params, "confidence", "Confidence"),
           :ok <- validate_confidence(confidence),
           {:ok, set} <- build_set_map(params),
           {:ok, match} <- build_match_map(params) do
        {:ok,
         %{
           "id" => id,
           "enabled" => to_bool(Map.get(params, "enabled", "false")),
           "priority" => priority,
           "confidence" => confidence,
           "reason" => String.trim(Map.get(params, "reason", "")),
           "match" => match,
           "set" => set
         }}
      end
    end
  end

  defp parse_int_field(params, key, label) do
    value = params |> Map.get(key, "") |> String.trim()

    case Integer.parse(value) do
      {int, ""} -> {:ok, int}
      _ -> {:error, "#{label} must be an integer"}
    end
  end

  defp validate_confidence(value) when value >= 0 and value <= 100, do: :ok
  defp validate_confidence(_), do: {:error, "Confidence must be between 0 and 100"}

  defp build_set_map(params) do
    set =
      Enum.reduce(@set_keys, %{}, fn key, acc ->
        value = params |> Map.get("set_#{key}", "") |> String.trim()
        maybe_put_set_value(acc, key, value)
      end)

    if map_size(set) == 0 do
      {:error, "At least one set field is required"}
    else
      {:ok, set}
    end
  end

  defp maybe_put_set_value(acc, _key, ""), do: acc

  defp maybe_put_set_value(acc, "type_id", value) do
    parsed =
      case Integer.parse(value) do
        {int, ""} -> int
        _ -> value
      end

    Map.put(acc, "type_id", parsed)
  end

  defp maybe_put_set_value(acc, key, value), do: Map.put(acc, key, value)

  defp build_match_map(params) do
    all_map =
      Enum.reduce(@match_keys, %{}, fn key, acc ->
        value = params |> Map.get("all_#{key}", "") |> String.trim()

        if value == "" do
          acc
        else
          Map.put(acc, key, parse_csv_for_key(key, value))
        end
      end)

    any_map =
      Enum.reduce(@match_keys, %{}, fn key, acc ->
        value = params |> Map.get("any_#{key}", "") |> String.trim()

        if value == "" do
          acc
        else
          Map.put(acc, key, parse_csv_for_key(key, value))
        end
      end)

    if map_size(all_map) == 0 and map_size(any_map) == 0 do
      {:error, "At least one match condition is required"}
    else
      {:ok, %{"all" => all_map, "any" => any_map}}
    end
  end
end
