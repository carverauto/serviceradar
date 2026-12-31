defmodule ServiceRadar.NetworkConfig.ChasmCompiler do
  @moduledoc """
  Compiles OpenText NA-style parameterized CLI Command Scripts (`mode: "C_SEQUENCE"`)
  and Diagnostics (`show ...` capture) plus typed variable definitions
  (`name`, `type`, `default`, `required`, `secret`) into vendor Chasm FSM JSON
  for the pure-Go `serviceradar-ncm-chasm` native add-on.
  """

  @supported_types ~w(string integer boolean ipv4 cidr secret)
  @var_pattern ~r/\$([A-Za-z_][A-Za-z0-9_]*)/

  @vendor_profiles %{
    "cisco_ios" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      save_cmd: nil,
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "cisco_nxos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      save_cmd: nil,
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "cisco_iosxr" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "commit\nend",
      save_cmd: nil,
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "arista_eos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure terminal",
      exit_config: "end",
      save_cmd: nil,
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "\\(config[^)]*\\)#\\s*$"
    },
    "juniper_junos" => %{
      disable_page: "set cli screen-length 0",
      enter_config: "configure",
      exit_config: "commit and-quit",
      save_cmd: nil,
      prompt_regex: "[>#%]\\s*$",
      config_prompt_regex: "#\\s*$"
    },
    "vyos" => %{
      disable_page: "terminal length 0",
      enter_config: "configure",
      exit_config: "commit\nsave\nexit",
      save_cmd: nil,
      prompt_regex: "[$#]\\s*$",
      config_prompt_regex: "#\\s*$"
    },
    "mikrotik_routeros" => %{
      disable_page: nil,
      enter_config: nil,
      exit_config: nil,
      save_cmd: nil,
      prompt_regex: "\\]\\s*>\\s*$",
      config_prompt_regex: "\\]\\s*>\\s*$"
    },
    "nokia_srl" => %{
      disable_page: "environment more false",
      enter_config: "enter candidate",
      exit_config: "commit stay\nquit with-changes",
      save_cmd: nil,
      prompt_regex: "[>#]\\s*$",
      config_prompt_regex: "#\\s*$"
    }
  }

  @type var_def :: %{
          required(String.t()) => term()
        }

  @doc "Validate typed variable definitions and split runtime values into plain vs secret maps."
  @spec validate_and_split_variables([map()], map()) ::
          {:ok, %{variables: map(), secret_variables: map()}} | {:error, [String.t()]}
  def validate_and_split_variables(defs, supplied_values)
      when is_list(defs) and is_map(supplied_values) do
    {vars, secrets, errors} =
      Enum.reduce(defs, {%{}, %{}, []}, fn raw_def, {v_acc, s_acc, e_acc} ->
        name = field(raw_def, "name")
        type = field(raw_def, "type") || "string"
        required? = field(raw_def, "required") == true
        secret? = field(raw_def, "secret") == true or type == "secret"
        default = field(raw_def, "default")
        raw_val = Map.get(supplied_values, name, Map.get(supplied_values, safe_atom(name)))
        value = if is_nil(raw_val) or raw_val == "", do: default, else: raw_val

        cond do
          not is_binary(name) or name == "" ->
            {v_acc, s_acc, ["variable definition is missing name" | e_acc]}

          type not in @supported_types ->
            {v_acc, s_acc, ["variable '#{name}' has unsupported type '#{type}'" | e_acc]}

          required? and (is_nil(value) or value == "") ->
            {v_acc, s_acc, ["required variable '#{name}' is missing" | e_acc]}

          is_nil(value) ->
            {v_acc, s_acc, e_acc}

          not valid_value?(type, value) ->
            {v_acc, s_acc, ["variable '#{name}' does not match type '#{type}'" | e_acc]}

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

  @doc "Compile a parameterized Command Script (`mode: \"C_SEQUENCE\"`) to Chasm FSM JSON."
  @spec compile_script(String.t(), [map()], String.t(), map(), keyword()) ::
          {:ok, %{fsm_json: String.t(), variables: map(), secret_variables: map()}}
          | {:error, [String.t()]}
  def compile_script(cli_template, var_defs, vendor_syntax, supplied_values \\ %{}, opts \\ [])
      when is_binary(cli_template) and is_list(var_defs) do
    name = Keyword.get(opts, :name, "ncm-command-script")
    timeout_ms = Keyword.get(opts, :timeout_seconds, 90) * 1000
    profile = vendor_profile(vendor_syntax)

    with {:ok, split} <- validate_and_split_variables(var_defs, supplied_values) do
      secret_names =
        var_defs
        |> Enum.filter(fn d -> field(d, "secret") == true or field(d, "type") == "secret" end)
        |> MapSet.new(&field(&1, "name"))

      lines =
        cli_template
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.reject(&(String.trim(&1) == ""))

      cases =
        []
        |> maybe_append_case(profile.disable_page, profile.prompt_regex)
        |> maybe_append_case(profile.enter_config, profile.prompt_regex)
        |> append_command_lines(lines, secret_names, profile)
        |> maybe_append_case(profile.exit_config, profile.config_prompt_regex)
        |> Kernel.++([
          %{
            "regexp" => profile.prompt_regex,
            "result" => "R_SUCCESS",
            "result_message" => "command script applied",
            "goto" => "End"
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

  @doc "Compile a read-only Diagnostic (`show ...` capture) to Chasm FSM JSON."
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
    profile = vendor_profile(vendor_syntax)

    with {:ok, split} <- validate_and_split_variables(var_defs, supplied_values) do
      lines =
        cli_template
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      cases =
        []
        |> maybe_append_case(profile.disable_page, profile.prompt_regex)
        |> append_command_lines(lines, MapSet.new(), %{
          profile
          | config_prompt_regex: profile.prompt_regex
        })
        |> Kernel.++([
          %{
            "regexp" => profile.prompt_regex,
            "result" => "R_SUCCESS",
            "result_message" => "diagnostic captured",
            "goto" => "End"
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
            end)
        },
        "state" => [
          %{
            "name" => "Start",
            "send_first" => "\n",
            "mode" => "C_SEQUENCE",
            "case" => cases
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

  defp append_command_lines(cases, lines, _secret_names, profile) do
    lines
    |> Enum.with_index()
    |> Enum.reduce(cases, fn {line, idx}, acc ->
      prompt =
        if idx == 0 do
          profile.config_prompt_regex
        else
          profile.config_prompt_regex
        end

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

  defp vendor_profile(vendor_syntax) do
    key = vendor_syntax |> to_string() |> String.trim() |> String.downcase()
    Map.get(@vendor_profiles, key, Map.fetch!(@vendor_profiles, "cisco_ios"))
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

  defp field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, safe_atom(key))
  end

  defp safe_atom(nil), do: nil

  defp safe_atom(str) when is_binary(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end
end
