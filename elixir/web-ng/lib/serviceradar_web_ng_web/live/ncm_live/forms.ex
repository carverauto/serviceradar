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
          "execution_kind" => "cli_chasm",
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
          "execution_kind" => "cli_chasm",
          "vendor_syntaxes" => "cisco_ios",
          "cli_template" => "",
          "gnmi_origin" => "openconfig",
          "gnmi_data_type" => "CONFIG",
          "gnmi_encoding" => "json_ietf",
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
    |> assign(:revision_filters, default_revision_filters())
    |> assign(:revision_filter_form, to_form(default_revision_filters(), as: :revision_filters))
    |> assign(:gnmi_op_rows, [])
    |> assign(:gnmi_diag_paths, [])
  end

  def default_revision_filters do
    %{
      "transport_used" => "",
      "secrets_masked" => "",
      "external_revision_id" => "",
      "sort_by" => "retrieved_at",
      "sort_dir" => "desc"
    }
  end

  def default_gnmi_op_row do
    %{
      "op" => "update",
      "origin" => "openconfig",
      "path" => "/interfaces/interface[name=$iface]/config",
      "value_template" => "{}"
    }
  end

  def extract_indexed_rows(raw) when is_map(raw) do
    raw
    |> Enum.sort_by(fn {k, _} -> parse_int(k, 0) end)
    |> Enum.map(&elem(&1, 1))
  end

  def extract_indexed_rows(_), do: []

  def decode_gnmi_ops_from_params(params) when is_map(params) do
    case params["gnmi_ops"] do
      raw when is_map(raw) and map_size(raw) > 0 ->
        raw
        |> extract_indexed_rows()
        |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
          op = String.trim(row["op"] || "update")
          origin = String.trim(row["origin"] || "openconfig")
          path = String.trim(row["path"] || "")

          if op == "delete" do
            {:cont, {:ok, [%{"op" => "delete", "origin" => origin, "path" => path} | acc]}}
          else
            raw_val = String.trim(row["value_template"] || "{}")

            case Jason.decode(if(raw_val == "", do: "{}", else: raw_val)) do
              {:ok, decoded} ->
                {:cont,
                 {:ok,
                  [
                    %{
                      "op" => op,
                      "origin" => origin,
                      "path" => path,
                      "value_template" => decoded
                    }
                    | acc
                  ]}}

              {:error, _} ->
                {:halt, {:error, "invalid value_template JSON for path '#{path}'"}}
            end
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          err -> err
        end

      _ ->
        {:ok, []}
    end
  end

  def decode_gnmi_paths_from_params(params) when is_map(params) do
    case params["gnmi_path_rows"] do
      raw when is_map(raw) and map_size(raw) > 0 ->
        raw
        |> extract_indexed_rows()
        |> Enum.map(&String.trim(to_string(&1 || "")))
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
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
