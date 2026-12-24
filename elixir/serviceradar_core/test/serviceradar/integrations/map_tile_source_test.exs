defmodule ServiceRadar.Integrations.MapTileSourceTest do
  @moduledoc "What an administrator can save as the tile source of the mobile apps."

  use ExUnit.Case, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Integrations.MapboxSettings

  @moduletag :unit

  @light "https://tiles.example.com/light/{z}/{x}/{y}.png"
  @dark "https://tiles.example.com/dark/{z}/{x}/{y}.png"
  @credit "(c) Example Maps"
  @source %{tile_url_light: @light, tile_url_dark: @dark, tile_attribution: @credit}

  test "accepts addresses that phones can load tiles from" do
    for url <- [
          @light,
          "https://tiles.example.com:8443/{z}/{x}/{y}@2x.png?key=demo&style=day",
          "https://tiles.example.com/wmts?layer=base&zoom={z}&col={x}&row={y}",
          "https://192.0.2.10/{z}/{y}/{x}",
          "https://[2001:db8::10]/{z}/{x}/{y}.png",
          url_of(2048)
        ] do
      assert errors(%{tile_url_light: url}) == [], url
    end
  end

  test "refuses other addresses, for both modes" do
    for {url, message} <- [
          {"http://tiles.example.com/{z}/{x}/{y}.png", "must start with https://"},
          {"tiles.example.com/{z}/{x}/{y}.png", "must start with https://"},
          {"mapbox://styles/{z}/{x}/{y}", "must start with https://"},
          {"https:///{z}/{x}/{y}.png", "valid host name"},
          {"https://{z}.example.com/{x}/{y}.png", "valid host name"},
          {"https://tiles.example.com:0/{z}/{x}/{y}.png", "valid host name"},
          {"https://user:pass@tiles.example.com/{z}/{x}/{y}.png", "user name or password"},
          {"https://user@tiles.example.com/{z}/{x}/{y}.png", "user name or password"},
          {"https://tiles.example.com/tile.png#/{z}/{x}/{y}", "must not contain a # part"},
          {"https://tiles.example.com\\@example.net/{z}/{x}/{y}.png", "is not a valid address"},
          {"https://tiles.example.com/a b/{z}/{x}/{y}.png", "spaces or control characters"},
          {"https://tiles.example.com/{z}/{x}/{y}.png\nx", "spaces or control characters"},
          {"https://tiles.example.com/{z}/{x}/{y}\0", "spaces or control characters"},
          {"https://{s}.example.com/{z}/{x}/{y}.png", "placeholder {s} is not supported"},
          {"https://tiles.example.com/{z}/{x}/{y}{r}.png", "placeholder {r} is not supported"},
          {"https://tiles.example.com/{z}/{x}/{-y}.png", "placeholder {-y} is not supported"},
          {"https://tiles.example.com/{z}/{x}/{y}}.png", "braces other than"},
          {"https://tiles.example.com/{x}/{y}.png", "must contain {z} exactly once"},
          {"https://tiles.example.com/{z}/{x}/{y}/{x}.png", "must contain {x} exactly once"},
          {"https://tiles.example.com/a|b/{z}/{x}/{y}.png", "is not a valid address"},
          {url_of(2049), "at most 2048 bytes"}
        ],
        field <- [:tile_url_light, :tile_url_dark] do
      assert {^url, [{^field, text}]} = {url, errors(%{field => url})}
      assert text =~ message, "#{inspect(url)}: #{text}"
    end
  end

  test "the attribution is one line of plain text" do
    assert errors(%{tile_attribution: String.duplicate("\u00E9", 200)}) == []
    assert errors(%{tile_attribution: "\u00A9 Example & Partners; data 2026"}) == []

    for {text, message} <- [
          {String.duplicate("a", 201), "at most 200 characters"},
          {"Example\nMaps", "one line"},
          {"Example\u2028Maps", "one line"},
          {"<a href=\"https://example.com\">Example</a>", "without HTML"},
          {"&copy; Example", "without HTML"}
        ] do
      assert [tile_attribution: refused] = errors(%{tile_attribution: text})
      assert refused =~ message
    end
  end

  test "the record as it will be saved must be a source that the apps can use" do
    empty = saved(%{})

    assert [tile_attribution: _] = errors(empty, %{tile_url_light: @light})
    assert [tile_url_dark: _] = errors(empty, %{tile_url_dark: @dark, tile_attribution: @credit})
    assert errors(empty, %{tile_url_light: @light, tile_attribution: @credit}) == []

    # Each of these changes one field of a good source.
    assert [tile_attribution: _] = errors(%{tile_attribution: ""})
    assert [tile_url_dark: _] = errors(%{tile_url_light: nil})
    assert errors(%{tile_url_dark: nil}) == []
    assert errors(%{tile_url_light: nil, tile_url_dark: nil, tile_attribution: nil}) == []

    create =
      Ash.Changeset.for_create(MapboxSettings, :create, %{tile_url_dark: @dark}, actor: system())

    assert [%{field: :tile_url_dark}] = create.errors
  end

  test "values are trimmed, blank ones become nil and Mapbox fields leave the source alone" do
    changes =
      update(saved(@source), %{tile_url_dark: "  ", tile_attribution: "  Example \n"}).attributes

    assert %{tile_url_dark: nil, tile_attribution: "Example"} = changes

    changeset =
      update(saved(@source), %{enabled: true, style_light: "mapbox://styles/example/day"})

    assert changeset.valid?
    refute Enum.any?(Map.keys(@source), &Ash.Changeset.changing_attribute?(changeset, &1))
  end

  test "only actors with settings.integrations.manage can change the source" do
    allowed? = fn role, permissions, action ->
      actor = %{
        id: "00000000-0000-4000-8000-000000000002",
        role: role,
        permissions: MapSet.new(permissions)
      }

      subject = if action == :create, do: MapboxSettings, else: saved(@source)
      Ash.can?({subject, action}, actor, maybe_is: false, run_queries?: false)
    end

    for action <- [:create, :update] do
      refute allowed?.(:viewer, [], action)
      refute allowed?.(:helpdesk, [], action)
      refute allowed?.(:operator, [], action)
      assert allowed?.(:viewer, ["settings.integrations.manage"], action)
      assert allowed?.(:helpdesk, ["settings.integrations.manage"], action)
    end
  end

  defp errors(settings \\ saved(@source), changes) do
    for error <- update(settings, changes).errors, do: {error.field, error.message}
  end

  defp update(settings, changes) do
    Ash.Changeset.for_update(settings, :update, changes, actor: system())
  end

  defp system, do: SystemActor.system(:map_tile_source_test)

  defp saved(source) do
    %MapboxSettings{id: "00000000-0000-4000-8000-000000000001", enabled: false}
    |> Map.merge(source)
    |> Ecto.put_meta(state: :loaded)
  end

  defp url_of(bytes) do
    @light <> "?v=" <> String.duplicate("a", bytes - byte_size(@light) - 3)
  end
end
