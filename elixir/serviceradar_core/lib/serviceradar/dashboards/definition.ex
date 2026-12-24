defmodule ServiceRadar.Dashboards.Definition do
  @moduledoc """
  Validates a declarative dashboard definition.

  A definition is a plain decoded JSON map describing one authored dashboard and
  its panels. It is the portable form: the product ships its built-in dashboards
  as definitions, and an operator can export a dashboard they built in the builder
  to the same shape and import it elsewhere.

  ## Why validation lives here and not in the tests

  Every rule below was, at some point, only asserted by a test that recomputed the
  rule itself -- which is not a check, because the test and the code could drift
  and the test would still pass. Validation is production behaviour: the loader
  refuses a bad definition and names the file and field. Tests then exercise THIS
  function rather than restating its logic.

  ## The rules, and what each one prevents

    * `slug` must follow the builder's slug grammar. A definition can arrive from
      an operator-nominated repository or an upload, and its slug becomes a route
      alias, so it is held to the same rule as a slug typed into the builder.
    * `version` must be present and known. An unrecognised version is a refusal,
      never a skip: a definition the loader silently ignores is indistinguishable
      from one that was never shipped.
    * Every panel must declare a grid `layout`. An omitted layout is not "let the
      renderer choose" -- `LayoutHelpers.panel_grid_style/2` defaults a missing one
      to x=0, y=0, w=12, h=4, so panels that all omit it land in the same cell and
      only one is visible. That shipped, and read as a renderer bug.
    * Panels must not overlap, for the same reason.
    * `visual_type` must be one the resource accepts, or the create fails at
      import time rather than at validation time.
    * A data binding's `*_field` entries must name a field the panel's own query
      actually selects, when the query projects its fields with a `stats:`
      token (not a longer key such as `rollup_stats:`). A
      binding naming something absent renders an empty panel with no error. An
      empty or null entry names nothing and is not checked, as in the builder. A
      query without `stats:` returns the entity's own columns, which its text
      does not name, and entries that are not fields (`dataset`, `aggregate`,
      `empty_value`) are not checked. A catalog transfer skips this check: it
      carries dashboards the product already stored, whatever their queries.
    * Optional attributes must have the type the resource stores, so an import
      is refused before its first write rather than failing midway. A binding
      `*_field` entry is a field name, null or empty; a variable's options,
      default and label are scalars, which is what the dashboard renders; and
      `data_binding`, `display_config` and `visual_config` follow the builder's
      shape rules (`PanelConfig`).
  """

  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.Dashboards.PanelConfig

  @supported_versions [1]
  @grid_columns 12
  @slug_pattern ~r/^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/

  # A `time:<duration>` group dimension projects its bucket under this key. The
  # compiler produces it, so it never appears in the query text.
  @implicit_bucket_field "bucket"

  @type t :: %{
          version: pos_integer(),
          slug: String.t(),
          title: String.t(),
          description: String.t() | nil,
          default_time_range: String.t() | nil,
          metadata: map(),
          variables: map(),
          panels: [map()]
        }

  @doc "Versions this loader understands."
  @spec supported_versions() :: [pos_integer()]
  def supported_versions, do: @supported_versions

  @doc "Whether `slug` follows the dashboard slug grammar."
  @spec valid_slug?(term()) :: boolean()
  def valid_slug?(slug) when is_binary(slug), do: Regex.match?(@slug_pattern, slug)
  def valid_slug?(_slug), do: false

  @doc "Visual types the panel resource will accept."
  @spec allowed_visual_types() :: [atom()]
  def allowed_visual_types do
    DashboardPanel
    |> Ash.Resource.Info.attribute(:visual_type)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
  end

  @doc """
  Whether a stored source query is usable: the dashboard editor loads exactly
  these and discards the rest, so a panel can only be linked to one of them.
  """
  @spec stored_source?(term()) :: boolean()
  def stored_source?(source) when is_map(source) do
    is_binary(source["id"]) and is_binary(source["name"]) and is_binary(source["srql_query"]) and
      is_list(source["fields"]) and is_list(source["compatible_visuals"]) and
      is_list(source["outputs"])
  end

  def stored_source?(_source), do: false

  @doc "Ids of the usable source queries in dashboard metadata, in stored order."
  @spec usable_source_ids(term()) :: [String.t()]
  def usable_source_ids(%{"source_queries" => sources}) when is_list(sources),
    do: for(source <- sources, stored_source?(source), do: source["id"])

  def usable_source_ids(_metadata), do: []

  @doc """
  Validates a decoded definition map.

  `source` names where it came from, so an error can point at a file.

  Options: `catalog: true` accepts any layout the product can store,
  including a missing, empty or partial one and panels that share grid cells
  or reach past the grid, all of which the renderer fills in or clamps; its
  `x`, `y`, `w` and `h` must still be integers when present, which the panel
  editor requires as well (`PanelConfig.validate_layout/1`). A
  catalog transfer carries dashboards as stored and must reproduce their
  layouts exactly; a shipped or uploaded definition file keeps the strict grid
  checks. For the same reason catalog mode does not judge whether a binding's
  fields are selected by the panel's query; the binding type checks remain.
  In catalog mode a panel's `source_query_id`, when present, must name a
  usable source query (`stored_source?/1`) in the same definition's
  metadata, and no two usable source queries may share an id; the link is kept
  as the panel's source linkage. Without the option it is ignored.
  """
  @spec validate(map(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def validate(raw, source, opts \\ [])

  def validate(raw, source, opts) when is_map(raw) do
    with :ok <- validate_version(raw, source),
         {:ok, slug} <- required_string(raw, "slug", source),
         :ok <- validate_slug(slug, source),
         {:ok, title} <- required_string(raw, "title", source),
         :ok <- optional_type(raw, "description", :string, source),
         :ok <- optional_type(raw, "default_time_range", :string, source),
         :ok <- optional_type(raw, "metadata", :object, source),
         :ok <- optional_type(raw, "variables", :object, source),
         :ok <- validate_variables(Map.get(raw, "variables") || %{}, source),
         {:ok, panels} <- validate_panels(raw, source, opts) do
      {:ok,
       %{
         version: raw["version"],
         slug: slug,
         title: title,
         description: raw["description"],
         default_time_range: raw["default_time_range"],
         metadata: Map.get(raw, "metadata") || %{},
         variables: Map.get(raw, "variables") || %{},
         panels: panels
       }}
    end
  end

  def validate(_raw, source, _opts), do: {:error, "#{source}: definition must be a JSON object"}

  defp validate_version(%{"version" => version}, source) when is_integer(version) do
    if version in @supported_versions do
      :ok
    else
      {:error,
       "#{source}: unsupported definition version #{version}; " <>
         "this build understands #{inspect(@supported_versions)}"}
    end
  end

  defp validate_version(_raw, source),
    do: {:error, "#{source}: missing required integer \"version\""}

  defp optional_type(raw, key, type, source) do
    value = Map.get(raw, key)

    if is_nil(value) or (type == :string and is_binary(value)) or
         (type == :object and is_map(value)),
       do: :ok,
       else:
         {:error,
          "#{source}: #{inspect(key)} must be #{if type == :string, do: "a string", else: "a JSON object"}"}
  end

  defp validate_slug(slug, source) do
    if valid_slug?(slug) do
      :ok
    else
      {:error,
       "#{source}: slug #{inspect(slug)} must start with a lowercase letter and use only " <>
         "lowercase letters, numbers, and single dashes"}
    end
  end

  defp required_string(raw, key, source) do
    case Map.get(raw, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "#{source}: missing required non-empty string #{inspect(key)}"}
    end
  end

  defp validate_panels(%{"panels" => panels} = raw, source, opts)
       when is_list(panels) and panels != [] do
    with {:ok, source_ids} <- linkable_source_ids(raw, source, opts) do
      validate_panel_list(panels, source, opts, source_ids)
    end
  end

  defp validate_panels(_raw, source, _opts),
    do: {:error, "#{source}: \"panels\" must be a non-empty array"}

  defp validate_panel_list(panels, source, opts, source_ids) do
    panels
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {panel, index}, {:ok, acc} ->
      case validate_panel(panel, index, source, opts, source_ids) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, validated} ->
        validated = Enum.reverse(validated)

        if catalog?(opts) do
          {:ok, validated}
        else
          with :ok <- refute_overlap(validated, source), do: {:ok, validated}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp catalog?(opts), do: Keyword.get(opts, :catalog, false)

  defp linkable_source_ids(raw, source, opts) do
    if catalog?(opts) do
      ids = usable_source_ids(Map.get(raw, "metadata"))

      case ids -- Enum.uniq(ids) do
        [] -> {:ok, ids}
        [id | _] -> {:error, "#{source}: source query id #{inspect(id)} appears more than once"}
      end
    else
      {:ok, false}
    end
  end

  defp source_link(_panel, false, _where), do: {:ok, nil}

  defp source_link(panel, source_ids, where) do
    case Map.get(panel, "source_query_id") do
      nil ->
        {:ok, %{}}

      id when is_binary(id) ->
        if id in source_ids, do: {:ok, %{"source_query_id" => id}}, else: unlinked(id, where)

      id ->
        unlinked(id, where)
    end
  end

  defp unlinked(id, where),
    do:
      {:error, "#{where}: source_query_id #{inspect(id)} names no source query of this dashboard"}

  defp validate_panel(panel, index, source, opts, source_ids) when is_map(panel) do
    where = "#{source} panel #{index}"

    with {:ok, title} <- required_string(panel, "title", where),
         {:ok, query} <- required_string(panel, "srql_query", where),
         {:ok, visual} <- validate_visual_type(panel, where),
         {:ok, layout} <- validate_layout(panel, where, catalog?(opts)),
         {:ok, metadata} <- source_link(panel, source_ids, where),
         :ok <- optional_type(panel, "display_config", :object, where),
         :ok <- optional_type(panel, "visual_config", :object, where),
         :ok <-
           panel_config(
             &PanelConfig.validate_display_config/2,
             panel["display_config"],
             "display_config",
             where
           ),
         :ok <-
           panel_config(
             &PanelConfig.validate_visual_config/2,
             panel["visual_config"],
             "visual_config",
             where
           ),
         :ok <- visual_options(visual, query, panel["visual_config"], where),
         :ok <- validate_position(Map.get(panel, "position"), where),
         binding = if(is_nil(panel["data_binding"]), do: %{}, else: panel["data_binding"]),
         :ok <- panel_config(&binding_shape/2, binding, "data_binding", where),
         :ok <- validate_binding(binding, query, where, catalog?(opts)) do
      validated = %{
        title: title,
        srql_query: query,
        visual_type: visual,
        data_binding: binding,
        display_config: Map.get(panel, "display_config") || %{},
        visual_config: Map.get(panel, "visual_config") || %{},
        layout: layout,
        position: Map.get(panel, "position") || index
      }

      {:ok, if(metadata, do: Map.put(validated, :metadata, metadata), else: validated)}
    end
  end

  defp validate_panel(_panel, index, source, _opts, _source_ids),
    do: {:error, "#{source} panel #{index}: must be a JSON object"}

  # Compares string forms rather than converting input to an atom, so an unknown
  # visual type cannot create one.
  defp validate_visual_type(panel, where) do
    raw = Map.get(panel, "visual_type")

    case Enum.find(allowed_visual_types(), fn allowed -> to_string(allowed) == raw end) do
      nil ->
        {:error,
         "#{where}: visual_type #{inspect(raw)} is not accepted by the panel resource; " <>
           "allowed: #{Enum.map_join(allowed_visual_types(), ", ", &to_string/1)}"}

      atom ->
        {:ok, atom}
    end
  end

  defp validate_layout(panel, where, catalog?) do
    layout = Map.get(panel, "layout")

    case PanelConfig.validate_layout(layout) do
      {:error, reason} -> {:error, "#{where}: layout is malformed (#{inspect(reason)})"}
      :ok when catalog? -> {:ok, layout || %{}}
      :ok -> grid_layout(layout, where)
    end
  end

  defp grid_layout(layout, where) do
    cond do
      not is_map(layout) or layout == %{} ->
        {:error,
         "#{where}: missing \"layout\". Panels without one all default to the same " <>
           "grid cell and only one renders."}

      not Enum.all?(~w(x y w h), &is_integer(Map.get(layout, &1))) ->
        {:error, "#{where}: layout needs integer x, y, w and h"}

      layout["x"] < 0 or layout["x"] > @grid_columns - 1 ->
        {:error, "#{where}: layout x must be within the #{@grid_columns}-column grid"}

      layout["w"] < 1 or layout["x"] + layout["w"] > @grid_columns ->
        {:error, "#{where}: layout overflows the #{@grid_columns}-column grid"}

      layout["y"] < 0 or layout["h"] < 1 ->
        {:error, "#{where}: layout y and h must be non-negative and h at least 1"}

      true ->
        {:ok, layout}
    end
  end

  defp binding_shape(binding, _fields), do: PanelConfig.validate_data_binding(binding)

  defp panel_config(_validate, nil, _key, _where), do: :ok

  defp panel_config(validate, config, key, where) do
    case validate.(config, :any) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{where}: #{key} is malformed (#{inspect(reason)})"}
    end
  end

  defp visual_options(visual, query, config, where) do
    case PanelConfig.validate_visual_options(visual, query, config || %{}) do
      :ok -> :ok
      {:error, message} -> {:error, "#{where}: #{message}"}
    end
  end

  defp validate_position(position, _where)
       when is_nil(position) or (is_integer(position) and position >= 0), do: :ok

  defp validate_position(_position, where),
    do: {:error, "#{where}: position must be a non-negative integer"}

  defp validate_binding(_binding, _query, _where, true), do: :ok

  defp validate_binding(binding, query, where, false) when is_map(binding) do
    binding
    |> Enum.filter(fn {key, field} ->
      String.ends_with?(to_string(key), "_field") and projects_fields?(query) and is_binary(field) and
        field != ""
    end)
    |> Enum.reject(fn {_key, field} -> selects_field?(query, field) end)
    |> case do
      [] ->
        :ok

      [{key, field} | _] ->
        {:error,
         "#{where}: binding #{inspect(key)} names #{inspect(field)}, which the panel's " <>
           "query does not select: #{query}"}
    end
  end

  defp validate_variables(variables, source) do
    case Enum.find(variables, fn {_name, config} -> not valid_variable?(config) end) do
      nil ->
        :ok

      {name, _config} ->
        {:error, "#{source}: variable #{inspect(name)} needs scalar options, default and label"}
    end
  end

  @doc "Whether a variable's options, default and label are scalars, which is what a dashboard renders."
  @spec valid_variable?(term()) :: boolean()
  def valid_variable?(config) when is_map(config) do
    Enum.all?(List.wrap(Map.get(config, "options")), &scalar?/1) and
      scalar?(Map.get(config, "default")) and
      scalar?(Map.get(config, "label"))
  end

  def valid_variable?(_config), do: true

  defp scalar?(value),
    do: is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value)

  defp projects_fields?(query), do: Regex.match?(~r/(?:^|\s)stats:/, query)

  @doc """
  Whether an SRQL query selects `field`, as a stats alias, a group dimension, or
  the implicit time bucket.

  Public because it is the rule a definition is judged by; tests exercise it
  directly rather than reimplementing it.
  """
  @spec selects_field?(String.t(), String.t()) :: boolean()
  def selects_field?(query, field) when is_binary(query) and is_binary(field) do
    Regex.match?(~r/ as #{Regex.escape(field)}(?!\w)/, query) or
      field in group_dimensions(query) or
      (field == @implicit_bucket_field and String.contains?(query, "by time:"))
  end

  def selects_field?(_query, _field), do: false

  # A multi-aggregation stats expression is quoted, so the `by` clause can end at
  # a closing quote rather than at whitespace:
  #
  #     stats:"loss_ratio(sent, received) as loss, count() as n by hop_number" sort:...
  #
  # Splitting on whitespace alone yields `hop_number"` and the dimension fails to
  # match a binding that names it. Real shipped data caught this, not a test.
  defp group_dimensions(query) do
    case :binary.split(query, " by ") do
      [_, after_by] ->
        after_by
        |> String.split(~r/ sort:| limit:/, parts: 2)
        |> hd()
        |> String.split([" ", ","], trim: true)
        |> Enum.map(&String.trim(&1, "\""))
        |> Enum.map(&String.trim(&1, "'"))
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  defp refute_overlap(panels, source) do
    cells =
      Enum.flat_map(panels, fn panel ->
        l = panel.layout

        for cx <- l["x"]..(l["x"] + l["w"] - 1),
            cy <- l["y"]..(l["y"] + l["h"] - 1),
            do: {cx, cy}
      end)

    if length(Enum.uniq(cells)) == length(cells) do
      :ok
    else
      {:error, "#{source}: panels overlap in the grid, so at least one would be hidden"}
    end
  end
end
