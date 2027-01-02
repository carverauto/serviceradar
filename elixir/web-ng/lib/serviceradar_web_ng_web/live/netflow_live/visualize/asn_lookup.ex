defmodule ServiceRadarWebNGWeb.NetflowLive.Visualize.AsnLookup do
  @moduledoc false

  import ServiceRadarWebNGWeb.NetflowLive.Visualize.Params, only: [normalize_optional_string: 1]

  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.AsnLookup.Cache

  @known_rirs ~w(ARIN RIPE APNIC LACNIC AFRINIC)

  @doc """
  Parses a positive ASN from an integer or string (accepting an optional `"AS"` prefix).
  """
  def parse_asn(asn) when is_integer(asn) and asn > 0, do: asn

  def parse_asn(asn) when is_binary(asn) do
    trimmed =
      asn
      |> String.trim()
      |> String.replace(~r/^AS/i, "")

    case Integer.parse(trimmed) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  def parse_asn(_), do: nil

  def fetch_arin_asn(asn, opts \\ [])

  def fetch_arin_asn(asn, opts) when is_integer(asn) and asn > 0 do
    case Cache.get(asn) do
      {:hit, result} ->
        result

      :miss ->
        result = fetch_arin_asn_remote(asn, opts)
        Cache.put(asn, result)
        result
    end
  end

  def fetch_arin_asn(_, _opts), do: {:error, :invalid_asn}

  def fetch_asn_registry_data(asn, rir_hint \\ :auto, opts \\ [])

  def fetch_asn_registry_data(asn, rir_hint, opts) when is_integer(asn) and asn > 0 do
    cache_key = {:registry, asn}

    case Cache.get(cache_key) do
      {:hit, result} ->
        result

      :miss ->
        strategy = lookup_strategy(rir_hint)
        result = run_asn_lookup_strategy(asn, strategy, opts)
        Cache.put(cache_key, result)
        result
    end
  end

  def fetch_asn_registry_data(_asn, _rir_hint, _opts), do: {:error, :invalid_asn}

  def run_asn_lookup_strategy(asn, providers, opts \\ []) when is_list(providers) do
    do_run_strategy(asn, providers, opts, [])
  end

  defp do_run_strategy(_asn, [], _opts, errors) do
    errors = Enum.reverse(errors)
    {:error, {:lookup_failed, errors}}
  end

  defp do_run_strategy(asn, [provider | rest], opts, errors) do
    case run_asn_lookup(asn, provider, opts) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> do_run_strategy(asn, rest, opts, [{provider, reason} | errors])
    end
  end

  def run_asn_lookup(asn, provider, opts \\ [])
  def run_asn_lookup(asn, :arin, opts), do: fetch_arin_asn_remote(asn, opts)
  def run_asn_lookup(asn, :ripe, opts), do: fetch_ripe_asn(asn, opts)
  def run_asn_lookup(asn, :rdap, opts), do: fetch_rdap_asn(asn, opts)

  def lookup_strategy(:ripe), do: [:ripe, :arin, :rdap]
  def lookup_strategy(:arin), do: [:arin, :ripe, :rdap]
  def lookup_strategy(:rdap), do: [:rdap, :ripe, :arin]
  def lookup_strategy(_), do: [:arin, :ripe, :rdap]

  def normalize_rir_hint(value) when is_binary(value) do
    case String.trim(String.downcase(value)) do
      "ripe" -> :ripe
      "arin" -> :arin
      "apnic" -> :ripe
      "lacnic" -> :ripe
      "afrinic" -> :ripe
      "rdap" -> :rdap
      _ -> :auto
    end
  end

  def normalize_rir_hint(_), do: :auto

  def fetch_arin_asn_remote(asn, opts \\ [])

  def fetch_arin_asn_remote(asn, opts) when is_integer(asn) and asn > 0 do
    url = "https://whois.arin.net/rest/asn/AS#{asn}.json"

    case http_get(url, opts) do
      {:ok, %Req.Response{status: 200, body: %{"asn" => asn_payload}}} when is_map(asn_payload) ->
        {:ok, normalize_arin_asn(asn_payload)}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  def fetch_arin_asn_remote(_, _opts), do: {:error, :invalid_asn}

  def fetch_ripe_asn(asn, opts \\ [])

  def fetch_ripe_asn(asn, opts) when is_integer(asn) and asn > 0 do
    url = "https://stat.ripe.net/data/whois/data.json?resource=AS#{asn}"

    case http_get(url, opts) do
      {:ok, %Req.Response{status: 200, body: %{"data" => %{"records" => records} = payload}}}
      when is_list(records) ->
        authorities = Map.get(payload, "authorities")

        case normalize_ripe_asn(asn, records, authorities) do
          {:ok, data} -> {:ok, data}
          :not_found -> {:error, :not_found}
        end

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  def fetch_ripe_asn(_, _opts), do: {:error, :invalid_asn}

  def fetch_rdap_asn(asn, opts \\ [])

  def fetch_rdap_asn(asn, opts) when is_integer(asn) and asn > 0 do
    url = "https://rdap.org/autnum/#{asn}"

    case http_get(url, opts) do
      {:ok, %Req.Response{status: 200, body: %{} = payload}} ->
        case normalize_rdap_asn(asn, payload) do
          {:ok, data} -> {:ok, data}
          :not_found -> {:error, :not_found}
        end

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  def fetch_rdap_asn(_, _opts), do: {:error, :invalid_asn}

  # EgressClient, not the shared Finch pool (`ServiceRadar.HTTP.EgressProxy`).
  # Decodes a 200 body and follows redirects; other statuses pass through.
  defp http_get(url, extra_opts) do
    base_opts = [receive_timeout: 8_000, headers: [{"accept", "application/json"}]]
    EgressClient.fetch_json(url, Keyword.merge(base_opts, extra_opts))
  end

  def normalize_arin_asn(%{} = asn_payload) do
    org_ref = Map.get(asn_payload, "orgRef")
    start_as = arin_leaf_value(Map.get(asn_payload, "startAsNumber"))
    end_as = arin_leaf_value(Map.get(asn_payload, "endAsNumber"))

    %{
      source: "ARIN Whois-RWS",
      handle: arin_leaf_value(Map.get(asn_payload, "handle")),
      name: arin_leaf_value(Map.get(asn_payload, "name")),
      range: arin_as_range(start_as, end_as),
      country: nil,
      registration_date: arin_leaf_value(Map.get(asn_payload, "registrationDate")),
      update_date: arin_leaf_value(Map.get(asn_payload, "updateDate")),
      rdap_ref: arin_leaf_value(Map.get(asn_payload, "rdapRef")),
      ref: arin_leaf_value(Map.get(asn_payload, "ref")),
      org_handle: if(is_map(org_ref), do: Map.get(org_ref, "@handle")),
      org_name: if(is_map(org_ref), do: Map.get(org_ref, "@name")),
      org_ref: if(is_map(org_ref), do: Map.get(org_ref, "$")),
      comment: arin_comment(Map.get(asn_payload, "comment"))
    }
  end

  def normalize_ripe_asn(asn, records, authorities \\ nil)

  def normalize_ripe_asn(asn, records, authorities) when is_integer(asn) and is_list(records) do
    flat =
      records
      |> List.flatten()
      |> Enum.filter(&is_map/1)

    name = normalize_optional_string(ripe_record_value(flat, ["as-name", "ASName"]))
    org_name = normalize_optional_string(ripe_record_value(flat, ["org-name", "OrgName", "org"]))
    org_handle = normalize_optional_string(ripe_record_value(flat, ["org", "OrgId"]))
    descr = flat |> ripe_record_values(["descr", "Description", "remarks"]) |> Enum.join(" | ")
    comment = normalize_optional_string(descr)
    country = normalize_optional_string(ripe_record_value(flat, ["country", "Country"]))
    registration_date = normalize_optional_string(ripe_record_value(flat, ["RegDate", "created"]))
    update_date = normalize_optional_string(ripe_record_value(flat, ["Updated", "last-modified"]))

    if has_meaningful_asn_fields?([name, org_name, comment, country, registration_date, update_date]) do
      rir = ripe_source_rir(flat, authorities)
      source = if rir, do: "RIPE Stat Whois (#{rir})", else: "RIPE Stat Whois"

      ref =
        ripe_record_details_link(flat, ["aut-num", "ASHandle", "ASNumber"]) ||
          "https://stat.ripe.net/AS#{asn}"

      {:ok,
       %{
         source: source,
         handle: "AS#{asn}",
         name: name,
         range: "AS#{asn}",
         country: country,
         registration_date: registration_date,
         update_date: update_date,
         org_handle: org_handle,
         org_name: org_name,
         org_ref: nil,
         comment: comment,
         rdap_ref: nil,
         ref: normalize_optional_string(ref)
       }}
    else
      :not_found
    end
  end

  def normalize_ripe_asn(_asn, _records, _authorities), do: :not_found

  def normalize_rdap_asn(asn, %{} = payload) when is_integer(asn) and asn > 0 do
    handle = normalize_optional_string(Map.get(payload, "handle")) || "AS#{asn}"
    name = normalize_optional_string(Map.get(payload, "name"))
    country = normalize_optional_string(Map.get(payload, "country"))
    range = rdap_as_range(Map.get(payload, "startAutnum"), Map.get(payload, "endAutnum"), asn)
    {org_name, org_handle} = rdap_registrant_org(Map.get(payload, "entities"))
    comment = rdap_remarks(Map.get(payload, "remarks"))
    registration_date = rdap_event_date(Map.get(payload, "events"), ["registration"])
    update_date = rdap_event_date(Map.get(payload, "events"), ["last changed", "last update of RDAP database"])
    rdap_ref = rdap_link_href(Map.get(payload, "links"), "self")
    ref = rdap_link_href(Map.get(payload, "links"), "related") || rdap_ref

    if has_meaningful_asn_fields?([name, org_name, comment, country, registration_date, update_date]) do
      rir = rdap_source_rir(Map.get(payload, "port43"), rdap_ref)
      source = if rir, do: "RDAP (#{rir})", else: "RDAP"

      {:ok,
       %{
         source: source,
         handle: handle,
         name: name,
         range: range,
         country: country,
         registration_date: registration_date,
         update_date: update_date,
         org_handle: org_handle,
         org_name: org_name,
         org_ref: nil,
         comment: comment,
         rdap_ref: rdap_ref,
         ref: ref
       }}
    else
      :not_found
    end
  end

  def normalize_rdap_asn(_asn, _payload), do: :not_found

  defp has_meaningful_asn_fields?(values), do: Enum.any?(values, &(is_binary(&1) and &1 != ""))

  defp ripe_source_rir(records, authorities) do
    record_source = ripe_record_value(records, ["source"])

    cond do
      rir = normalize_rir_badge(record_source) -> rir
      is_list(authorities) -> Enum.find_value(authorities, &normalize_rir_badge/1)
      true -> nil
    end
  end

  defp normalize_rir_badge(value) when is_binary(value) do
    upper = value |> String.trim() |> String.upcase()
    Enum.find(@known_rirs, &String.contains?(upper, &1))
  end

  defp normalize_rir_badge(_), do: nil

  defp rdap_source_rir(port43, rdap_ref) do
    normalize_rir_badge(port43) || normalize_rir_badge(rdap_ref)
  end

  defp rdap_as_range(start_as, end_as, _asn) when is_integer(start_as) and is_integer(end_as) do
    if start_as == end_as, do: "AS#{start_as}", else: "AS#{start_as}-AS#{end_as}"
  end

  defp rdap_as_range(_start_as, _end_as, asn), do: "AS#{asn}"

  defp rdap_event_date(events, actions) when is_list(events) do
    Enum.find_value(events, fn
      %{"eventAction" => action, "eventDate" => date} when is_binary(action) and is_binary(date) ->
        if String.downcase(String.trim(action)) in actions, do: normalize_optional_string(date)

      _ ->
        nil
    end)
  end

  defp rdap_event_date(_events, _actions), do: nil

  defp rdap_remarks(remarks) when is_list(remarks) do
    remarks
    |> Enum.flat_map(fn
      %{"description" => lines} when is_list(lines) -> Enum.filter(lines, &is_binary/1)
      %{"title" => title} when is_binary(title) -> [title]
      _ -> []
    end)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(" | ")
    |> normalize_optional_string()
  end

  defp rdap_remarks(_remarks), do: nil

  defp rdap_link_href(links, rel) when is_list(links) do
    Enum.find_value(links, fn
      %{"rel" => link_rel, "href" => href} when is_binary(link_rel) and is_binary(href) ->
        if String.downcase(String.trim(link_rel)) == rel, do: normalize_optional_string(href)

      _ ->
        nil
    end)
  end

  defp rdap_link_href(_links, _rel), do: nil

  defp rdap_registrant_org(entities) when is_list(entities) do
    entity =
      Enum.find(entities, fn
        %{"roles" => roles} when is_list(roles) -> "registrant" in roles
        _ -> false
      end) || Enum.find(entities, &is_map/1)

    case entity do
      %{} = org ->
        {rdap_vcard_fn(Map.get(org, "vcardArray")), normalize_optional_string(Map.get(org, "handle"))}

      _ ->
        {nil, nil}
    end
  end

  defp rdap_registrant_org(_entities), do: {nil, nil}

  defp rdap_vcard_fn(["vcard", entries]) when is_list(entries) do
    Enum.find_value(entries, fn
      ["fn", _params, _type, value] when is_binary(value) -> normalize_optional_string(value)
      _ -> nil
    end)
  end

  defp rdap_vcard_fn(_), do: nil

  def ripe_record_value(records, keys) when is_list(records) and is_list(keys) do
    Enum.find_value(records, fn
      %{"key" => key, "value" => value} when is_binary(key) and is_binary(value) ->
        if key in keys, do: String.trim(value)

      _ ->
        nil
    end)
  end

  def ripe_record_values(records, keys) when is_list(records) and is_list(keys) do
    records
    |> Enum.flat_map(fn
      %{"key" => key, "value" => value} when is_binary(key) and is_binary(value) ->
        if Enum.member?(keys, key), do: [String.trim(value)], else: []

      _ ->
        []
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def ripe_record_details_link(records, keys) when is_list(records) and is_list(keys) do
    Enum.find_value(records, fn
      %{"key" => key, "details_link" => value} when is_binary(key) and is_binary(value) ->
        if key in keys, do: String.trim(value)

      _ ->
        nil
    end)
  end

  def arin_leaf_value(%{"$" => value}) when is_binary(value), do: String.trim(value)
  def arin_leaf_value(value) when is_binary(value), do: String.trim(value)
  def arin_leaf_value(_), do: nil

  def arin_comment(%{"line" => lines}) when is_list(lines) do
    lines
    |> Enum.map(&arin_leaf_value/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
    |> normalize_optional_string()
  end

  def arin_comment(%{"line" => line}) do
    arin_leaf_value(line)
  end

  def arin_comment(_), do: nil

  def arin_as_range(start_as, end_as) when is_binary(start_as) and is_binary(end_as) do
    if start_as == end_as, do: "AS#{start_as}", else: "AS#{start_as}-AS#{end_as}"
  end

  def arin_as_range(_start_as, _end_as), do: nil

  def asn_error_text(:invalid_asn), do: "Invalid ASN."
  def asn_error_text(:not_found), do: "ASN not found in ARIN, RIPE, or RDAP registries."

  def asn_error_text({:lookup_failed, errors}) when is_list(errors) do
    if errors != [] and Enum.all?(errors, &match?({_, :not_found}, &1)) do
      "ASN not found in ARIN, RIPE, or RDAP registries."
    else
      "ASN lookup failed across ARIN, RIPE, and RDAP registries."
    end
  end

  def asn_error_text(_), do: "ASN lookup failed across ARIN, RIPE, and RDAP registries."

  # Use country as a cheap first-pass hint:
  # - US/CA usually ARIN first
  # - everything else RIPE first, with ARIN + RDAP fallback
  def asn_rir_hint(country_code) when is_binary(country_code) do
    case country_code |> String.trim() |> String.upcase() do
      "US" -> "arin"
      "CA" -> "arin"
      "" -> "auto"
      _ -> "ripe"
    end
  end

  def asn_rir_hint(_), do: "auto"
end
