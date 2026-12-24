defmodule ServiceRadarWebNGWeb.Components.EventTypePickerTest do
  @moduledoc """
  The Events filter modal as a browser drives it: the option a user clicks is
  the option that gets selected.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.EventTypePicker

  @moduletag :db_free

  defp socket(picker) do
    %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: %Scope{user: nil, permissions: MapSet.new(["observability.events.view"])},
        event_type_picker: picker
      }
    }
  end

  # What the LiveView client sends for a click: every `phx-value-*` attribute,
  # and then `value` set to the element's own value whenever the element has
  # one. A button always has one, so `phx-value-value` on a button never arrives.
  defp click_payload(element) do
    [attributes] = LazyHTML.attributes(element)

    values =
      for {"phx-value-" <> key, value} <- attributes, into: %{} do
        {key, value}
      end

    own_value = Enum.find_value(attributes, "", fn {name, value} -> name == "value" && value end)
    {Map.new(attributes)["phx-click"], Map.put(values, "value", own_value)}
  end

  test "clicking a listed event type selects it" do
    picker = %{
      EventTypePicker.initial_state()
      | open?: true,
        results: [%{value: "door.opened", count: 12}, %{value: "door.closed", count: 3}]
    }

    option =
      (&EventTypePicker.event_type_picker/1)
      |> render_component(picker: picker)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([role="option"]))
      |> Enum.find(&(LazyHTML.text(&1) =~ "door.closed"))

    {event, params} = click_payload(option)
    selected = EventTypePicker.handle_event(event, params, socket(picker), %{query: "in:events", params: %{}})

    assert selected.assigns.event_type_picker.selected_log_names == ["door.closed"]
  end
end
