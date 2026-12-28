defmodule ServiceRadar.SNMP.MibTranslator do
  @moduledoc """
  Read-time SNMP trap and OID translation using `ServiceRadar.SNMP.MibCatalogLoader`.

  Translates untranslated stored SNMP trap log rows into the Decision 11 shape
  (`event_name`, readable `body`, `attributes.snmp.trap`, enriched
  `attributes.snmp.varbinds`, `attributes.snmp.vars`, `attributes.snmp.catalog`,
  and notification severity) while always preserving community string redaction.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.SNMP.MibCatalogLoader

  @snmp_trap_oid "1.3.6.1.6.3.1.1.4.1.0"
  @snmp_trap_community_oids ["1.3.6.1.6.3.18.1.4.0", ".1.3.6.1.6.3.18.1.4.0"]
  @trap_services ["snmp", "snmp-trap", "trapd"]

  @doc "Returns true if a log row looks like an SNMP trap record."
  @spec trap_row?(map()) :: boolean()
  def trap_row?(%{} = log) do
    attrs = parse_map(Map.get(log, "attributes"))
    service = log |> Map.get("service_name", "") |> to_string() |> String.downcase()

    is_map(Map.get(attrs, "snmp")) or service in @trap_services
  end

  def trap_row?(_), do: false

  @doc """
  Translates a single log row if it is an SNMP trap. Non-trap rows are returned
  unchanged. Always applies `SecretRedaction.redact_snmp_trap/1` first.

  Options:
  - `:lookup` - `fn oid_str -> {:ok, entry | nil} | {:error, term}` (defaults to `MibCatalogLoader.lookup_oid/1`)
  - `:severity` - `fn oid_str, entry -> String.t()` (defaults to `MibCatalogLoader.severity_for/2`)
  - `:digests` - `fn -> %{shipped: String.t() | nil, operator: String.t() | nil}` (defaults to `MibCatalogLoader.digests/0`)
  """
  @spec translate_log(map(), keyword()) :: map()
  def translate_log(log, opts \\ [])

  def translate_log(%{} = log, opts) do
    if trap_row?(log) do
      do_translate_trap(log, opts)
    else
      log
    end
  end

  def translate_log(other, _opts), do: other

  @doc "Translates a list of log rows."
  @spec translate_logs([map()], keyword()) :: [map()]
  def translate_logs(logs, opts \\ []) when is_list(logs) do
    Enum.map(logs, &translate_log(&1, opts))
  end

  @doc """
  Returns the structured translation summary map used by UI components such as
  the trap detail view.
  """
  @spec trap_view_model(map(), keyword()) :: map() | nil
  def trap_view_model(log, opts \\ [])

  def trap_view_model(%{} = log, opts) do
    if trap_row?(log) do
      translated = translate_log(log, opts)
      attrs = parse_map(Map.get(translated, "attributes"))
      snmp = Map.get(attrs, "snmp") || %{}
      trap = Map.get(snmp, "trap") || %{}
      varbinds = List.wrap(Map.get(snmp, "varbinds"))
      vars = Map.get(snmp, "vars") || %{}

      %{
        event_name: Map.get(translated, "event_name"),
        body: Map.get(translated, "body"),
        trap_oid: Map.get(trap, "oid"),
        trap_name: Map.get(trap, "name"),
        module: Map.get(trap, "module"),
        resolved?: Map.get(trap, "resolved") == true,
        severity: Map.get(trap, "severity") || Map.get(snmp, "severity") || "informational",
        source_ip: Map.get(translated, "source_ip") || Map.get(snmp, "source_ip"),
        device_uid: Map.get(attrs, "device_uid") || Map.get(translated, "source_device_uid"),
        varbinds: varbinds,
        vars: vars,
        catalog: Map.get(snmp, "catalog") || %{},
        partial?: Map.get(snmp, "partial") == true
      }
    end
  end

  def trap_view_model(_, _opts), do: nil

  @doc """
  Formats a varbind value using catalog enumerations, BITS labels, and units.
  """
  @spec display_value(term(), map() | nil) :: String.t()
  def display_value(value, nil), do: format_raw_value(value)

  def display_value(value, entry) when is_map(entry) do
    raw_str = format_raw_value(value)
    enumerations = Map.get(entry, :enumerations) || []
    is_bits? = Map.get(entry, :is_bits) == true
    units = Map.get(entry, :units)

    formatted =
      cond do
        enumerations != [] and is_bits? ->
          format_bits_value(value, enumerations, raw_str)

        enumerations != [] ->
          case parse_integer_value(value) do
            {:ok, int_val} ->
              case find_enum_label(enumerations, int_val) do
                nil -> raw_str
                label -> "#{label} (#{int_val})"
              end

            :error ->
              raw_str
          end

        true ->
          raw_str
      end

    if is_binary(units) and units != "" and not String.contains?(formatted, units) do
      "#{formatted} #{units}"
    else
      formatted
    end
  end

  # --- Internal --------------------------------------------------------------

  defp do_translate_trap(log, opts) do
    lookup_fn = Keyword.get(opts, :lookup, &MibCatalogLoader.lookup_oid/1)
    severity_fn = Keyword.get(opts, :severity, &MibCatalogLoader.severity_for/2)
    digests_fn = Keyword.get(opts, :digests, &MibCatalogLoader.digests/0)

    attrs = parse_map(Map.get(log, "attributes"))

    safe_log =
      log
      |> Map.put("attributes", attrs)
      |> SecretRedaction.redact_snmp_trap()

    safe_attrs = parse_map(Map.get(safe_log, "attributes"))
    snmp = Map.get(safe_attrs, "snmp") || %{}
    varbinds = translate_varbinds(List.wrap(Map.get(snmp, "varbinds")), lookup_fn)
    trap_oid = extract_trap_oid(snmp, varbinds)
    trap_info = resolve_trap(trap_oid, lookup_fn, severity_fn)
    vars = build_vars_map(varbinds)
    digests = digests_fn.()

    enriched_snmp =
      snmp
      |> Map.put("trap", trap_info)
      |> Map.put("varbinds", varbinds)
      |> Map.put("vars", vars)
      |> Map.put("severity", trap_info["severity"])
      |> Map.put("catalog", %{
        "shipped" => Map.get(digests, :shipped),
        "operator" => Map.get(digests, :operator)
      })

    enriched_attrs = Map.put(safe_attrs, "snmp", enriched_snmp)
    source_ip = Map.get(safe_log, "source_ip") || Map.get(snmp, "source_ip")

    safe_log
    |> Map.put("attributes", enriched_attrs)
    |> maybe_put_event_name(trap_info)
    |> maybe_put_body(trap_info, source_ip, varbinds)
  end

  defp extract_trap_oid(snmp, varbinds) do
    candidate =
      get_in(snmp, ["trap", "oid"]) ||
        Map.get(snmp, "trap_oid") ||
        find_trap_oid_varbind(varbinds)

    case candidate do
      oid when is_binary(oid) and oid != "" ->
        oid |> strip_value_prefix() |> normalize_oid()

      _ ->
        nil
    end
  end

  defp find_trap_oid_varbind(varbinds) do
    Enum.find_value(varbinds, fn vb ->
      oid = vb |> Map.get("oid", "") |> to_string() |> normalize_oid()

      if oid == @snmp_trap_oid do
        Map.get(vb, "value")
      end
    end)
  end

  defp resolve_trap(nil, _lookup_fn, _severity_fn) do
    %{
      "oid" => nil,
      "name" => nil,
      "module" => nil,
      "resolved" => false,
      "severity" => "informational"
    }
  end

  defp resolve_trap(oid, lookup_fn, severity_fn) do
    case safe_lookup(lookup_fn, oid) do
      {:ok, %{} = entry} ->
        %{
          "oid" => oid,
          "name" => Map.get(entry, :name),
          "module" => Map.get(entry, :module),
          "resolved" => true,
          "severity" => severity_fn.(oid, entry)
        }

      _ ->
        %{
          "oid" => oid,
          "name" => nil,
          "module" => nil,
          "resolved" => false,
          "severity" => severity_fn.(oid, nil)
        }
    end
  end

  defp translate_varbinds(varbinds, lookup_fn) do
    Enum.map(varbinds, fn
      %{} = vb -> translate_single_varbind(vb, lookup_fn)
      other -> other
    end)
  end

  defp translate_single_varbind(vb, lookup_fn) do
    raw_oid = vb |> Map.get("oid", "") |> to_string() |> String.trim()
    oid = normalize_oid(raw_oid)
    community? = raw_oid in @snmp_trap_community_oids or oid in @snmp_trap_community_oids

    entry =
      case safe_lookup(lookup_fn, oid) do
        {:ok, %{} = found} -> found
        _ -> nil
      end

    instance =
      case entry do
        %{instance: arcs} when is_list(arcs) and arcs != [] -> Enum.join(arcs, ".")
        _ -> nil
      end

    safe_value =
      if community? do
        SecretRedaction.redacted()
      else
        Map.get(vb, "value")
      end

    display =
      if community? do
        SecretRedaction.redacted()
      else
        display_value(safe_value, entry)
      end

    vb
    |> Map.put("oid", raw_oid)
    |> Map.put("value", safe_value)
    |> Map.put("name", entry && Map.get(entry, :name))
    |> Map.put("module", entry && Map.get(entry, :module))
    |> Map.put("instance", instance)
    |> Map.put("display_value", display)
    |> Map.put("units", entry && Map.get(entry, :units))
    |> Map.put("resolved", not is_nil(entry))
  end

  defp build_vars_map(varbinds) do
    named =
      for %{"name" => name, "oid" => oid} = vb <- varbinds,
          is_binary(name) and name != "",
          normalize_oid(oid) != @snmp_trap_oid,
          do: vb

    counts = Enum.frequencies_by(named, & &1["name"])

    Map.new(named, fn vb ->
      name = vb["name"]
      instance = vb["instance"]

      key =
        if Map.get(counts, name, 0) > 1 and is_binary(instance) and instance != "" do
          "#{name}.#{instance}"
        else
          name
        end

      {key, vb["display_value"]}
    end)
  end

  defp maybe_put_event_name(log, %{"resolved" => true, "name" => name, "module" => mod})
       when is_binary(name) and name != "" do
    existing = Map.get(log, "event_name")

    if is_binary(existing) and existing != "" and not numeric_oid?(existing) do
      log
    else
      event_name = if is_binary(mod) and mod != "", do: "#{mod}::#{name}", else: name
      Map.put(log, "event_name", event_name)
    end
  end

  defp maybe_put_event_name(log, _trap_info), do: log

  defp numeric_oid?(value) do
    Regex.match?(~r/\A\.?\d+(?:\.\d+)+\z/, String.trim(value))
  end

  defp maybe_put_body(log, %{"resolved" => true, "name" => name}, source_ip, varbinds)
       when is_binary(name) and name != "" do
    summary =
      varbinds
      |> Enum.reject(fn vb ->
        is_map(vb) and normalize_oid(to_string(Map.get(vb, "oid", ""))) == @snmp_trap_oid
      end)
      |> Enum.take(6)
      |> Enum.map_join(", ", fn vb ->
        label = Map.get(vb, "name") || Map.get(vb, "oid") || "varbind"
        val = Map.get(vb, "display_value") || format_raw_value(Map.get(vb, "value"))
        "#{label} #{val}"
      end)

    origin = if is_binary(source_ip) and source_ip != "", do: " from #{source_ip}", else: ""
    sentence = if summary == "", do: "#{name}#{origin}", else: "#{name}#{origin}: #{summary}"

    Map.put(log, "body", sentence)
  end

  defp maybe_put_body(log, _trap_info, _source_ip, _varbinds) do
    case Map.get(log, "body") do
      body when is_binary(body) ->
        Map.put(log, "body", String.replace_prefix(body, "SNMP trap ", ""))

      _ ->
        log
    end
  end

  defp safe_lookup(_lookup_fn, ""), do: {:ok, nil}

  defp safe_lookup(lookup_fn, oid) do
    lookup_fn.(oid)
  rescue
    _ -> {:ok, nil}
  end

  defp parse_map(%{} = map), do: map

  defp parse_map(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp parse_map(_), do: %{}

  defp normalize_oid(oid) do
    oid |> String.trim() |> String.trim_leading(".")
  end

  defp strip_value_prefix(raw) do
    case String.split(raw, ":", parts: 2) do
      [type, rest] when type in ["OID", "OBJECT IDENTIFIER"] -> String.trim(rest)
      _ -> String.trim(raw)
    end
  end

  defp format_raw_value(nil), do: ""

  defp format_raw_value(value) when is_binary(value),
    do: String.replace_prefix(value, "OCTET STRING: ", "")

  defp format_raw_value(value) when is_integer(value), do: Integer.to_string(value)
  defp format_raw_value(value), do: inspect(value)

  defp parse_integer_value(value) when is_integer(value), do: {:ok, value}

  defp parse_integer_value(value) when is_binary(value) do
    candidate =
      case String.split(value, ":", parts: 2) do
        [_type, rest] -> String.trim(rest)
        [only] -> String.trim(only)
      end

    case Integer.parse(candidate) do
      {int_val, ""} -> {:ok, int_val}
      _ -> :error
    end
  end

  defp parse_integer_value(_), do: :error

  defp find_enum_label(enumerations, int_val) do
    Enum.find_value(enumerations, fn
      {^int_val, label} -> label
      _ -> nil
    end)
  end

  defp format_bits_value(value, enumerations, fallback) do
    case parse_integer_value(value) do
      {:ok, int_val} when int_val >= 0 ->
        labels =
          for {bit, label} <- enumerations,
              bit >= 0,
              Bitwise.band(int_val, Bitwise.bsl(1, bit)) != 0,
              do: label

        if labels == [], do: fallback, else: Enum.join(labels, ", ")

      _ ->
        fallback
    end
  end
end
