defmodule ServiceRadar.NetworkConfig.ChasmVariables do
  @moduledoc """
  Typed variable schema validation, `$var` template reference checking, and
  plain/secret runtime variable splitting for NCM Command Scripts and
  Diagnostics.
  """

  @supported_types ~w(string integer boolean ipv4 cidr)
  @reserved_variable_names MapSet.new(~w(username password privatekey enablepassword))
  @var_pattern ~r/\$([A-Za-z_][A-Za-z0-9_]*)/

  @spec var_pattern() :: Regex.t()
  def var_pattern, do: @var_pattern

  @doc "Validate typed variable definitions before saving a Script or Diagnostic."
  @spec validate_variable_definitions(term()) :: :ok | {:error, [String.t()]}
  def validate_variable_definitions(defs) when is_list(defs) do
    {errors, _seen} =
      Enum.reduce(defs, {[], MapSet.new()}, fn raw_def, {acc, seen} ->
        case validate_single_def(raw_def, seen) do
          {:ok, name} -> {acc, MapSet.put(seen, name)}
          {:error, msg} -> {[msg | acc], seen}
        end
      end)

    case Enum.reverse(errors) do
      [] -> :ok
      errs -> {:error, errs}
    end
  end

  def validate_variable_definitions(_), do: {:error, ["variables must be a list"]}

  @doc "Return undeclared `$var` references found in `cli_template`."
  @spec validate_template_references(String.t(), [map()]) :: :ok | {:error, [String.t()]}
  def validate_template_references(cli_template, var_defs)
      when is_binary(cli_template) and is_list(var_defs) do
    declared =
      var_defs
      |> Enum.map(&fetch_field(&1, "name", nil))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    missing =
      @var_pattern
      |> Regex.scan(cli_template, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(declared, &1))

    case missing do
      [] -> :ok
      names -> {:error, Enum.map(names, &"template references undeclared variable '$#{&1}'")}
    end
  end

  @doc "Validate typed variable definitions and split runtime values into plain vs secret maps."
  @spec validate_and_split_variables([map()], map()) ::
          {:ok, %{variables: map(), secret_variables: map()}} | {:error, [String.t()]}
  def validate_and_split_variables(defs, supplied_values)
      when is_list(defs) and is_map(supplied_values) do
    with :ok <- validate_variable_definitions(defs) do
      {vars, secrets, errors} =
        Enum.reduce(defs, {%{}, %{}, []}, fn raw_def, {v_acc, s_acc, e_acc} ->
          name = fetch_field(raw_def, "name", nil)
          type = fetch_field(raw_def, "type", "string")
          required? = fetch_field(raw_def, "required", false) == true
          secret? = fetch_field(raw_def, "secret", false) == true
          default = fetch_field(raw_def, "default", :missing)

          value =
            case fetch_supplied(supplied_values, name) do
              {:ok, supplied} when not is_nil(supplied) and supplied != "" ->
                supplied

              _ ->
                if default == :missing, do: nil, else: default
            end

          cond do
            required? and (is_nil(value) or value == "") ->
              {v_acc, s_acc, ["required variable '#{name}' is missing" | e_acc]}

            is_nil(value) ->
              {v_acc, s_acc, e_acc}

            not valid_value?(type, value) ->
              {v_acc, s_acc, ["variable '#{name}' does not match type '#{type}'" | e_acc]}

            contains_line_break?(value) ->
              {v_acc, s_acc, ["variable '#{name}' must not contain line breaks" | e_acc]}

            not matches_regex?(fetch_field(raw_def, "regex", nil), value) ->
              {v_acc, s_acc, ["variable '#{name}' does not match regex" | e_acc]}

            secret? ->
              {v_acc, Map.put(s_acc, name, to_string(value)), e_acc}

            true ->
              {Map.put(v_acc, name, to_string(value)), s_acc, e_acc}
          end
        end)

      case Enum.reverse(errors) do
        [] -> {:ok, %{variables: vars, secret_variables: secrets}}
        errs -> {:error, errs}
      end
    end
  end

  @spec sample_value_for_type(String.t()) :: String.t()
  def sample_value_for_type("integer"), do: "1"
  def sample_value_for_type("boolean"), do: "true"
  def sample_value_for_type("ipv4"), do: "192.0.2.1"
  def sample_value_for_type("cidr"), do: "192.0.2.0/24"
  def sample_value_for_type(_), do: "sample"

  @spec fetch_field(map(), String.t(), term()) :: term()
  def fetch_field(map, key, default) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, val} ->
        val

      :error ->
        case safe_atom(key) do
          nil -> default
          atom -> Map.get(map, atom, default)
        end
    end
  end

  defp validate_single_def(raw_def, seen) when is_map(raw_def) do
    name = fetch_field(raw_def, "name", nil)
    type = fetch_field(raw_def, "type", "string")
    required_val = fetch_field(raw_def, "required", :missing)
    secret_val = fetch_field(raw_def, "secret", :missing)
    secret? = secret_val == true
    default = fetch_field(raw_def, "default", :missing)
    regex_val = fetch_field(raw_def, "regex", :missing)

    cond do
      not is_binary(name) or String.trim(name) == "" ->
        {:error, "variable definition is missing name"}

      not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name) ->
        {:error, "variable '#{name}' has invalid identifier name"}

      MapSet.member?(@reserved_variable_names, String.downcase(name)) ->
        {:error, "variable '#{name}' uses a reserved collector credential name"}

      MapSet.member?(seen, name) ->
        {:error, "duplicate variable definition '#{name}'"}

      required_val != :missing and not is_boolean(required_val) ->
        {:error, "variable '#{name}' required flag must be a boolean"}

      secret_val != :missing and not is_boolean(secret_val) ->
        {:error, "variable '#{name}' secret flag must be a boolean"}

      type not in @supported_types ->
        {:error, "variable '#{name}' has unsupported type '#{inspect(type)}'"}

      secret? and default not in [:missing, nil, ""] ->
        {:error, "secret variable '#{name}' must not define a plaintext default"}

      default not in [:missing, nil] and not valid_value?(type, default) ->
        {:error, "variable '#{name}' default does not match type '#{type}'"}

      default not in [:missing, nil] and contains_line_break?(default) ->
        {:error, "variable '#{name}' default must not contain line breaks"}

      true ->
        validate_def_regex_and_default(name, regex_val, default)
    end
  end

  defp validate_single_def(_, _seen), do: {:error, "variable definition must be an object"}

  defp validate_def_regex_and_default(name, regex_val, _default)
       when regex_val in [:missing, nil], do: {:ok, name}

  defp validate_def_regex_and_default(name, regex_val, _default) when not is_binary(regex_val) do
    {:error, "variable '#{name}' regex must be a string"}
  end

  defp validate_def_regex_and_default(name, "", _default) do
    {:error, "variable '#{name}' regex must be a non-empty string"}
  end

  defp validate_def_regex_and_default(name, regex_val, default) do
    case Regex.compile(regex_val) do
      {:ok, compiled} ->
        if default not in [:missing, nil] and not Regex.match?(compiled, to_string(default)) do
          {:error, "variable '#{name}' default does not match regex"}
        else
          {:ok, name}
        end

      {:error, {reason, _pos}} ->
        {:error, "variable '#{name}' has invalid regex: #{reason}"}
    end
  end

  defp matches_regex?(nil, _value), do: true
  defp matches_regex?(:missing, _value), do: true

  defp matches_regex?(pattern, value) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, compiled} -> Regex.match?(compiled, to_string(value))
      {:error, _} -> false
    end
  end

  defp matches_regex?(_, _value), do: false

  defp valid_value?("string", v), do: is_binary(v) or is_number(v)
  defp valid_value?("boolean", v), do: is_boolean(v) or v in ["true", "false"]
  defp valid_value?("integer", v) when is_integer(v), do: true

  defp valid_value?("integer", v) when is_binary(v) do
    match?({_, ""}, Integer.parse(String.trim(v)))
  end

  defp valid_value?("integer", _), do: false

  defp valid_value?("ipv4", v) when is_binary(v) do
    match?({:ok, _}, :inet.parse_ipv4strict_address(String.to_charlist(String.trim(v))))
  end

  defp valid_value?("ipv4", _), do: false

  defp valid_value?("cidr", v) when is_binary(v) do
    case String.split(String.trim(v), "/", parts: 2) do
      [ip, bits_str] ->
        with {:ok, _} <- :inet.parse_ipv4strict_address(String.to_charlist(ip)),
             {bits, ""} <- Integer.parse(bits_str),
             true <- bits >= 0 and bits <= 32 do
          true
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  defp valid_value?("cidr", _), do: false

  defp contains_line_break?(val) when is_binary(val), do: String.contains?(val, ["\n", "\r"])
  defp contains_line_break?(_), do: false

  defp fetch_supplied(map, name) when is_map(map) and is_binary(name) do
    case Map.fetch(map, name) do
      {:ok, val} ->
        {:ok, val}

      :error ->
        case safe_atom(name) do
          nil -> :error
          atom -> Map.fetch(map, atom)
        end
    end
  end

  defp safe_atom(str) when is_binary(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end
end
