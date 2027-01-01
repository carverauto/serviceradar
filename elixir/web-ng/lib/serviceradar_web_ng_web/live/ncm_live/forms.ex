defmodule ServiceRadarWebNGWeb.NcmLive.Forms do
  @moduledoc """
  Initial form state builders and input decoding helpers for `NcmLive.Index`.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 2]

  alias ServiceRadar.NetworkConfig.ChasmCompiler

  def assign_initial_forms(socket) do
    socket
    |> assign(:search_form, to_form(%{"q" => "", "target" => "stanzas"}, as: :search))
    |> assign(
      :diff_form,
      to_form(
        %{
          "from" => "",
          "to" => "",
          "stanza_kind" => "",
          "parent_stanza_key" => "",
          "stanza_key" => ""
        },
        as: :diff
      )
    )
    |> assign(
      :script_form,
      to_form(
        %{
          "name" => "",
          "vendor_syntaxes" => "cisco_ios",
          "cli_template" => "",
          "variables_json" => "[]"
        },
        as: :script
      )
    )
    |> assign(
      :launch_script_form,
      to_form(
        %{
          "script_id" => "",
          "target_query" => "",
          "vendor_syntax" => "cisco_ios",
          "variables_json" => "{}",
          "canary_count" => "1",
          "max_concurrency" => "4"
        },
        as: :launch_script
      )
    )
    |> assign(
      :diagnostic_form,
      to_form(
        %{
          "name" => "",
          "vendor_syntaxes" => "cisco_ios",
          "cli_template" => "",
          "variables_json" => "[]"
        },
        as: :diagnostic
      )
    )
    |> assign(
      :launch_diagnostic_form,
      to_form(
        %{
          "diagnostic_id" => "",
          "target_query" => "",
          "vendor_syntax" => "cisco_ios",
          "variables_json" => "{}"
        },
        as: :launch_diagnostic
      )
    )
    |> assign(
      :credential_override_form,
      to_form(
        %{
          "name" => "",
          "purpose" => "ncm_config",
          "auth_method" => "username_password",
          "username" => "",
          "password" => "",
          "enable_password" => "",
          "private_key" => "",
          "port" => "22",
          "ssh_host_key_policy" => "known_hosts"
        },
        as: :credential_override
      )
    )
  end

  def decode_variables_list(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:ok, []}
    else
      case Jason.decode(trimmed) do
        {:ok, list} when is_list(list) ->
          if Enum.all?(list, &is_map/1),
            do: {:ok, list},
            else: {:error, "variables JSON must be an array of objects"}

        {:ok, _} ->
          {:error, "variables JSON must be a JSON array"}

        {:error, _err} ->
          {:error, "invalid variables JSON"}
      end
    end
  end

  def decode_variables_list(_), do: {:error, "invalid variables JSON"}

  def decode_variables_map(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:ok, %{}}
    else
      case Jason.decode(trimmed) do
        {:ok, map} when is_map(map) -> {:ok, map}
        {:ok, _} -> {:error, "runtime variables JSON must be an object"}
        {:error, _err} -> {:error, "invalid runtime variables JSON"}
      end
    end
  end

  def decode_variables_map(_), do: {:error, "invalid runtime variables JSON"}

  def parse_syntaxes(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&ChasmCompiler.normalize_vendor/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def parse_syntaxes(_), do: []

  def require_target_query(query, device_uid) do
    trimmed = String.trim(query || "")

    cond do
      trimmed != "" -> {:ok, trimmed}
      is_binary(device_uid) and device_uid != "" -> {:ok, "in:devices uid:#{device_uid}"}
      true -> {:error, "explicit target_query is required for fleet operations"}
    end
  end

  def parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> n
      _ -> default
    end
  end

  def parse_int(val, _default) when is_integer(val), do: val
  def parse_int(_, default), do: default

  def format_error(reason) when is_binary(reason), do: reason
  def format_error(reason), do: inspect(reason)
end
