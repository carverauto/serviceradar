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
  defdelegate validate_restore_vendor(vendor), to: VendorProfiles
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

  @cisco_eos_vendors ~w(cisco_ios cisco_nxos cisco_iosxr arista_eos)
  @show_vendors @cisco_eos_vendors ++ ~w(juniper_junos vyos)
  @safe_cli_token ~r/\A[A-Za-z0-9_.:\/-]+\z/
  @safe_filter_token ~r/\A[A-Za-z0-9_.:\/^*+-]+\z/
  @forbidden_show_tokens MapSet.new(
                           ~w(redirect tee save append write copy format delete erase reload reboot)
                         )
  @routeros_menu_roots MapSet.new(~w(
                         interface ip ipv6 routing system snmp log certificate queue mpls
                         port ppp radius user file console disk health partition lcd leds
                         lora iot container zerotier wireguard caps-man wifi
                       ))
  @routeros_forbidden_verbs MapSet.new(~w(
                              add set remove enable disable reset reboot shutdown import run
                              edit comment move unset find fetch backup upgrade format
                              export print monitor
                            ))
  @routeros_export_flags MapSet.new(~w(compact terse verbose hide-sensitive show-sensitive))
  @routeros_print_flags MapSet.new(
                          ~w(detail brief terse stats stats-detail status value-list without-paging count-only)
                        )

  defp valid_readonly_command?(vendor, cmd) do
    trimmed = String.trim(cmd)

    has_forbidden_syntax? =
      Regex.match?(~r/[\x00-\x08\x0a-\x1f\x7f]/, cmd) or
        String.contains?(cmd, [";", ">", "<", "`", "$(", "${", "&", "\\", "\"", "'"])

    cond do
      trimmed == "" or has_forbidden_syntax? ->
        false

      vendor == "mikrotik_routeros" ->
        valid_routeros_readonly?(trimmed)

      vendor in @show_vendors ->
        valid_show_readonly?(vendor, trimmed)

      true ->
        false
    end
  end

  defp valid_show_readonly?(vendor, trimmed) do
    segments = trimmed |> String.split("|") |> Enum.map(&String.trim/1)

    case segments do
      [] ->
        false

      [base | pipes] ->
        not Enum.any?(segments, &(&1 == "")) and
          valid_show_base?(base) and
          Enum.all?(pipes, &valid_pipe_filter?(vendor, &1))
    end
  end

  defp valid_show_base?(base) do
    case String.split(base) do
      [verb | [_ | _] = args] ->
        String.downcase(verb) == "show" and
          Enum.all?(args, fn tok ->
            Regex.match?(@safe_cli_token, tok) and
              not MapSet.member?(@forbidden_show_tokens, String.downcase(tok))
          end)

      _ ->
        false
    end
  end

  defp valid_pipe_filter?(vendor, segment) do
    case String.split(segment) do
      [raw_op | rest] ->
        op = String.downcase(raw_op)

        case {vendor, op, rest} do
          {v, op, []} when v in @cisco_eos_vendors and op in ["count", "no-more"] ->
            true

          {v, "json", []} when v in ["arista_eos", "cisco_nxos"] ->
            true

          {v, op, [_ | _]}
          when v in @cisco_eos_vendors and
                 op in ["include", "i", "exclude", "e", "begin", "b", "section", "s"] ->
            Enum.all?(rest, &Regex.match?(@safe_filter_token, &1))

          {"juniper_junos", op, []} when op in ["no-more", "count"] ->
            true

          {"juniper_junos", "trim", [n]} ->
            Regex.match?(~r/\A\d+\z/, n)

          {"juniper_junos", "display", [fmt]} ->
            String.downcase(fmt) in ["set", "json", "xml", "omit", "inheritance", "detail"]

          {"juniper_junos", op, [_ | _]} when op in ["match", "except", "find"] ->
            Enum.all?(rest, &Regex.match?(@safe_filter_token, &1))

          {"vyos", op, []} when op in ["no-more", "count", "head", "tail"] ->
            true

          {"vyos", op, ["-n", n]} when op in ["head", "tail"] ->
            Regex.match?(~r/\A\d+\z/, n)

          {"vyos", op, [_ | _]} when op in ["match", "grep"] ->
            Enum.all?(rest, &Regex.match?(@safe_filter_token, &1))

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp valid_routeros_readonly?(trimmed) do
    if String.contains?(trimmed, ["|", "[", "]", "{", "}", "$", "(", ")"]) do
      false
    else
      case String.split(trimmed) do
        [first | rest] = tokens ->
          cond do
            String.downcase(first) == "/export" ->
              Enum.all?(rest, &MapSet.member?(@routeros_export_flags, String.downcase(&1)))

            String.starts_with?(first, "/") ->
              case Enum.split_while(tokens, &(String.downcase(&1) not in ["print", "export"])) do
                {menu_tokens, [verb | args]} ->
                  valid_routeros_menu_path?(menu_tokens) and
                    case String.downcase(verb) do
                      "export" ->
                        Enum.all?(
                          args,
                          &MapSet.member?(@routeros_export_flags, String.downcase(&1))
                        )

                      "print" ->
                        valid_routeros_print_args?(args)
                    end

                _ ->
                  false
              end

            true ->
              false
          end

        _ ->
          false
      end
    end
  end

  defp valid_routeros_menu_path?([first | rest] = tokens) when length(tokens) in 1..5 do
    segments = Enum.flat_map([String.trim_leading(first, "/") | rest], &String.split(&1, "/"))

    case segments do
      [root | _] when length(segments) in 1..6 ->
        MapSet.member?(@routeros_menu_roots, String.downcase(root)) and
          Enum.all?(segments, fn seg ->
            lower = String.downcase(seg)

            Regex.match?(~r/\A[a-z][a-z0-9-]*\z/, lower) and
              not MapSet.member?(@routeros_forbidden_verbs, lower)
          end)

      _ ->
        false
    end
  end

  defp valid_routeros_menu_path?(_), do: false

  defp valid_routeros_print_args?(args) do
    case Enum.split_while(args, &(String.downcase(&1) != "where")) do
      {flags, []} ->
        Enum.all?(flags, &valid_routeros_print_flag?/1)

      {flags, [_where | [_ | _] = filters]} ->
        Enum.all?(flags, &valid_routeros_print_flag?/1) and
          Enum.all?(filters, &valid_routeros_where_token?/1)

      _ ->
        false
    end
  end

  defp valid_routeros_print_flag?(tok) do
    lower = String.downcase(tok)

    MapSet.member?(@routeros_print_flags, lower) or
      Regex.match?(~r/\Aproplist=[a-z][a-z0-9_,-]*\z/, lower) or
      Regex.match?(~r/\Afrom=[A-Za-z0-9_.:\/-]+\z/, tok)
  end

  defp valid_routeros_where_token?(tok) do
    lower = String.downcase(tok)

    lower in ["and", "or", "in"] or
      (not String.starts_with?(lower, "file=") and
         (Regex.match?(~r/\A!?[a-z][a-z0-9-]*\z/, lower) or
            Regex.match?(~r/\A[a-z][a-z0-9-]*(?:=|!=|~)[A-Za-z0-9_.:\/,-]+\z/i, tok)))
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
