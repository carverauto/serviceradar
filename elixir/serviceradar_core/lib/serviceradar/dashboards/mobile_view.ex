defmodule ServiceRadar.Dashboards.MobileView do
  @moduledoc """
  The optional `mobile_view` of a dashboard package manifest: the panels the phone apps draw.

  It uses the authored dashboard definition format (`ServiceRadar.Dashboards.Definition`) with
  two additions: a panel may read a package frame instead of its own query, and a `map` panel
  has layers (`ServiceRadar.Dashboards.MobileView.MapPanel`). Layouts follow the lenient catalog
  rules, because phones place panels in order. `slug`, `title` and the other keys of an exported
  dashboard may be present and are ignored.

  `contracts/dashboard/mobile-view` holds the examples that the server, the CLI and the SDK are
  all tested with.
  """

  import ServiceRadar.Dashboards.MobileView.Checks

  alias ServiceRadar.Dashboards.Definition
  alias ServiceRadar.Dashboards.Manifest
  alias ServiceRadar.Dashboards.MobileView.MapPanel
  alias ServiceRadar.Dashboards.PanelConfig

  # The names the dashboard proxy reads when `api_proxy.auth` does not name its own.
  @default_upstream_settings ~w(api_key_secret_id api_base_url)

  # The panel types the phone apps draw. A new type of authored dashboards is not one of them
  # until the apps and the package routes can show it.
  @visual_types ~w(table stat count gauge availability line area bar category status_list pivot kpi_grid map)
  @kpi_item_keys ~w(field label unit aggregate caption thresholds)
  @kpi_aggregates ~w(sum avg min max count)

  @doc """
  Checks a mobile view against the rest of its manifest and returns the problems found.

  Each message starts with the path of the value it is about.
  """
  @spec validate(term(), Manifest.t()) :: [String.t()]
  def validate(%{"panels" => [_ | _] = panels} = view, manifest) do
    context = %{
      frames: Map.new(manifest.data_frames, &{&1["id"], &1}),
      variables: if(is_map(view["variables"]), do: view["variables"], else: %{})
    }

    version(view["version"]) ++
      capability(manifest.capabilities) ++
      time_range(view["default_time_range"]) ++
      variables_shape(view["variables"], manifest) ++
      panels(panels, "mobile_view.panels", context)
  end

  def validate(_view, _manifest), do: ["mobile_view must have panels"]

  @doc """
  The variables of a stored manifest's mobile view, with instance settings as defaults.

  A variable named like a setting that the package's `settings_schema` declares starts with that
  setting's value when the value fits the variable's type. As with folder variables, a value that
  is not among the variable's options joins them. A setting that holds a credential or an
  upstream address is never used.
  """
  @spec variables(map(), map() | nil) :: %{String.t() => map()}
  def variables(manifest, settings) do
    schema = manifest["settings_schema"] || %{}
    private = private_settings(schema, manifest["api_proxy"])
    usable = (settings || %{}) |> Map.take(Map.keys(properties(schema))) |> Map.drop(private)

    Map.new(get_in(manifest, ["mobile_view", "variables"]) || %{}, fn {name, config} ->
      {name, with_default(config, usable[name])}
    end)
  end

  # An exported dashboard may hold a variable without a configuration object.
  defp with_default(config, value) when not is_map(config), do: with_default(%{}, value)

  defp with_default(config, value) do
    options = List.wrap(config["options"])

    cond do
      not usable_value?(value, config["type"]) -> config
      options == [] or value in options -> Map.put(config, "default", value)
      true -> Map.merge(config, %{"default" => value, "options" => options ++ [value]})
    end
  end

  defp usable_value?(value, _type) when value in [nil, ""], do: false
  defp usable_value?(value, _type) when is_map(value) or is_list(value), do: false

  defp usable_value?(value, type) when type in ["integer", "int"],
    do: match?({_number, ""}, Integer.parse(to_string(value)))

  defp usable_value?(value, type) when type in ["number", "float"],
    do: match?({_number, ""}, Float.parse(to_string(value)))

  defp usable_value?(value, type) when type in ["boolean", "bool"],
    do: to_string(value) in ["true", "false"]

  defp usable_value?(_value, _type), do: true

  defp version(version) do
    if version in Definition.supported_versions(),
      do: [],
      else: ["mobile_view.version must be one of #{inspect(Definition.supported_versions())}"]
  end

  defp capability(capabilities) do
    if "srql.execute" in capabilities,
      do: [],
      else: [~s(mobile_view needs the "srql.execute" capability)]
  end

  defp time_range(range) when is_nil(range) or is_binary(range), do: []
  defp time_range(_range), do: ["mobile_view.default_time_range must be a string"]

  defp variables_shape(nil, _manifest), do: []

  defp variables_shape(variables, manifest) when is_map(variables) do
    private = private_settings(manifest.settings_schema, manifest.api_proxy)

    Enum.flat_map(variables, fn {name, config} ->
      path = "mobile_view.variables.#{name}"

      cond do
        String.trim(name) == "" ->
          ["mobile_view.variables has a variable without a name"]

        name in private ->
          ["#{path} is named like a credential or address setting; choose another name"]

        not Definition.valid_variable?(config) ->
          ["#{path} needs scalar options, default and label"]

        true ->
          []
      end
    end)
  end

  defp variables_shape(_variables, _manifest), do: ["mobile_view.variables must be an object"]

  defp private_settings(schema, api_proxy) do
    auth = (api_proxy || %{})["auth"] || %{}

    secret =
      for {name, property} <- properties(schema),
          secret?(property, schema["$defs"] || %{}),
          do: name

    @default_upstream_settings ++ [auth["credential_setting"], auth["base_url_setting"]] ++ secret
  end

  defp properties(schema), do: schema["properties"] || %{}

  defp secret?(%{"secretRef" => true}, _definitions), do: true
  defp secret?(%{"format" => "password"}, _definitions), do: true

  # Popping each definition ends a chain of references that points back at itself.
  defp secret?(%{"$ref" => "#/$defs/" <> name}, definitions) do
    {definition, rest} = Map.pop(definitions, name)
    secret?(definition, rest)
  end

  defp secret?(_property, _definitions), do: false

  defp panels(panels, path, context) do
    sized(panels, 1..24, path, fn panels -> each(panels, path, &panel(&1, &2, context)) end)
  end

  defp panel(panel, path, context) when is_map(panel) do
    text(panel, "title", path) ++
      section(panel, path) ++ layout(panel["layout"], path) ++ content(panel, path, context)
  end

  defp panel(_panel, path, _context), do: ["#{path} must be an object"]

  defp section(panel, path) do
    case Map.fetch(panel, "section") do
      :error ->
        []

      {:ok, value} when is_binary(value) ->
        if String.length(value) in 1..40,
          do: [],
          else: ["#{path}.section must be 1 to 40 characters"]

      {:ok, _value} ->
        ["#{path}.section must be a string"]
    end
  end

  defp layout(layout, path) do
    config_errors(PanelConfig.validate_layout(layout), "#{path}.layout")
  end

  defp content(%{"visual_type" => "map"} = panel, path, context) do
    configs(panel, path, nil) ++ MapPanel.validate(panel, path, context)
  end

  defp content(panel, path, context) do
    {frame, source_errors} = source(panel, path, context)

    visual_type(panel["visual_type"], path) ++
      source_errors ++
      configs(panel, path, frame) ++
      kpi_items(panel, path, frame) ++
      binding(object(panel, "data_binding"), path, frame) ++
      MapPanel.validate_sheet(panel, path, frame)
  end

  defp visual_type(type, path) do
    if type in @visual_types,
      do: [],
      else: ["#{path}.visual_type must be one of: #{Enum.join(@visual_types, ", ")}"]
  end

  defp source(%{"frame" => _frame, "srql_query" => _query}, path, _context),
    do: {nil, ["#{path}.frame cannot be combined with srql_query"]}

  defp source(%{"frame" => _frame} = panel, path, context) do
    {frame, errors} = frame(panel, path, context)
    {frame, errors ++ where(panel, path, context)}
  end

  defp source(%{"srql_query" => _query} = panel, path, _context) do
    where =
      if is_map_key(panel, "where"),
        do: ["#{path}.where is only supported with a frame"],
        else: []

    {nil, text(panel, "srql_query", path) ++ where}
  end

  defp source(_panel, path, _context), do: {nil, ["#{path} needs a frame or an srql_query"]}

  defp configs(panel, path, frame) do
    fields = if frame["fields"], do: Enum.map(frame["fields"], &%{name: &1}), else: :any
    display = object(panel, "display_config")
    # `kpi_items` is checked by `kpi_items/3` with per-item paths to match the CLI.
    display = if is_map(display), do: Map.delete(display, "kpi_items"), else: display

    config_errors(
      PanelConfig.validate_display_config(display, fields),
      "#{path}.display_config"
    ) ++
      config_errors(
        PanelConfig.validate_visual_config(object(panel, "visual_config"), fields),
        "#{path}.visual_config"
      )
  end

  defp kpi_items(%{"display_config" => display} = panel, path, frame) when is_map(display) do
    case Map.fetch(display, "kpi_items") do
      :error ->
        if panel["visual_type"] == "kpi_grid",
          do: ["#{path}.display_config.kpi_items is required for kpi_grid panels"],
          else: []

      {:ok, nil} ->
        if panel["visual_type"] == "kpi_grid",
          do: ["#{path}.display_config.kpi_items is required for kpi_grid panels"],
          else: []

      {:ok, items} when is_list(items) ->
        sized(items, 1..12, "#{path}.display_config.kpi_items", fn list ->
          each(list, "#{path}.display_config.kpi_items", &kpi_item(&1, &2, frame))
        end)

      {:ok, _other} ->
        ["#{path}.display_config.kpi_items must be a list"]
    end
  end

  defp kpi_items(%{"visual_type" => "kpi_grid"} = panel, path, _frame) do
    if is_nil(panel["display_config"]),
      do: ["#{path}.display_config.kpi_items is required for kpi_grid panels"],
      else: []
  end

  defp kpi_items(_panel, _path, _frame), do: []

  defp kpi_item(item, path, frame) when is_map(item) do
    allowed_keys(item, @kpi_item_keys, path) ++
      field(item, "field", path, frame) ++
      optional_text(item, "label", path) ++
      optional_text(item, "unit", path) ++
      optional_text(item, "caption", path) ++
      kpi_aggregate(item, path) ++
      kpi_thresholds(item, path)
  end

  defp kpi_item(_item, path, _frame), do: ["#{path} must be an object"]

  defp optional_text(map, key, path) do
    case Map.fetch(map, key) do
      :error -> []
      {:ok, value} when is_binary(value) -> []
      {:ok, _value} -> ["#{path}.#{key} must be a string"]
    end
  end

  defp kpi_aggregate(item, path) do
    case Map.fetch(item, "aggregate") do
      :error -> []
      {:ok, value} when value in @kpi_aggregates -> []
      {:ok, _value} -> ["#{path}.aggregate must be one of: #{Enum.join(@kpi_aggregates, ", ")}"]
    end
  end

  defp kpi_thresholds(item, path) do
    case Map.fetch(item, "thresholds") do
      :error ->
        []

      {:ok, band} ->
        config_errors(PanelConfig.validate_threshold_band(band), "#{path}.thresholds")
    end
  end

  # Exports write null for a part that is not set.
  defp object(panel, key), do: if(is_nil(panel[key]), do: %{}, else: panel[key])

  defp config_errors(:ok, _path), do: []
  defp config_errors({:error, reason}, path), do: ["#{path} is malformed (#{inspect(reason)})"]

  defp binding(binding, path, frame) do
    path = "#{path}.data_binding"

    case PanelConfig.validate_data_binding(binding) do
      :ok ->
        field_errors =
          for {key, field} <- binding,
              String.ends_with?(key, "_field") and field not in [nil, ""],
              error <- known_fields([field], "#{path}.#{key}", frame),
              do: error

        series_errors =
          for {item, index} <- Enum.with_index(List.wrap(binding["series_fields"])),
              error <-
                known_fields([item["field"]], "#{path}.series_fields[#{index}].field", frame),
              do: error

        field_errors ++ series_errors ++ series_time_field(binding, path)

      error ->
        config_errors(error, path)
    end
  end

  defp series_time_field(%{"series_fields" => [_ | _]} = binding, path) do
    case binding["time_field"] do
      field when is_binary(field) and field != "" -> []
      _ -> ["#{path}.time_field is missing"]
    end
  end

  defp series_time_field(_binding, _path), do: []
end
