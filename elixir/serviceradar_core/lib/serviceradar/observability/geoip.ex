defmodule ServiceRadar.Observability.GeoIP do
  @moduledoc """
  GeoIP/ASN enrichment using local GeoLite2 MMDB databases (no external calls).

  Lookups are performed via `Geolix` which reads the MMDBs configured in
  `config/runtime.exs`.
  """

  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime

  require Logger

  @geolix_loaded_key {__MODULE__, :geolix_loaded}
  @city_db_id :geolite2_city
  @city_filename "GeoLite2-City.mmdb"

  @type geo_asn :: %{
          optional(:asn) => integer(),
          optional(:as_org) => String.t(),
          optional(:country_iso2) => String.t(),
          optional(:country_name) => String.t(),
          optional(:region) => String.t(),
          optional(:city) => String.t(),
          optional(:latitude) => float(),
          optional(:longitude) => float(),
          optional(:timezone) => String.t()
        }

  @doc """
  Ensures the Geolix application is started and configured databases are loaded.

  This is safe to call repeatedly; it memoizes successful loads for the current node.
  """
  @spec ensure_loaded() :: :ok | {:error, term()}
  def ensure_loaded do
    if :persistent_term.get(@geolix_loaded_key, false) do
      :ok
    else
      case load_all_databases() do
        :ok ->
          :persistent_term.put(@geolix_loaded_key, true)
          :ok

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Forces a reload of the configured Geolix databases.
  """
  @spec reload() :: :ok | {:error, term()}
  def reload do
    :persistent_term.put(@geolix_loaded_key, false)
    ensure_loaded()
  end

  @doc """
  Returns true when GeoLite2 City enrichment is enabled by runtime settings and
  the `GeoLite2-City.mmdb` file is available on disk.
  """
  @spec city_enabled?() :: boolean()
  def city_enabled? do
    @city_db_id |> to_toggle_key() |> RuntimeFeatureSettingsRuntime.enabled?()
  end

  @doc """
  Dynamically loads or unloads `:geolite2_city` in Geolix to match the current
  `geolite_city_enabled` runtime feature setting. Safe to call when the MMDB
  file is missing or Geolix is not yet started.
  """
  @spec sync_city_database() :: :ok | {:error, term()}
  def sync_city_database do
    if RuntimeFeatureSettingsRuntime.value(:geolite_city_enabled) do
      case city_database_spec() do
        %{source: source} = db when is_binary(source) ->
          if File.regular?(source) do
            load_city_database(db)
          else
            unload_city_database()
            Logger.debug("GeoIP: GeoLite2-City.mmdb is unavailable at #{source}")
            :ok
          end

        nil ->
          unload_city_database()
          :ok
      end
    else
      unload_city_database()
      :ok
    end
  end

  @doc """
  Resolves the `:geolite2_city` Geolix database spec from explicit config or by
  deriving `GeoLite2-City.mmdb` beside the configured GeoLite2 databases.
  """
  @spec city_database_spec() :: map() | nil
  def city_database_spec do
    candidates = candidate_databases()

    case Enum.find(candidates, &city_db_entry?/1) do
      %{} = spec ->
        spec

      nil ->
        case Enum.find_value(candidates, &sibling_city_source/1) || configured_mmdb_dir_city() do
          source when is_binary(source) and source != "" ->
            %{id: @city_db_id, adapter: Geolix.Adapter.MMDB2, source: source}

          _ ->
            nil
        end
    end
  end

  @spec lookup(String.t()) :: {:ok, geo_asn()} | {:error, term()}
  def lookup(ip) when is_binary(ip) do
    with {:ok, ip_tuple} <- parse_ip(ip) do
      _ = ensure_loaded()
      result = Geolix.lookup(ip_tuple)

      # Geolix returns a map keyed by configured database ids (atoms).
      asn = normalize_asn(Map.get(result, :geolite2_asn))
      city = normalize_city(Map.get(result, :geolite2_city))
      country = normalize_country(Map.get(result, :geolite2_country))

      {:ok, Map.merge(asn, Map.merge(city, country))}
    end
  rescue
    e ->
      {:error, e}
  end

  def lookup(_), do: {:error, :invalid_ip}

  @doc """
  Returns only the Geolix database specs whose source files exist on disk.
  """
  @spec present_databases([map()]) :: [map()]
  def present_databases(databases) when is_list(databases) do
    Enum.filter(databases, fn
      %{source: source} when is_binary(source) -> File.regular?(source)
      _ -> false
    end)
  end

  defp candidate_databases do
    Application.get_env(
      :serviceradar_core,
      :geolite_databases,
      Application.get_env(:geolix, :databases, [])
    )
  end

  defp load_all_databases do
    with {:ok, _} <- ensure_started(:geolix),
         {:ok, _} <- ensure_started(:mmdb2_decoder) do
      databases = present_databases(runtime_candidate_databases())
      Application.put_env(:geolix, :databases, databases)

      # `Geolix.reload_databases/0` only reloads already-loaded DBs; ensure each configured
      # DB is loaded at least once for this node.
      databases
      |> Enum.filter(&is_map/1)
      |> Enum.each(&load_single_database/1)

      :ok
    else
      {:error, _} = err ->
        err
    end
  end

  defp runtime_candidate_databases do
    candidates = candidate_databases()
    city_on? = RuntimeFeatureSettingsRuntime.value(:geolite_city_enabled)

    filtered =
      if city_on? do
        candidates
      else
        Enum.reject(candidates, &city_db_entry?/1)
      end

    if city_on? and not Enum.any?(filtered, &city_db_entry?/1) do
      case city_database_spec() do
        %{} = spec -> filtered ++ [spec]
        nil -> filtered
      end
    else
      filtered
    end
  end

  defp load_city_database(db) do
    with {:ok, _} <- ensure_started(:geolix),
         {:ok, _} <- ensure_started(:mmdb2_decoder) do
      current = Application.get_env(:geolix, :databases, [])
      updated = Enum.reject(current, &city_db_entry?/1) ++ [db]
      Application.put_env(:geolix, :databases, updated)
      load_single_database(db)
      :ok
    end
  end

  defp unload_city_database do
    current = Application.get_env(:geolix, :databases, [])
    updated = Enum.reject(current, &city_db_entry?/1)

    if updated != current do
      Application.put_env(:geolix, :databases, updated)
    end

    if geolix_started?() do
      _ = Geolix.unload_database(@city_db_id)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp load_single_database(db) do
    case Geolix.load_database(db) do
      :ok ->
        :ok

      {:error, :enoent} ->
        Logger.debug("GeoIP: configured database is unavailable",
          id: Map.get(db, :id),
          source: Map.get(db, :source)
        )

      {:error, reason} ->
        log_database_failure(db, reason)

      unexpected ->
        log_database_failure(db, {:unexpected_result, unexpected})
    end
  rescue
    e ->
      log_database_failure(db, Exception.message(e))
  end

  defp city_db_entry?(%{id: @city_db_id}), do: true
  defp city_db_entry?(%{"id" => "geolite2_city"}), do: true
  defp city_db_entry?(entry) when is_map(entry), do: Map.get(entry, :id) == "geolite2_city"
  defp city_db_entry?(_other), do: false

  defp sibling_city_source(entry) when is_map(entry) do
    case Map.get(entry, :source) || Map.get(entry, "source") do
      source when is_binary(source) and source != "" ->
        Path.join(Path.dirname(source), @city_filename)

      _ ->
        nil
    end
  end

  defp sibling_city_source(_other), do: nil

  defp configured_mmdb_dir_city do
    case Application.get_env(:serviceradar_core, :geolite_mmdb_dir) do
      dir when is_binary(dir) and dir != "" -> Path.join(dir, @city_filename)
      _ -> nil
    end
  end

  defp geolix_started? do
    Enum.any?(Application.started_applications(), fn {app, _desc, _vsn} -> app == :geolix end)
  end

  defp to_toggle_key(@city_db_id), do: :geolite_city_enabled

  defp log_database_failure(db, reason) do
    Logger.warning("GeoIP: failed to load configured database",
      id: Map.get(db, :id),
      source: Map.get(db, :source),
      error: inspect(reason)
    )
  end

  defp ensure_started(app) when is_atom(app) do
    case :application.ensure_all_started(app) do
      {:ok, _apps} -> {:ok, app}
      {:error, {failed, reason}} -> {:error, {failed, reason}}
    end
  end

  defp parse_ip(ip) when is_binary(ip) do
    ip = ip |> String.trim() |> String.split("/", parts: 2) |> List.first()

    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, tuple} -> {:ok, tuple}
      {:error, _} -> {:error, :invalid_ip}
    end
  end

  defp normalize_asn(nil), do: %{}

  defp normalize_asn(%Geolix.Adapter.MMDB2.Result.ASN{} = data) do
    %{}
    |> maybe_put(:asn, Map.get(data, :autonomous_system_number))
    |> maybe_put(:as_org, normalize_string(Map.get(data, :autonomous_system_organization)))
  end

  defp normalize_asn(%{} = data) do
    asn =
      data
      |> get_in(["autonomous_system_number"])
      |> case do
        n when is_integer(n) -> n
        _ -> nil
      end

    as_org =
      data
      |> get_in(["autonomous_system_organization"])
      |> case do
        v when is_binary(v) and v != "" -> v
        _ -> nil
      end

    %{}
    |> maybe_put(:asn, asn)
    |> maybe_put(:as_org, as_org)
  end

  defp normalize_asn(_), do: %{}

  defp normalize_country(nil), do: %{}

  defp normalize_country(%Geolix.Adapter.MMDB2.Result.Country{} = data) do
    country = Map.get(data, :country)

    iso2 =
      case country do
        %{iso_code: code} -> code
        _ -> nil
      end

    name =
      case country do
        %{name: v} when is_binary(v) and v != "" ->
          v

        %{names: %{} = names} ->
          Map.get(names, :en) || Map.get(names, "en")

        _ ->
          nil
      end

    %{}
    |> maybe_put(:country_iso2, normalize_string(iso2))
    |> maybe_put(:country_name, normalize_string(name))
  end

  defp normalize_country(%{} = data) do
    iso2 = get_in(data, ["country", "iso_code"])
    name = get_in(data, ["country", "names", "en"])

    %{}
    |> maybe_put(:country_iso2, normalize_string(iso2))
    |> maybe_put(:country_name, normalize_string(name))
  end

  defp normalize_country(_), do: %{}

  defp normalize_city(nil), do: %{}

  defp normalize_city(%Geolix.Adapter.MMDB2.Result.City{} = data) do
    city = city_name_from_struct(Map.get(data, :city))
    region = region_name_from_struct(Map.get(data, :subdivisions))
    {lat, lon, tz} = location_from_struct(Map.get(data, :location))

    %{}
    |> maybe_put(:city, normalize_string(city))
    |> maybe_put(:region, normalize_string(region))
    |> maybe_put(:latitude, lat)
    |> maybe_put(:longitude, lon)
    |> maybe_put(:timezone, normalize_string(tz))
  end

  defp normalize_city(%{} = data) do
    city = get_in(data, ["city", "names", "en"])
    # MaxMind uses `subdivisions` list; take first for "region".
    region = get_in(data, ["subdivisions", Access.at(0), "names", "en"])

    {lat, lon} =
      case get_in(data, ["location"]) do
        %{"latitude" => lat, "longitude" => lon} when is_number(lat) and is_number(lon) ->
          {lat * 1.0, lon * 1.0}

        _ ->
          {nil, nil}
      end

    tz = get_in(data, ["location", "time_zone"])

    %{}
    |> maybe_put(:city, normalize_string(city))
    |> maybe_put(:region, normalize_string(region))
    |> maybe_put(:latitude, lat)
    |> maybe_put(:longitude, lon)
    |> maybe_put(:timezone, normalize_string(tz))
  end

  defp normalize_city(_), do: %{}

  defp city_name_from_struct(nil), do: nil

  defp city_name_from_struct(%{name: v}) when is_binary(v) and v != "", do: v

  defp city_name_from_struct(%{names: %{} = names}),
    do: Map.get(names, :en) || Map.get(names, "en")

  defp city_name_from_struct(_), do: nil

  defp region_name_from_struct([%{name: v} | _]) when is_binary(v) and v != "", do: v

  defp region_name_from_struct([%{names: %{} = names} | _]),
    do: Map.get(names, :en) || Map.get(names, "en")

  defp region_name_from_struct(_), do: nil

  defp location_from_struct(%{latitude: lat, longitude: lon, time_zone: tz})
       when is_number(lat) and is_number(lon),
       do: {lat * 1.0, lon * 1.0, tz}

  defp location_from_struct(_), do: {nil, nil, nil}

  defp normalize_string(v) when is_binary(v) do
    v = String.trim(v)
    if v == "", do: nil, else: v
  end

  defp normalize_string(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
