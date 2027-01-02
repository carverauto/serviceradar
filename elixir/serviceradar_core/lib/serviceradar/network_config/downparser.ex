defmodule ServiceRadar.NetworkConfig.Downparser do
  @moduledoc """
  Facade over the CLI and YANG network-config downparser NIF.

  Treat `parse_to_ast/3` output as sensitive. Raw nodes can contain device secrets
  before projection by `ServiceRadar.NetworkConfig.IrProjector`.

  Parsing happens in core, not inside a Wasm plugin. Fixtures must be
  synthetic. Stored configuration bodies remain 100% verbatim; volatile-header
  normalization applies solely to `content_hash`.
  """

  alias ServiceRadar.NetworkConfig.Native

  @parser_version "network_config_v1"
  @parser_version_v2 "network_config_v2"
  @parser_version_v3 "network_config_v3"

  @spec parser_version() :: String.t()
  def parser_version, do: @parser_version

  @spec parser_version_v2() :: String.t()
  def parser_version_v2, do: @parser_version_v2

  @spec parser_version_v3() :: String.t()
  def parser_version_v3, do: @parser_version_v3

  @spec parse(String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def parse(body) when is_binary(body) do
    case Native.parse_running_config(body) do
      {:ok, facts} when is_list(facts) -> {:ok, Enum.map(facts, &normalize_fact/1)}
      facts when is_list(facts) -> {:ok, Enum.map(facts, &normalize_fact/1)}
      {:error, reason} -> {:error, reason}
      other -> {:error, "unexpected downparser result: #{inspect(other)}"}
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec parse_v2(String.t(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse_v2(body, vendor_hint \\ nil) when is_binary(body) do
    with {:ok, json} <- Native.parse_config_v2_json(body, vendor_hint),
         {:ok, decoded} <- Jason.decode(json) do
      {:ok, normalize_v2(decoded)}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, Exception.message(reason)}
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec parse_v3(String.t(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse_v3(body, config_format \\ "cli_text", vendor_hint \\ nil)
      when is_binary(body) and is_binary(config_format) do
    with {:ok, json} <- Native.parse_config_v3_json(body, config_format, vendor_hint),
         {:ok, decoded} <- Jason.decode(json) do
      {:ok, normalize_v2(decoded, config_format)}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, Exception.message(reason)}
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec parse_to_ast(String.t(), String.t() | atom(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def parse_to_ast(body, syntax_family, opts \\ [])
      when is_binary(body) and (is_binary(syntax_family) or is_atom(syntax_family)) and
             is_list(opts) do
    Native.parse_to_ast(body, syntax_family)
  rescue
    error -> handle_nif_error(error)
  end

  @spec normalize_content_hash(String.t(), String.t() | nil) ::
          {:ok, %{vendor_syntax: String.t(), content_hash: String.t()}} | {:error, String.t()}
  def normalize_content_hash(body, vendor_hint \\ nil) when is_binary(body) do
    with {:ok, json} <- Native.normalize_content_hash(body, vendor_hint),
         {:ok, %{"vendor_syntax" => syntax, "content_hash" => hash}} <- Jason.decode(json) do
      {:ok, %{vendor_syntax: syntax, content_hash: hash}}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, Exception.message(reason)}
      other -> {:error, "unexpected normalize result: #{inspect(other)}"}
    end
  rescue
    error -> handle_nif_error(error)
  end

  defp normalize_v2(decoded, default_format \\ "cli_text") when is_map(decoded) do
    %{
      parser_version: Map.get(decoded, "parser_version", @parser_version_v2),
      vendor_syntax: Map.get(decoded, "vendor_syntax", "unknown"),
      content_hash: Map.get(decoded, "content_hash"),
      interface_facts:
        decoded
        |> Map.get("interface_facts", [])
        |> Enum.map(&normalize_fact/1),
      stanzas:
        decoded
        |> Map.get("stanzas", [])
        |> Enum.map(&normalize_stanza(&1, default_format))
    }
  end

  defp normalize_stanza(stanza, default_format) when is_map(stanza) do
    facts =
      case Map.get(stanza, "facts_json") do
        raw when is_binary(raw) ->
          case Jason.decode(raw) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        _ ->
          Map.get(stanza, "facts", %{})
      end

    %{
      stanza_kind: Map.get(stanza, "stanza_kind"),
      stanza_key: Map.get(stanza, "stanza_key"),
      parent_stanza_key: Map.get(stanza, "parent_stanza_key"),
      yang_path: Map.get(stanza, "yang_path"),
      config_format: Map.get(stanza, "config_format") || default_format,
      ordinal: Map.get(stanza, "ordinal", 0),
      line_start: Map.get(stanza, "line_start", 1),
      line_end: Map.get(stanza, "line_end", 1),
      body_hash: Map.get(stanza, "body_hash"),
      body: Map.get(stanza, "body", ""),
      facts_json: Map.get(stanza, "facts_json", Jason.encode!(facts)),
      facts: facts
    }
  end

  defp normalize_fact(fact) when is_map(fact) do
    %{
      if_name: Map.get(fact, :if_name) || Map.get(fact, "if_name"),
      ipv4_prefix: Map.get(fact, :ipv4_prefix) || Map.get(fact, "ipv4_prefix"),
      ipv6_prefix: Map.get(fact, :ipv6_prefix) || Map.get(fact, "ipv6_prefix"),
      vlan: Map.get(fact, :vlan) || Map.get(fact, "vlan"),
      description: Map.get(fact, :description) || Map.get(fact, "description"),
      shutdown: Map.get(fact, :shutdown) || Map.get(fact, "shutdown") || false,
      vrf: Map.get(fact, :vrf) || Map.get(fact, "vrf")
    }
  end

  defp handle_nif_error(error) do
    message = Exception.message(error)

    if String.contains?(message, "nif") do
      {:error, "network config nif is not loaded"}
    else
      {:error, message}
    end
  end
end
