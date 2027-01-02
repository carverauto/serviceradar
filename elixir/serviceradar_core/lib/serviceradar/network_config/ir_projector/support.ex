defmodule ServiceRadar.NetworkConfig.IrProjector.Support do
  @moduledoc """
  Facade delegating `IrProjector` helper responsibilities to focused submodules:
  `RenderGuard`, `GnmiEnvelope`, and `JunosAst`.
  """

  alias ServiceRadar.NetworkConfig.IrProjector.GnmiEnvelope
  alias ServiceRadar.NetworkConfig.IrProjector.JunosAst
  alias ServiceRadar.NetworkConfig.IrProjector.RenderGuard
  alias ServiceRadar.NetworkConfig.Revision

  defdelegate validate_render_request(vendor, family, desired_ir, observed_ir), to: RenderGuard
  defdelegate openconfig_gnmi_revision?(revision), to: GnmiEnvelope
  defdelegate prepare_openconfig_json_body(body), to: GnmiEnvelope
  defdelegate junos_brace_ast_to_set_ast(brace_ast, opts \\ []), to: JunosAst

  @doc "Builds the policy evaluation context map for a capture or revision."
  @spec policy_context(boolean(), atom() | String.t() | nil, term()) :: map()
  def policy_context(includes_defaults?, config_kind, scope_paths) do
    base = %{"includes_implicit_defaults" => includes_defaults? == true}

    base =
      if is_nil(config_kind) do
        base
      else
        Map.put(base, "config_kind", to_string(config_kind))
      end

    normalized_scopes = extract_scope_path_strings(scope_paths)

    if normalized_scopes == [] do
      base
    else
      Map.put(base, "scope_paths", normalized_scopes)
    end
  end

  @doc "Extracts explicit scope paths from a revision, falling back to gNMI envelope paths."
  @spec revision_scope_paths(Revision.t()) :: [String.t()]
  def revision_scope_paths(%Revision{scope_paths: scopes, body: body}) do
    case extract_scope_path_strings(scopes) do
      [] -> GnmiEnvelope.envelope_requested_paths(body)
      list -> list
    end
  end

  defp extract_scope_path_strings(scopes) when is_list(scopes) do
    Enum.flat_map(scopes, fn
      %{"path" => p} when is_binary(p) and p != "" -> [p]
      %{path: p} when is_binary(p) and p != "" -> [p]
      p when is_binary(p) and p != "" -> [p]
      _ -> []
    end)
  end

  defp extract_scope_path_strings(_), do: []

  @doc "Infers the canonical `ConfigNode` syntax family for a vendor + config body."
  @spec infer_syntax_family(String.t(), String.t()) :: String.t()
  def infer_syntax_family(vendor_syntax, body \\ "") when is_binary(vendor_syntax) do
    case String.downcase(String.trim(vendor_syntax)) do
      "juniper_junos" ->
        trimmed = String.trim_leading(body || "")

        cond do
          String.starts_with?(trimmed, "<") -> "xml"
          String.contains?(trimmed, "{") and not String.starts_with?(trimmed, "set ") -> "brace"
          true -> "set"
        end

      "paloalto_panos" ->
        "xml"

      "fortinet_fortios" ->
        "brace"

      "openconfig" ->
        "json_ietf"

      "openconfig_gnmi" ->
        "json_ietf"

      vendor when vendor in ["cisco_ios", "cisco_nxos", "arista_eos", "aruba_aoscx"] ->
        "indent"

      _ ->
        infer_family_from_body(body || "")
    end
  end

  defp infer_family_from_body(body) when is_binary(body) do
    trimmed = String.trim_leading(body)

    cond do
      trimmed == "" ->
        "indent"

      String.starts_with?(trimmed, "<") ->
        "xml"

      json_object_body?(trimmed) ->
        "json_ietf"

      set_syntax_body?(trimmed) ->
        "set"

      brace_syntax_body?(trimmed) ->
        "brace"

      true ->
        "indent"
    end
  end

  defp json_object_body?(trimmed) do
    String.starts_with?(trimmed, "{") and match?({:ok, %{}}, Jason.decode(trimmed))
  end

  defp set_syntax_body?(trimmed) do
    trimmed
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != "" and not String.starts_with?(&1, "#")))
    |> case do
      nil -> false
      line -> String.starts_with?(line, ["set ", "delete ", "deactivate ", "activate "])
    end
  end

  defp brace_syntax_body?(trimmed) do
    (String.contains?(trimmed, "{") and String.contains?(trimmed, "}")) or
      (Regex.match?(~r/\Aconfig\s+\S+/m, trimmed) and
         Regex.match?(~r/(?:^|\n)[ \t]*end[ \t]*(?:\n|\z)/, trimmed))
  end
end
