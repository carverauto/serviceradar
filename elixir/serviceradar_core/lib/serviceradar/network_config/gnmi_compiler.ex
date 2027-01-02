defmodule ServiceRadar.NetworkConfig.GnmiCompiler do
  @moduledoc """
  Validates, compiles, previews, and derives origin-aware rollback operations
  for gNMI / OpenConfig / YANG `SetRequest` (`JSON_IETF`) scripts and `Get`
  diagnostics.

  Enforces static `origin`, static YANG element names, static JSON object keys,
  typed JSON leaf interpolation, and strict gNMI path key escaping.
  """

  alias ServiceRadar.NetworkConfig.ChasmVariables
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.GnmiRollback

  @supported_ops ~w(update replace delete)
  @supported_set_encodings ~w(json_ietf)
  @whole_var_regex ~r/\A\$([A-Za-z_][A-Za-z0-9_]*)\z/
  @redacted "[REDACTED]"

  @doc "Validate `gnmi_operations` definitions against declared variable definitions."
  @spec validate_operations(term(), [map()]) :: :ok | {:error, [String.t()]}
  def validate_operations(ops, var_defs) when is_list(ops) and ops != [] and is_list(var_defs) do
    declared = declared_var_set(var_defs)
    secrets = secret_var_set(var_defs)

    errors =
      ops
      |> Enum.with_index()
      |> Enum.flat_map(fn {op, idx} -> validate_single_operation(op, idx, declared, secrets) end)

    if errors == [], do: :ok, else: {:error, errors}
  end

  def validate_operations([], _var_defs),
    do: {:error, ["at least one gnmi operation is required for gnmi_set and dual scripts"]}

  def validate_operations(_, _var_defs),
    do: {:error, ["gnmi_operations must be a non-empty list"]}

  @doc "Validate gNMI diagnostic `origin` and `gnmi_paths` against declared variable definitions."
  @spec validate_diagnostic_paths(term(), term(), [map()]) :: :ok | {:error, [String.t()]}
  def validate_diagnostic_paths(origin, paths, var_defs)
      when is_list(paths) and paths != [] and is_list(var_defs) do
    declared = declared_var_set(var_defs)
    secrets = secret_var_set(var_defs)

    origin_errs =
      case GnmiPath.validate_origin(origin) do
        :ok -> []
        {:error, msg} -> ["gnmi_origin: #{msg}"]
      end

    path_errs =
      paths
      |> Enum.with_index()
      |> Enum.flat_map(fn {p, idx} ->
        validate_path_template(p, "gnmi_paths[#{idx}]", declared, secrets)
      end)

    case origin_errs ++ path_errs do
      [] -> :ok
      errs -> {:error, errs}
    end
  end

  def validate_diagnostic_paths(_origin, [], _var_defs),
    do: {:error, ["at least one gnmi_path is required for gnmi_get and dual diagnostics"]}

  def validate_diagnostic_paths(_origin, _, _var_defs),
    do: {:error, ["gnmi_paths must be a non-empty list"]}

  @doc """
  Compile gNMI diagnostic paths with runtime `supplied_values`, escaping path
  keys and redacting secret runtime variables when `redact_secrets?: true`.
  """
  @spec compile_diagnostic_paths(String.t(), [String.t()], [map()], map(), keyword()) ::
          {:ok,
           %{
             origin: String.t(),
             paths: [String.t()],
             scope_paths: [map()],
             variables: map(),
             secret_variables: map()
           }}
          | {:error, [String.t()]}
  def compile_diagnostic_paths(origin, paths, var_defs, supplied_values \\ %{}, opts \\ [])
      when is_list(paths) and is_list(var_defs) and is_map(supplied_values) do
    redact? = Keyword.get(opts, :redact_secrets?, false)
    secret_names = secret_var_set(var_defs)

    with :ok <- validate_diagnostic_paths(origin, paths, var_defs),
         {:ok, split} <- ChasmVariables.validate_and_split_variables(var_defs, supplied_values) do
      paths
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {raw_path, idx}, {:ok, acc} ->
        case interpolate_path(raw_path, split.variables, secret_names) do
          {:ok, compiled} -> {:cont, {:ok, [compiled | acc]}}
          {:error, reason} -> {:halt, {:error, ["gnmi_paths[#{idx}]: #{reason}"]}}
        end
      end)
      |> case do
        {:ok, compiled} ->
          ordered = Enum.reverse(compiled)
          out_secrets = if redact?, do: %{}, else: split.secret_variables
          resolved_origin = GnmiPath.resolve_origin(origin, "openconfig")

          {:ok,
           %{
             origin: resolved_origin,
             paths: ordered,
             scope_paths: Enum.map(ordered, &%{"origin" => resolved_origin, "path" => &1}),
             variables: split.variables,
             secret_variables: out_secrets
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc "Derive origin and path pairs for rollback using only non-secret variables."
  @spec derive_rollback_targets([map()], [map()], map()) ::
          {:ok, [map()]} | {:error, [String.t()]}
  def derive_rollback_targets(ops, var_defs, non_secret_values \\ %{})
      when is_list(ops) and is_list(var_defs) and is_map(non_secret_values) do
    secret_names = secret_var_set(var_defs)

    non_secret_defs =
      Enum.reject(var_defs, &(ChasmVariables.fetch_field(&1, "secret", false) == true))

    with :ok <- validate_operations(ops, var_defs),
         {:ok, split} <-
           ChasmVariables.validate_and_split_variables(non_secret_defs, non_secret_values) do
      ops
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {raw_op, idx}, {:ok, acc} ->
        origin = GnmiPath.fetch_origin(raw_op, "origin", "openconfig")
        path_tpl = ChasmVariables.fetch_field(raw_op, "path", "")

        with :ok <- GnmiPath.validate_origin(origin),
             {:ok, path} <- interpolate_path(path_tpl, split.variables, secret_names) do
          {:cont, {:ok, [%{"origin" => origin, "path" => path} | acc]}}
        else
          {:error, reason} -> {:halt, {:error, ["gnmi_operations[#{idx}]: #{reason}"]}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Compile runtime values into JSON_IETF operations for serviceradar-ncm-chasm."
  @spec compile_operations([map()], [map()], map(), keyword()) ::
          {:ok,
           %{
             operations: [map()],
             rollback_paths: [map()],
             variables: map(),
             secret_variables: map()
           }}
          | {:error, [String.t()]}
  def compile_operations(ops, var_defs, supplied_values \\ %{}, opts \\ [])
      when is_list(ops) and is_list(var_defs) and is_map(supplied_values) do
    redact? = Keyword.get(opts, :redact_secrets?, false)

    with :ok <- validate_operations(ops, var_defs),
         {:ok, split} <- ChasmVariables.validate_and_split_variables(var_defs, supplied_values) do
      type_map =
        Map.new(var_defs, fn def_map ->
          {ChasmVariables.fetch_field(def_map, "name", nil),
           ChasmVariables.fetch_field(def_map, "type", "string")}
        end)

      secret_names = secret_var_set(var_defs)

      value_map =
        if redact? do
          redacted_secrets = Map.new(split.secret_variables, fn {k, _v} -> {k, @redacted} end)
          Map.merge(split.variables, redacted_secrets)
        else
          Map.merge(split.variables, split.secret_variables)
        end

      compile_all_ops(ops, value_map, type_map, secret_names, split, redact?)
    end
  end

  @doc """
  Derive origin-aware atomic rollback `SetRequest` operations from a pre-backup
  `serviceradar.gnmi_config_snapshot.v1` envelope (or raw JSON_IETF map) and
  `rollback_targets` (`[%{"origin" => ..., "path" => ...}]` or path strings).
  """
  defdelegate derive_rollback_operations(
                pre_body,
                rollback_targets,
                default_origin \\ "openconfig"
              ),
              to: GnmiRollback

  defp compile_all_ops(ops, value_map, type_map, secret_names, split, redact?) do
    ops
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], []}, fn {raw_op, idx}, {:ok, acc, targets} ->
      op = ChasmVariables.fetch_field(raw_op, "op", nil)
      origin = GnmiPath.fetch_origin(raw_op, "origin", "openconfig")
      path_tpl = ChasmVariables.fetch_field(raw_op, "path", "")
      encoding = ChasmVariables.fetch_field(raw_op, "encoding", "json_ietf") || "json_ietf"
      value_tpl = ChasmVariables.fetch_field(raw_op, "value_template", nil)

      with :ok <- GnmiPath.validate_origin(origin),
           true <-
             encoding in @supported_set_encodings ||
               {:error, "unsupported encoding '#{encoding}'"},
           {:ok, path} <- interpolate_path(path_tpl, value_map, secret_names),
           {:ok, compiled_val} <- compile_value(op, value_tpl, value_map, type_map, redact?) do
        entry =
          maybe_put_value(
            %{"op" => op, "origin" => origin, "path" => path, "encoding" => encoding},
            op,
            compiled_val
          )

        target = %{"origin" => origin, "path" => path}
        {:cont, {:ok, [entry | acc], [target | targets]}}
      else
        {:error, reason} -> {:halt, {:error, ["gnmi_operations[#{idx}]: #{reason}"]}}
      end
    end)
    |> case do
      {:ok, compiled, targets} ->
        out_secrets = if redact?, do: %{}, else: split.secret_variables

        {:ok,
         %{
           operations: Enum.reverse(compiled),
           rollback_paths: targets |> Enum.reverse() |> Enum.uniq(),
           variables: split.variables,
           secret_variables: out_secrets
         }}

      {:error, _} = err ->
        err
    end
  end

  defp maybe_put_value(entry, "delete", _val), do: entry
  defp maybe_put_value(entry, _op, val), do: Map.put(entry, "value_json", val)

  defp compile_value("delete", _tpl, _values, _types, _redact?), do: {:ok, nil}

  defp compile_value(_op, tpl, values, types, redact?) do
    with {:ok, interpolated} <- interpolate_json_node(tpl, values, types, redact?) do
      case Jason.encode(interpolated) do
        {:ok, _} -> {:ok, interpolated}
        {:error, reason} -> {:error, "value is not valid JSON: #{Exception.message(reason)}"}
      end
    end
  end

  defp interpolate_json_node(value, values, types, redact?) when is_map(value) do
    Enum.reduce_while(value, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      key_str = to_string(k)

      if Regex.match?(ChasmVariables.var_pattern(), key_str) do
        {:halt, {:error, "JSON object keys must be static literals: '#{key_str}'"}}
      else
        case interpolate_json_node(v, values, types, redact?) do
          {:ok, iv} -> {:cont, {:ok, Map.put(acc, key_str, iv)}}
          {:error, _} = err -> {:halt, err}
        end
      end
    end)
  end

  defp interpolate_json_node(value, values, types, redact?) when is_list(value) do
    value
    |> Enum.reduce_while({:ok, []}, fn elem, {:ok, acc} ->
      case interpolate_json_node(elem, values, types, redact?) do
        {:ok, ie} -> {:cont, {:ok, [ie | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp interpolate_json_node(value, values, types, redact?) when is_binary(value) do
    case Regex.run(@whole_var_regex, value, capture: :all_but_first) do
      [var_name] ->
        case Map.fetch(values, var_name) do
          {:ok, @redacted} when redact? -> {:ok, @redacted}
          {:ok, raw} -> coerce_typed_value(raw, Map.get(types, var_name, "string"))
          :error -> {:error, "missing runtime value for '$#{var_name}'"}
        end

      nil ->
        interpolate_string_leaf(value, values)
    end
  end

  defp interpolate_json_node(value, _values, _types, _redact?)
       when is_number(value) or is_boolean(value) or is_nil(value), do: {:ok, value}

  defp interpolate_json_node(_, _values, _types, _redact?),
    do: {:error, "unsupported value_template node"}

  defp interpolate_string_leaf(text, values) do
    pattern = ChasmVariables.var_pattern()
    refs = pattern |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

    case Enum.find(refs, &(not Map.has_key?(values, &1))) do
      nil ->
        {:ok, Regex.replace(pattern, text, fn _, name -> to_string(Map.fetch!(values, name)) end)}

      missing ->
        {:error, "missing runtime value for '$#{missing}'"}
    end
  end

  defp coerce_typed_value(raw, "integer") do
    case Integer.parse(String.trim(to_string(raw))) do
      {n, ""} -> {:ok, n}
      _ -> {:error, "expected integer value"}
    end
  end

  defp coerce_typed_value(raw, "boolean") do
    case raw do
      true -> {:ok, true}
      "true" -> {:ok, true}
      false -> {:ok, false}
      "false" -> {:ok, false}
      _ -> {:error, "expected boolean value"}
    end
  end

  defp coerce_typed_value(raw, _string_or_ip), do: {:ok, to_string(raw)}

  defp interpolate_path(path_tpl, values, secret_names) do
    with {:ok, segments} <- GnmiPath.parse_path_segments(path_tpl) do
      segments
      |> Enum.reduce_while({:ok, []}, fn seg, {:ok, acc} ->
        case interpolate_segment(seg, values, secret_names) do
          {:ok, rendered} -> {:cont, {:ok, [rendered | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, []} -> {:ok, "/"}
        {:ok, rendered} -> {:ok, "/" <> Enum.join(Enum.reverse(rendered), "/")}
        {:error, _} = err -> err
      end
    end
  end

  defp interpolate_segment(%{name: name, keys: keys}, values, secret_names) do
    with :ok <- GnmiPath.ensure_valid_element_name(name) do
      keys
      |> Enum.reduce_while({:ok, ""}, fn {k, v}, {:ok, acc} ->
        refs = var_refs(v)

        if Enum.any?(refs, &MapSet.member?(secret_names, &1)) do
          {:halt, {:error, "secret variables are forbidden inside gNMI path keys"}}
        else
          with {:ok, iv} <- interpolate_string_leaf(v, values),
               {:ok, escaped} <- GnmiPath.escape_path_key(iv) do
            {:cont, {:ok, acc <> "[#{k}=#{escaped}]"}}
          else
            {:error, _} = err -> {:halt, err}
          end
        end
      end)
      |> case do
        {:ok, key_str} -> {:ok, name <> key_str}
        {:error, _} = err -> err
      end
    end
  end

  defp validate_single_operation(raw_op, idx, declared, secrets) when is_map(raw_op) do
    op = ChasmVariables.fetch_field(raw_op, "op", nil)
    origin = ChasmVariables.fetch_field(raw_op, "origin", "openconfig")
    path = ChasmVariables.fetch_field(raw_op, "path", nil)
    encoding = ChasmVariables.fetch_field(raw_op, "encoding", "json_ietf")
    value_tpl = ChasmVariables.fetch_field(raw_op, "value_template", :missing)
    prefix = "gnmi_operations[#{idx}]"

    errs = []

    errs =
      if op in @supported_ops,
        do: errs,
        else: ["#{prefix}: unsupported op '#{inspect(op)}'" | errs]

    errs =
      case GnmiPath.validate_origin(origin) do
        :ok -> errs
        {:error, msg} -> ["#{prefix}: #{msg}" | errs]
      end

    errs =
      if encoding in @supported_set_encodings,
        do: errs,
        else: ["#{prefix}: unsupported encoding '#{inspect(encoding)}'" | errs]

    errs = validate_path_template(path, prefix, declared, secrets) ++ errs

    errs =
      cond do
        op == "delete" -> errs
        value_tpl == :missing -> ["#{prefix}: value_template is required for #{op}" | errs]
        true -> validate_json_template(value_tpl, prefix, declared) ++ errs
      end

    Enum.reverse(errs)
  end

  defp validate_single_operation(_, idx, _declared, _secrets),
    do: ["gnmi_operations[#{idx}]: operation must be an object"]

  defp validate_path_template(path, prefix, declared, secrets) do
    case GnmiPath.parse_path_segments(path) do
      {:ok, segments} ->
        Enum.flat_map(segments, fn %{keys: keys} ->
          Enum.flat_map(keys, fn {_k, v} ->
            refs = var_refs(v)

            undeclared =
              refs
              |> Enum.reject(&MapSet.member?(declared, &1))
              |> Enum.map(&"#{prefix}: path references undeclared variable '$#{&1}'")

            secret_errs =
              refs
              |> Enum.filter(&MapSet.member?(secrets, &1))
              |> Enum.map(
                &"#{prefix}: secret variable '$#{&1}' is forbidden inside gNMI path keys"
              )

            undeclared ++ secret_errs
          end)
        end)

      {:error, msg} ->
        ["#{prefix}: #{msg}"]
    end
  end

  defp validate_json_template(val, prefix, declared) when is_map(val) do
    Enum.flat_map(val, fn {k, v} ->
      key_str = to_string(k)

      key_errs =
        if Regex.match?(ChasmVariables.var_pattern(), key_str),
          do: ["#{prefix}: JSON object keys must be static literals: '#{key_str}'"],
          else: []

      key_errs ++ validate_json_template(v, prefix, declared)
    end)
  end

  defp validate_json_template(val, prefix, declared) when is_list(val),
    do: Enum.flat_map(val, &validate_json_template(&1, prefix, declared))

  defp validate_json_template(val, prefix, declared) when is_binary(val) do
    val
    |> var_refs()
    |> Enum.reject(&MapSet.member?(declared, &1))
    |> Enum.map(&"#{prefix}: value_template references undeclared variable '$#{&1}'")
  end

  defp validate_json_template(_, _prefix, _declared), do: []

  defp declared_var_set(var_defs) do
    var_defs
    |> Enum.map(&ChasmVariables.fetch_field(&1, "name", nil))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> MapSet.new()
  end

  defp secret_var_set(var_defs) do
    var_defs
    |> Enum.filter(&(ChasmVariables.fetch_field(&1, "secret", false) == true))
    |> MapSet.new(&ChasmVariables.fetch_field(&1, "name", nil))
  end

  defp var_refs(text) when is_binary(text) do
    ChasmVariables.var_pattern()
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end
end
