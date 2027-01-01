defmodule ServiceRadar.NetworkConfig.ChasmCompiler do
  @moduledoc """
  Compiles OpenText NA-style parameterized CLI Command Scripts (`mode: "C_SEQUENCE"`)
  and read-only Diagnostics (`show ...` capture) plus typed variable definitions
  (`name`, `type`, `default`, `required`, `secret`) into vendor Chasm FSM JSON
  for the pure-Go `serviceradar-ncm-chasm` native add-on.
  """

  @vendors_json_path Path.expand(
                       "../../../../../go/cmd/serviceradar-ncm-chasm/vendors.json",
                       __DIR__
                     )
  @external_resource @vendors_json_path

  @vendor_catalog @vendors_json_path |> File.read!() |> Jason.decode!()
  @cli_error_regex Map.fetch!(@vendor_catalog, "cli_error_regex")

  @vendor_profiles (for {vendor, spec} <- Map.fetch!(@vendor_catalog, "vendors"), into: %{} do
                      exit_cmds = Map.get(spec, "exit_config", [])

                      {vendor,
                       %{
                         disable_page:
                           case Map.get(spec, "disable_page") do
                             "" -> nil
                             v -> v
                           end,
                         enter_config:
                           case Map.get(spec, "enter_config") do
                             "" -> nil
                             v -> v
                           end,
                         exit_config:
                           case exit_cmds do
                             [] -> nil
                             list -> Enum.join(list, "\n")
                           end,
                         prompt_regex: Map.fetch!(spec, "prompt_regex"),
                         config_prompt_regex: Map.fetch!(spec, "config_prompt_regex"),
                         supports_startup: Map.get(spec, "supports_startup", false) == true,
                         restore_mode: Map.get(spec, "restore_mode", "unsupported")
                       }}
                    end)

  @supported_types ~w(string integer boolean ipv4 cidr)
  @reserved_variable_names MapSet.new(~w(username password privatekey))
  @var_pattern ~r/\$([A-Za-z_][A-Za-z0-9_]*)/

  @supported_vendors @vendor_profiles |> Map.keys() |> Enum.sort()
  for_result = for {v, p} <- @vendor_profiles, p.supports_startup, do: v
  @startup_config_vendors Enum.sort(for_result)
  for_result =
    for {v, p} <- @vendor_profiles,
        p.restore_mode == "inline_override",
        do: v

  @inline_restore_vendors Enum.sort(for_result)
  for_result =
    for {v, p} <- @vendor_profiles,
        p.restore_mode == "staged_file_replace",
        do: v

  @staged_replace_vendors Enum.sort(for_result)

  @spec supported_vendors() :: [String.t()]
  def supported_vendors, do: @supported_vendors

  @spec normalize_vendor(term()) :: String.t() | term()
  def normalize_vendor(vendor) when is_binary(vendor),
    do: vendor |> String.trim() |> String.downcase()

  def normalize_vendor(other), do: other

  @spec normalize_vendor_list(term()) :: list() | term()
  def normalize_vendor_list(list) when is_list(list) do
    list
    |> Enum.map(&normalize_vendor/1)
    |> Enum.uniq()
  end

  def normalize_vendor_list(other), do: other

  @spec supported_vendor?(term()) :: boolean()
  def supported_vendor?(vendor) when is_binary(vendor) do
    Map.has_key?(@vendor_profiles, normalize_vendor(vendor))
  end

  def supported_vendor?(_), do: false

  @spec startup_config_vendors() :: [String.t()]
  def startup_config_vendors, do: @startup_config_vendors

  @spec supports_startup_config?(term()) :: boolean()
  def supports_startup_config?(vendor) when is_binary(vendor) do
    String.downcase(String.trim(vendor)) in @startup_config_vendors
  end

  def supports_startup_config?(_), do: false

  @spec validate_restore(term(), term()) :: :ok | {:error, term()}
  def validate_restore(vendor, body) when is_binary(vendor) and is_binary(body) do
    norm = vendor |> String.trim() |> String.downcase()

    cond do
      not Map.has_key?(@vendor_profiles, norm) ->
        {:error, {:unsupported_vendor_syntax, vendor}}

      norm in @staged_replace_vendors ->
        {:error, {:restore_requires_staged_replace, norm}}

      norm not in @inline_restore_vendors ->
        {:error, {:unsupported_restore_vendor, norm}}

      junos_set_format?(body) ->
        {:error, {:unsupported_restore_format, norm, "set"}}

      true ->
        :ok
    end
  end

  def validate_restore(vendor, _body), do: {:error, {:unsupported_restore_vendor, vendor}}

  defp junos_set_format?(body) do
    body
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> case do
      [] ->
        false

      lines ->
        Enum.all?(
          lines,
          &String.starts_with?(&1, ["set ", "delete ", "deactivate ", "activate "])
        )
    end
  end

  @spec validate_config_kind(term(), term()) :: :ok | {:error, term()}
  def validate_config_kind(vendor, kind) when kind in [:running, "running"] do
    if supported_vendor?(vendor), do: :ok, else: {:error, {:unsupported_vendor_syntax, vendor}}
  end

  def validate_config_kind(vendor, kind) when kind in [:startup, "startup"] do
    cond do
      not supported_vendor?(vendor) ->
        {:error, {:unsupported_vendor_syntax, vendor}}

      not supports_startup_config?(vendor) ->
        {:error, {:unsupported_config_kind_for_vendor, vendor, "startup"}}

      true ->
        :ok
    end
  end

  def validate_config_kind(_vendor, kind), do: {:error, {:invalid_config_kind, kind}}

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

  @doc "Validate that a diagnostic CLI template contains only read-only commands for the given vendors."
  @spec validate_diagnostic_template(String.t(), [map()], [String.t()]) ::
          :ok | {:error, [String.t()]}
  def validate_diagnostic_template(cli_template, var_defs, vendor_syntaxes)
      when is_binary(cli_template) and is_list(var_defs) and is_list(vendor_syntaxes) do
    with :ok <- validate_variable_definitions(var_defs),
         :ok <- validate_template_references(cli_template, var_defs) do
      placeholder_values =
        Map.new(var_defs, fn raw_def ->
          name = fetch_field(raw_def, "name", "")
          type = fetch_field(raw_def, "type", "string")
          {name, sample_value_for_type(type)}
        end)

      lines = parse_template_lines(cli_template)

      cond do
        vendor_syntaxes == [] ->
          {:error, ["at least one vendor_syntax is required"]}

        lines == [] ->
          {:error, ["diagnostic cli_template must contain at least one command"]}

        true ->
          errors =
            for vendor <- vendor_syntaxes,
                err <- check_vendor_and_diagnostic_lines(vendor, lines, placeholder_values) do
              err
            end

          case errors do
            [] -> :ok
            errs -> {:error, errs}
          end
      end
    end
  end

  @doc "Compile a parameterized Command Script (`mode: \"C_SEQUENCE\"`) to Chasm FSM JSON."
  @spec compile_script(String.t(), [map()], String.t(), map(), keyword()) ::
          {:ok, %{fsm_json: String.t(), variables: map(), secret_variables: map()}}
          | {:error, [String.t()]}
  def compile_script(cli_template, var_defs, vendor_syntax, supplied_values \\ %{}, opts \\ [])
      when is_binary(cli_template) and is_list(var_defs) do
    name = Keyword.get(opts, :name, "ncm-command-script")
    timeout_ms = Keyword.get(opts, :timeout_seconds, 90) * 1000

    with {:ok, profile} <- fetch_vendor_profile(vendor_syntax),
         :ok <- validate_variable_definitions(var_defs),
         :ok <- validate_template_references(cli_template, var_defs),
         {:ok, split} <- validate_and_split_variables(var_defs, supplied_values) do
      lines = parse_template_lines(cli_template)

      if lines == [] do
        {:error, ["script cli_template must contain at least one command"]}
      else
        cases =
          []
          |> maybe_append_case(profile.disable_page, profile.prompt_regex)
          |> maybe_append_case(profile.enter_config, profile.prompt_regex)
          |> append_command_lines(lines, profile.config_prompt_regex)
          |> maybe_append_case(profile.exit_config, profile.config_prompt_regex)
          |> Kernel.++([
            %{
              "regexp" => profile.prompt_regex,
              "goto" => "Verify"
            }
          ])

        fsm = %{
          "name" => name,
          "description" => "Compiled NCM Command Script (C_SEQUENCE)",
          "parameters" => %{
            "default_timeout_ms" => max(div(timeout_ms, 2), 500),
            "global_timeout_ms" => max(timeout_ms, max(div(timeout_ms, 2), 500) + 1_000),
            "variable" =>
              Enum.map(Map.keys(split.variables), fn k ->
                %{"name" => k, "value" => Map.fetch!(split.variables, k), "secret" => false}
              end) ++
                Enum.map(Map.keys(split.secret_variables), fn k ->
                  %{"name" => k, "value" => "", "secret" => true}
                end)
          },
          "state" => [
            %{
              "name" => "Start",
              "send_first" => "\n",
              "mode" => "C_SEQUENCE",
              "case" => cases
            },
            %{
              "name" => "Verify",
              "send_first" => "\n",
              "mode" => "C_ANY",
              "case" => [
                %{
                  "regexp" => @cli_error_regex,
                  "result" => "R_FAILURE",
                  "result_message" => "device reported CLI error",
                  "goto" => "End"
                },
                %{
                  "regexp" => profile.prompt_regex,
                  "result" => "R_SUCCESS",
                  "result_message" => "command script applied",
                  "goto" => "End"
                }
              ]
            }
          ]
        }

        {:ok,
         %{
           fsm_json: Jason.encode!(fsm),
           variables: split.variables,
           secret_variables: split.secret_variables
         }}
      end
    end
  end

  @doc "Compile a strictly read-only Diagnostic (`show ...` capture) to Chasm FSM JSON."
  @spec compile_diagnostic(String.t(), [map()], String.t(), map(), keyword()) ::
          {:ok, %{fsm_json: String.t(), variables: map(), secret_variables: map()}}
          | {:error, [String.t()]}
  def compile_diagnostic(
        cli_template,
        var_defs,
        vendor_syntax,
        supplied_values \\ %{},
        opts \\ []
      )
      when is_binary(cli_template) and is_list(var_defs) do
    name = Keyword.get(opts, :name, "ncm-diagnostic")
    timeout_ms = Keyword.get(opts, :timeout_seconds, 60) * 1000

    with {:ok, profile} <- fetch_vendor_profile(vendor_syntax),
         :ok <- validate_variable_definitions(var_defs),
         :ok <- validate_template_references(cli_template, var_defs),
         {:ok, split} <- validate_and_split_variables(var_defs, supplied_values) do
      lines = parse_template_lines(cli_template)
      merged = Map.merge(split.variables, split.secret_variables)

      with :ok <- validate_expanded_diagnostic_lines(vendor_syntax, lines, merged) do
        cases =
          []
          |> maybe_append_case(profile.disable_page, profile.prompt_regex)
          |> append_command_lines(lines, profile.prompt_regex)
          |> Kernel.++([
            %{
              "regexp" => profile.prompt_regex,
              "goto" => "Verify"
            }
          ])

        fsm = %{
          "name" => name,
          "description" => "Compiled NCM read-only diagnostic",
          "parameters" => %{
            "default_timeout_ms" => max(div(timeout_ms, 2), 500),
            "global_timeout_ms" => max(timeout_ms, max(div(timeout_ms, 2), 500) + 1_000),
            "variable" =>
              Enum.map(Map.keys(split.variables), fn k ->
                %{"name" => k, "value" => Map.fetch!(split.variables, k), "secret" => false}
              end) ++
                Enum.map(Map.keys(split.secret_variables), fn k ->
                  %{"name" => k, "value" => "", "secret" => true}
                end)
          },
          "state" => [
            %{
              "name" => "Start",
              "send_first" => "\n",
              "mode" => "C_SEQUENCE",
              "case" => cases
            },
            %{
              "name" => "Verify",
              "send_first" => "\n",
              "mode" => "C_ANY",
              "case" => [
                %{
                  "regexp" => @cli_error_regex,
                  "result" => "R_FAILURE",
                  "result_message" => "device reported CLI error",
                  "goto" => "End"
                },
                %{
                  "regexp" => profile.prompt_regex,
                  "result" => "R_SUCCESS",
                  "result_message" => "diagnostic captured",
                  "goto" => "End"
                }
              ]
            }
          ]
        }

        {:ok,
         %{
           fsm_json: Jason.encode!(fsm),
           variables: split.variables,
           secret_variables: split.secret_variables
         }}
      end
    end
  end

  defp check_vendor_and_diagnostic_lines(vendor, lines, values) do
    case fetch_vendor_profile(vendor) do
      {:error, errs} ->
        errs

      {:ok, _} ->
        case validate_expanded_diagnostic_lines(vendor, lines, values) do
          :ok -> []
          {:error, errs} -> errs
        end
    end
  end

  defp validate_expanded_diagnostic_lines(_vendor, [], _values) do
    {:error, ["diagnostic cli_template must contain at least one command"]}
  end

  defp validate_expanded_diagnostic_lines(vendor_syntax, lines, values) do
    vendor = vendor_syntax |> to_string() |> String.trim() |> String.downcase()

    errors =
      lines
      |> Enum.reduce([], fn line, acc ->
        expanded =
          Regex.replace(@var_pattern, line, fn _, var_name ->
            Map.get(values, var_name, "")
          end)

        if valid_readonly_command?(vendor, expanded) do
          acc
        else
          ["diagnostic command is not read-only for #{vendor}: '#{line}'" | acc]
        end
      end)
      |> Enum.reverse()

    case errors do
      [] -> :ok
      errs -> {:error, errs}
    end
  end

  defp valid_readonly_command?(vendor, cmd) do
    trimmed = String.trim(cmd)
    lower = String.downcase(trimmed)

    has_forbidden_syntax? =
      String.contains?(cmd, ["\n", "\r", ";", ">", "`", "$("]) or
        Regex.match?(~r/\|\s*(?:redirect|tee|save|append)\b/i, lower)

    cond do
      trimmed == "" or has_forbidden_syntax? ->
        false

      vendor == "mikrotik_routeros" ->
        String.starts_with?(trimmed, "/") and
          not Regex.match?(~r/\b(?:set|add|remove|reset|reboot|import)\b|\bfile=/i, lower) and
          (Regex.match?(~r/\bprint(?:\s|$)/i, lower) or
             Regex.match?(~r/\A\/export(?:\s|$)/i, lower))

      true ->
        Regex.match?(~r/\Ashow\s+\S+/i, trimmed)
    end
  end

  defp validate_single_def(raw_def, seen) when is_map(raw_def) do
    name = fetch_field(raw_def, "name", nil)
    type = fetch_field(raw_def, "type", "string")
    required_val = fetch_field(raw_def, "required", :missing)
    secret_val = fetch_field(raw_def, "secret", :missing)
    secret? = secret_val == true
    default = fetch_field(raw_def, "default", :missing)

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
        {:ok, name}
    end
  end

  defp validate_single_def(_, _seen), do: {:error, "variable definition must be an object"}

  defp parse_template_lines(cli_template) do
    cli_template
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp append_command_lines(cases, lines, prompt) do
    Enum.reduce(lines, cases, fn line, acc ->
      rendered =
        Regex.replace(@var_pattern, line, fn _, var_name ->
          "{{{V.#{var_name}.Value}}}"
        end)

      acc ++ [%{"regexp" => prompt, "send" => rendered <> "\n"}]
    end)
  end

  defp maybe_append_case(cases, nil, _prompt), do: cases
  defp maybe_append_case(cases, "", _prompt), do: cases

  defp maybe_append_case(cases, cmd, prompt) do
    cmds = String.split(cmd, "\n", trim: true)
    cases ++ Enum.map(cmds, fn c -> %{"regexp" => prompt, "send" => c <> "\n"} end)
  end

  defp fetch_vendor_profile(vendor_syntax) when is_binary(vendor_syntax) do
    key = vendor_syntax |> String.trim() |> String.downcase()

    case Map.fetch(@vendor_profiles, key) do
      {:ok, profile} -> {:ok, profile}
      :error -> {:error, ["unsupported vendor syntax '#{vendor_syntax}'"]}
    end
  end

  defp fetch_vendor_profile(other) do
    {:error, ["unsupported vendor syntax '#{inspect(other)}'"]}
  end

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

  defp sample_value_for_type("integer"), do: "1"
  defp sample_value_for_type("boolean"), do: "true"
  defp sample_value_for_type("ipv4"), do: "192.0.2.1"
  defp sample_value_for_type("cidr"), do: "192.0.2.0/24"
  defp sample_value_for_type(_), do: "sample"

  defp fetch_field(map, key, default) when is_map(map) and is_binary(key) do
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
