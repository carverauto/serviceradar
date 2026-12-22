defmodule ServiceRadar.Camera.PtzCapabilitiesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.PtzCapabilities

  test "a report is stored in full, cleared when not PTZ and dropped when malformed" do
    for {reported, expected} <- [
          {%{"pan_tilt" => true, "zoom" => true, "presets" => true},
           {:ok, %{"pan_tilt" => true, "zoom" => true, "presets" => true}}},
          {%{"pan_tilt" => false, "zoom" => true, "presets" => false, "vendor_note" => "x"},
           {:ok, %{"pan_tilt" => false, "zoom" => true, "presets" => false}}},
          {%{"zoom" => true}, :error},
          {%{"zoom" => false}, :error},
          {%{"pan_tilt" => false, "zoom" => false, "presets" => false}, {:ok, nil}},
          {%{"pan_tilt" => "yes", "zoom" => true, "presets" => false}, :error},
          {%{"vendor_note" => true}, :error},
          {%{}, :error},
          {["pan_tilt"], :error},
          {true, :error},
          {nil, :error}
        ] do
      assert {reported, PtzCapabilities.parse(reported)} == {reported, expected}
    end
  end
end
