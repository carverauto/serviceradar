defmodule ServiceRadar.NetworkConfig.ChasmCompiler do
  @moduledoc """
  Compiles OpenText NA-style parameterized CLI Command Scripts (`mode: "C_SEQUENCE"`)
  and read-only Diagnostics (`show ...` capture) plus typed variable definitions
  (`name`, `type`, `default`, `required`, `secret`) into vendor Chasm FSM JSON
  for the pure-Go `serviceradar-ncm-chasm` native add-on.
  """

  alias ServiceRadar.NetworkConfig.ChasmVariables
  alias ServiceRadar.NetworkConfig.VendorProfiles

  defdelegate supported_vendors(), to: VendorProfiles
  defdelegate normalize_vendor(vendor), to: VendorProfiles
  defdelegate normalize_vendor_list(list), to: VendorProfiles
  defdelegate supported_vendor?(vendor), to: VendorProfiles
  defdelegate startup_config_vendors(), to: VendorProfiles
  defdelegate supports_startup_config?(vendor), to: VendorProfiles
  defdelegate validate_restore(vendor, body), to: VendorProfiles
  defdelegate validate_config_kind(vendor, kind), to: VendorProfiles

  defdelegate validate_variable_definitions(defs), to: ChasmVariables
  defdelegate validate_template_references(cli_template, var_defs), to: ChasmVariables
  defdelegate validate_and_split_variables(defs, supplied_values), to: ChasmVariables

  @doc "Validate that a diagnostic CLI template contains only read-only commands for the given vendors."
  @spec validate_diagnostic_template(String.t(), [map()], [String.t()]) ::
          :ok | {:error, [String.t()]}
  def validate_diagnostic_template(cli_template, var_defs, vendor_syntaxes)
      when is_binary(cli_template) and is_list(var_defs) and is_list(vendor_syntaxes) do
    with :ok <- ChasmVariables.validate_variable_definitions(var_defs),
         :ok <- ChasmVariables.validate_template_references(cli_template, var_defs) do
      placeholder_values =
        Map.new(var_defs, fn raw_def ->
          name = ChasmVariables.fetch_field(raw_def, "name", "")
          type = ChasmVariables.fetch_field(raw_def, "type", "string")
          {name, ChasmVariables.sample_value_for_type(type)}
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

    with {:ok, profile} <- VendorProfiles.fetch_profile(vendor_syntax),
         :ok <- ChasmVariables.validate_variable_definitions(var_defs),
         :ok <- ChasmVariables.validate_template_references(cli_template, var_defs),
         {:ok, split} <- ChasmVariables.validate_and_split_variables(var_defs, supplied_values) do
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
          |> Kernel.++([%{"regexp" => profile.prompt_regex, "goto" => "Verify"}])

        build_fsm(
          name,
          "Compiled NCM Command Script (C_SEQUENCE)",
          "command script applied",
          timeout_ms,
          profile,
          split,
          cases
        )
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

    with {:ok, profile} <- VendorProfiles.fetch_profile(vendor_syntax),
         :ok <- ChasmVariables.validate_variable_definitions(var_defs),
         :ok <- ChasmVariables.validate_template_references(cli_template, var_defs),
         {:ok, split} <- ChasmVariables.validate_and_split_variables(var_defs, supplied_values) do
      lines = parse_template_lines(cli_template)
      merged = Map.merge(split.variables, split.secret_variables)

      with :ok <- validate_expanded_diagnostic_lines(vendor_syntax, lines, merged) do
        cases =
          []
          |> maybe_append_case(profile.disable_page, profile.prompt_regex)
          |> append_command_lines(lines, profile.prompt_regex)
          |> Kernel.++([%{"regexp" => profile.prompt_regex, "goto" => "Verify"}])

        build_fsm(
          name,
          "Compiled NCM read-only diagnostic",
          "diagnostic captured",
          timeout_ms,
          profile,
          split,
          cases
        )
      end
    end
  end

  defp build_fsm(name, description, success_msg, timeout_ms, profile, split, cases) do
    default_timeout_ms = max(div(timeout_ms, 2), 500)

    fsm = %{
      "name" => name,
      "description" => description,
      "parameters" => %{
        "default_timeout_ms" => default_timeout_ms,
        "global_timeout_ms" => max(timeout_ms, default_timeout_ms + 1_000),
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
              "regexp" => VendorProfiles.cli_error_regex(),
              "result" => "R_FAILURE",
              "result_message" => "device reported CLI error",
              "goto" => "End"
            },
            %{
              "regexp" => profile.prompt_regex,
              "result" => "R_SUCCESS",
              "result_message" => success_msg,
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

  defp check_vendor_and_diagnostic_lines(vendor, lines, values) do
    case VendorProfiles.fetch_profile(vendor) do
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
    vendor = vendor_syntax |> to_string() |> VendorProfiles.normalize_vendor()
    var_pattern = ChasmVariables.var_pattern()

    errors =
      lines
      |> Enum.reduce([], fn line, acc ->
        expanded =
          Regex.replace(var_pattern, line, fn _, var_name ->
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

  defp parse_template_lines(cli_template) do
    cli_template
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp append_command_lines(cases, lines, prompt) do
    var_pattern = ChasmVariables.var_pattern()

    Enum.reduce(lines, cases, fn line, acc ->
      rendered =
        Regex.replace(var_pattern, line, fn _, var_name ->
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
end
