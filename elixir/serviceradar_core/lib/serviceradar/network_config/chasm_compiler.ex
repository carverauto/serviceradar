defmodule ServiceRadar.NetworkConfig.ChasmCompiler do
  @moduledoc """
  Compiles OpenText NA-style parameterized CLI Command Scripts (`mode: "C_SEQUENCE"`)
  and read-only Diagnostics (`show ...` capture) plus typed variable definitions
  (`name`, `type`, `default`, `required`, `secret`) into vendor Chasm FSM JSON
  for the pure-Go `serviceradar-ncm-chasm` native add-on.
  """

  @supported_types ~w(string integer boolean ipv4 cidr secret)
  @var_pattern ~r/\$([A-Za-z_][A-Za-z0-9_]*)/
  @cli_error_regex "(?im)^\\s*(?:%\\s*(?:Invalid|Incomplete|Ambiguous|Authorization|Unrecognized|Error|Bad)|syntax error|unknown command|bad command name|expected end of command|configuration failed|commit failed|error:\\s+)"

  @vendor_profiles %{
    "cisco_ios" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "cisco_nxos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "cisco_iosxr" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "commit\nend",
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "arista_eos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "juniper_junos" => %{
      disable_page: "set cli screen-length 0",
      enter_config: "configure",
      exit_config: "commit and-quit",
      prompt_regex: "[>#%]\\s*$",
      config_prompt_regex: "#\\s*$"
    },
    "vyos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure",
      exit_config: "commit\nsave\nexit",
      prompt_regex: "[$#]\\s*$",
      config_prompt_regex: "#\\s*$"
    },
    "mikrotik_routeros" => %{
      disable_page: nil,
      enter_config: nil,
      exit_config: nil,
      prompt_regex: "\\]\\s*>\\s*$",
      config_prompt_regex: "\\]\\s*>\\s*$"
    }
  }

  @supported_vendors Map.keys(@vendor_profiles)

  @spec supported_vendors() :: [String.t()]
  def supported_vendors, do: @supported_vendors

  @spec supported_vendor?(term()) :: boolean()
  def supported_vendor?(vendor) when is_binary(vendor) do
    Map.has_key?(@vendor_profiles, String.downcase(String.trim(vendor)))
  end

  def supported_vendor?(_), do: false

  @doc "Validate typed variable definitions before saving a Script or Diagnostic."
  @spec validate_variable_definitions(term()) :: :ok | {:error, [String.t()]}
  def validate_variable_definitions(defs) when is_list(defs) do
    errors =
      defs
      |> Enum.reduce([], fn raw_def, acc ->
        case validate_single_def(raw_def) do
          :ok -> acc
          {:error, msg} -> [msg | acc]
        end
      end)
      |> Enum.reverse()

    case errors do
      [] -> :ok
      errs -> {:error, errs}
    end
  end

  def validate_variable_definitions(_), do: {:error, ["variables must be a list"]}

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
          secret? = fetch_field(raw_def, "secret", false) == true or type == "secret"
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
    with :ok <- validate_variable_definitions(var_defs) do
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
            "default_timeout_ms" => min(timeout_ms, 30_000),
            "global_timeout_ms" => timeout_ms,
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
            "default_timeout_ms" => min(timeout_ms, 30_000),
            "global_timeout_ms" => timeout_ms,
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
      Enum.reduce(lines, [], fn line, acc ->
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
          (Regex.match?(~r/\bprint(?:\s|$)/i, lower) or Regex.match?(~r/\A\/export(?:\s|$)/i, lower))

      true ->
        Regex.match?(~r/\Ashow\s+\S+/i, trimmed)
    end
  end

  defp validate_single_def(raw_def) when is_map(raw_def) do
    name = fetch_field(raw_def, "name", nil)
    type = fetch_field(raw_def, "type", "string")
    secret? = fetch_field(raw_def, "secret", false) == true or type == "secret"
    default = fetch_field(raw_def, "default", :missing)

    cond do
      not is_binary(name) or String.trim(name) == "" ->
        {:error, "variable definition is missing name"}

      not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name) ->
        {:error, "variable '#{name}' has invalid identifier name"}

      type not in @supported_types ->
        {:error, "variable '#{name}' has unsupported type '#{inspect(type)}'"}

      secret? and default not in [:missing, nil, ""] ->
        {:error, "secret variable '#{name}' must not define a plaintext default"}

      default not in [:missing, nil] and not valid_value?(type, default) ->
        {:error, "variable '#{name}' default does not match type '#{type}'"}

      default not in [:missing, nil] and contains_line_break?(default) ->
        {:error, "variable '#{name}' default must not contain line breaks"}

      true ->
        :ok
    end
  end

  defp validate_single_def(_), do: {:error, "variable definition must be an object"}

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
  defp valid_value?("secret", v), do: is_binary(v)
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
