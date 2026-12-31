defmodule ServiceRadar.Inventory.DeviceLocation do
  @moduledoc """
  Shared domain service for canonical device geographic location state.

  Coordinates are stored in `platform.ocsf_devices.metadata` (`latitude`,
  `longitude`, `site_code`, `site_name`, `location_source`, `location_pinned`)
  and synchronized into the PostGIS `platform.ocsf_devices.location`
  (`geography(Point, 4326)`) column by the `device_location_sync` trigger.

  Both the HTTP/JSON API and Device Details LiveView call this module so
  validation, RBAC authorization, pin precedence, and audit logging stay in one
  place.
  """

  alias Ash.Error.Forbidden
  alias Ash.Error.Query.NotFound
  alias Ash.Resource.Change
  alias Ash.Scope.ToOpts
  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo

  @type geojson_point :: %{String.t() => String.t() | [float()]}
  @type location_view :: %{
          location: geojson_point() | nil,
          latitude: float() | nil,
          longitude: float() | nil,
          site_code: String.t() | nil,
          site_name: String.t() | nil,
          location_source: String.t() | nil,
          location_pinned: boolean()
        }
  @type validation_error ::
          :missing_coordinates
          | :partial_coordinates
          | :invalid_coordinates
          | :latitude_out_of_range
          | :longitude_out_of_range
          | :null_island
          | :invalid_site_code
          | :invalid_site_name
          | :invalid_location_pinned

  @doc """
  Validates a latitude/longitude pair.

  Accepts floats, integers, and numeric strings within `lat in [-90, 90]` and
  `lon in [-180, 180]`, excluding Null Island `(0, 0)`. Equator `(0, lon)` and
  prime-meridian `(lat, 0)` pairs are valid.
  """
  @spec validate_coordinates(term(), term()) ::
          {:ok, {float(), float()}} | {:error, validation_error()}
  def validate_coordinates(lat, lon) do
    case {parse_coordinate(lat), parse_coordinate(lon)} do
      {:blank, :blank} ->
        {:error, :missing_coordinates}

      {:blank, _} ->
        {:error, :partial_coordinates}

      {_, :blank} ->
        {:error, :partial_coordinates}

      {{:ok, lat_f}, {:ok, lon_f}} ->
        lat_f = normalize_zero(lat_f)
        lon_f = normalize_zero(lon_f)

        cond do
          lat_f < -90.0 or lat_f > 90.0 -> {:error, :latitude_out_of_range}
          lon_f < -180.0 or lon_f > 180.0 -> {:error, :longitude_out_of_range}
          lat_f == 0.0 and lon_f == 0.0 -> {:error, :null_island}
          true -> {:ok, {lat_f, lon_f}}
        end

      _ ->
        {:error, :invalid_coordinates}
    end
  end

  @doc """
  Extracts the canonical 7-field geographic view from a device struct/map or a
  raw metadata map.
  """
  @spec extract(map() | nil) :: location_view()
  def extract(device_or_metadata) when is_map(device_or_metadata) do
    metadata = unwrap_metadata(device_or_metadata)

    {lat, lon, point} =
      case validate_coordinates(
             meta_get(metadata, "latitude"),
             meta_get(metadata, "longitude")
           ) do
        {:ok, {lat_f, lon_f}} ->
          {lat_f, lon_f, %{"type" => "Point", "coordinates" => [lon_f, lat_f]}}

        {:error, _reason} ->
          {nil, nil, nil}
      end

    %{
      location: point,
      latitude: lat,
      longitude: lon,
      site_code: normalize_string(meta_get(metadata, "site_code")),
      site_name: normalize_string(meta_get(metadata, "site_name")),
      location_source: normalize_source(meta_get(metadata, "location_source")),
      location_pinned: pinned?(metadata)
    }
  end

  def extract(_other), do: empty_view()

  @doc """
  Returns `true` when metadata carries `location_pinned: true` (or `"true"`).
  """
  @spec pinned?(map() | nil) :: boolean()
  def pinned?(metadata) when is_map(metadata) do
    case meta_get(metadata, "location_pinned") do
      true -> true
      value when is_binary(value) -> String.downcase(String.trim(value)) == "true"
      _ -> false
    end
  end

  def pinned?(_other), do: false

  @doc """
  Normalizes a discovery/sync source name for `location_source`.

  Sync paths are never permitted to claim `"manual"`.
  """
  @spec normalize_sync_source(term()) :: String.t() | nil
  def normalize_sync_source(source) do
    case normalize_source(source) do
      nil -> nil
      "manual" -> "plugin"
      normalized -> normalized
    end
  end

  @doc """
  Reads canonical geographic location for `uid`, enforcing `devices.view`.
  """
  @spec get(term(), String.t()) ::
          {:ok, location_view()} | {:error, :not_found | :forbidden | term()}
  def get(scope, uid) when is_binary(uid) do
    with {:ok, device} <- fetch_device(scope, uid) do
      {:ok, extract(device)}
    end
  end

  def get(_scope, _uid), do: {:error, :not_found}

  @doc """
  Updates canonical geographic location for `uid` as a manual operator override,
  enforcing `devices.update`, validating coordinates, and emitting an audit event.

  `location_source` is always set to `"manual"`. `location_pinned` defaults to
  `true` unless explicitly passed as `false`.
  """
  @spec update(term(), String.t(), map()) ::
          {:ok, location_view()}
          | {:error, :not_found | :forbidden | validation_error() | term()}
  def update(scope, uid, params) when is_binary(uid) and is_map(params) do
    opts = ash_opts(scope)

    with {:ok, device} <- fetch_device(scope, uid),
         {:ok, {lat, lon}} <-
           validate_coordinates(fetch_raw(params, :latitude), fetch_raw(params, :longitude)),
         {:ok, args} <- build_update_args(lat, lon, params),
         {:ok, updated} <-
           device
           |> Ash.Changeset.for_update(:update_location, args, opts)
           |> Ash.update(opts) do
      view = extract(updated)
      emit_audit(:update, scope, uid, updated, view)
      {:ok, view}
    else
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  end

  def update(_scope, _uid, _params), do: {:error, :invalid_coordinates}

  @doc """
  Clears geographic coordinates for `uid`, enforcing `devices.update` and
  emitting an audit event while preserving site identity (`site_code` / `site_name`).
  """
  @spec clear(term(), String.t()) ::
          {:ok, location_view()} | {:error, :not_found | :forbidden | term()}
  def clear(scope, uid) when is_binary(uid) do
    opts = ash_opts(scope)

    with {:ok, device} <- fetch_device(scope, uid),
         {:ok, updated} <-
           device
           |> Ash.Changeset.for_update(:clear_location, %{}, opts)
           |> Ash.update(opts) do
      view = extract(updated)
      emit_audit(:delete, scope, uid, updated, view)
      {:ok, view}
    else
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  end

  def clear(_scope, _uid), do: {:error, :not_found}

  @doc false
  def format_validation_error(:missing_coordinates),
    do: "both latitude and longitude are required"

  def format_validation_error(:partial_coordinates),
    do: "both latitude and longitude must be provided together"

  def format_validation_error(:latitude_out_of_range), do: "latitude must be between -90 and 90"

  def format_validation_error(:longitude_out_of_range),
    do: "longitude must be between -180 and 180"

  def format_validation_error(:null_island), do: "coordinates (0, 0) are not allowed"

  def format_validation_error(:invalid_coordinates),
    do: "latitude and longitude must be valid numbers"

  def format_validation_error(:invalid_site_code),
    do: "site_code must be a string or null"

  def format_validation_error(:invalid_site_name),
    do: "site_name must be a string or null"

  def format_validation_error(:invalid_location_pinned),
    do: "location_pinned must be a boolean"

  def format_validation_error(other), do: inspect(other)

  @doc false
  def apply_metadata_patch(record, patch, remove_keys) do
    remove_keys = Enum.uniq(List.wrap(remove_keys))

    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata =
             (COALESCE(metadata, '{}'::jsonb) - CAST($3 AS text[])) || CAST($2 AS jsonb)
           WHERE uid = $1 AND deleted_at IS NULL
           RETURNING metadata
           """,
           [record.uid, patch, remove_keys]
         ) do
      {:ok, %{rows: [[merged]]}} ->
        {:ok, %{record | metadata: merged}}

      {:ok, %{rows: []}} ->
        {:error, NotFound.exception(primary_key: %{uid: record.uid})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def remove_metadata_keys(record, remove_keys) do
    remove_keys = Enum.uniq(List.wrap(remove_keys))

    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata = COALESCE(metadata, '{}'::jsonb) - CAST($2 AS text[])
           WHERE uid = $1 AND deleted_at IS NULL
           RETURNING metadata
           """,
           [record.uid, remove_keys]
         ) do
      {:ok, %{rows: [[merged]]}} ->
        {:ok, %{record | metadata: merged}}

      {:ok, %{rows: []}} ->
        {:error, NotFound.exception(primary_key: %{uid: record.uid})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defmodule Calculation do
    @moduledoc false
    use Ash.Resource.Calculation

    alias ServiceRadar.Inventory.DeviceLocation

    @allowed_fields [
      :location,
      :latitude,
      :longitude,
      :site_code,
      :site_name,
      :location_source,
      :location_pinned
    ]

    @impl true
    def init(opts) do
      case Keyword.fetch(opts, :field) do
        {:ok, field} when field in @allowed_fields ->
          {:ok, opts}

        other ->
          {:error, "invalid device location calculation field: #{inspect(other)}"}
      end
    end

    @impl true
    def load(_query, _opts, _context), do: [:metadata]

    @impl true
    def calculate(records, opts, _context) do
      field = Keyword.fetch!(opts, :field)

      {:ok,
       Enum.map(records, fn record ->
         record |> DeviceLocation.extract() |> Map.get(field)
       end)}
    end
  end

  defmodule UpdateChange do
    @moduledoc false
    use Change

    alias ServiceRadar.Inventory.DeviceLocation

    @impl true
    def change(changeset, _opts, _context) do
      lat = Ash.Changeset.get_argument(changeset, :latitude)
      lon = Ash.Changeset.get_argument(changeset, :longitude)
      pinned = Ash.Changeset.get_argument(changeset, :location_pinned)

      case DeviceLocation.validate_coordinates(lat, lon) do
        {:ok, {lat_f, lon_f}} ->
          patch = %{
            "latitude" => lat_f,
            "longitude" => lon_f,
            "location_source" => "manual",
            "location_pinned" => if(is_boolean(pinned), do: pinned, else: true)
          }

          {patch, remove_keys} =
            changeset
            |> apply_site_arg(:site_code, "site_code", {patch, []})
            |> then(&apply_site_arg(changeset, :site_name, "site_name", &1))

          Ash.Changeset.after_action(changeset, fn _changeset, record ->
            DeviceLocation.apply_metadata_patch(record, patch, remove_keys)
          end)

        {:error, reason} ->
          Ash.Changeset.add_error(changeset,
            field: :latitude,
            message: DeviceLocation.format_validation_error(reason)
          )
      end
    end

    @impl true
    def atomic(changeset, opts, context) do
      {:ok, change(changeset, opts, context)}
    end

    defp apply_site_arg(changeset, arg_name, meta_key, {patch, remove_keys}) do
      case Ash.Changeset.fetch_argument(changeset, arg_name) do
        :error ->
          {patch, remove_keys}

        {:ok, value} when is_binary(value) ->
          case String.trim(value) do
            "" -> {patch, [meta_key | remove_keys]}
            trimmed -> {Map.put(patch, meta_key, trimmed), remove_keys}
          end

        {:ok, nil} ->
          {patch, [meta_key | remove_keys]}

        {:ok, _other} ->
          {patch, remove_keys}
      end
    end
  end

  defmodule ClearChange do
    @moduledoc false
    use Change

    alias ServiceRadar.Inventory.DeviceLocation

    @base_keys ~w(latitude longitude location_source location_pinned)

    @impl true
    def change(changeset, _opts, _context) do
      Ash.Changeset.after_action(changeset, fn _changeset, record ->
        DeviceLocation.remove_metadata_keys(record, @base_keys)
      end)
    end

    @impl true
    def atomic(changeset, opts, context) do
      {:ok, change(changeset, opts, context)}
    end
  end

  defp fetch_device(scope, uid) do
    case Device.get_by_uid(uid, false, ash_opts(scope)) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, device} -> {:ok, device}
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  end

  defp build_update_args(lat, lon, params) do
    with {:ok, location_pinned} <- parse_pinned_param(params),
         {:ok, args} <-
           maybe_put_site_arg(
             %{latitude: lat, longitude: lon, location_pinned: location_pinned},
             params,
             :site_code,
             :invalid_site_code
           ),
         {:ok, args} <- maybe_put_site_arg(args, params, :site_name, :invalid_site_name) do
      {:ok, args}
    end
  end

  defp maybe_put_site_arg(args, params, key, error_atom) do
    case fetch_param(params, key) do
      :error -> {:ok, args}
      {:ok, nil} -> {:ok, Map.put(args, key, nil)}
      {:ok, value} when is_binary(value) -> {:ok, Map.put(args, key, String.trim(value))}
      {:ok, _other} -> {:error, error_atom}
    end
  end

  defp parse_pinned_param(params) do
    case fetch_param(params, :location_pinned) do
      :error ->
        {:ok, true}

      {:ok, nil} ->
        {:ok, true}

      {:ok, value} when is_boolean(value) ->
        {:ok, value}

      {:ok, value} when is_binary(value) ->
        case String.downcase(String.trim(value)) do
          "true" -> {:ok, true}
          "false" -> {:ok, false}
          _ -> {:error, :invalid_location_pinned}
        end

      {:ok, _other} ->
        {:error, :invalid_location_pinned}
    end
  end

  defp unwrap_metadata(%{metadata: metadata}) when is_map(metadata), do: metadata
  defp unwrap_metadata(%{"metadata" => metadata}) when is_map(metadata), do: metadata
  defp unwrap_metadata(%{metadata: nil}), do: %{}
  defp unwrap_metadata(%{"metadata" => nil}), do: %{}
  defp unwrap_metadata(metadata) when is_map(metadata), do: metadata

  defp meta_get(metadata, key) when is_map(metadata) do
    case Map.fetch(metadata, key) do
      {:ok, value} -> value
      :error -> Map.get(metadata, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp fetch_raw(params, key) do
    case fetch_param(params, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp fetch_param(params, key) when is_atom(key) do
    str_key = Atom.to_string(key)

    cond do
      Map.has_key?(params, key) -> {:ok, Map.get(params, key)}
      Map.has_key?(params, str_key) -> {:ok, Map.get(params, str_key)}
      true -> :error
    end
  end

  defp parse_coordinate(nil), do: :blank

  defp parse_coordinate(value) when is_integer(value), do: {:ok, value * 1.0}

  defp parse_coordinate(value) when is_float(value), do: {:ok, value}

  defp parse_coordinate(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        :blank

      trimmed ->
        case Float.parse(trimmed) do
          {parsed, ""} -> {:ok, parsed}
          _ -> :error
        end
    end
  end

  defp parse_coordinate(_other), do: :error

  defp normalize_zero(value) when value == 0.0, do: 0.0
  defp normalize_zero(value), do: value

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_other), do: nil

  defp normalize_source(value) do
    case normalize_string(value) do
      nil -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp empty_view do
    %{
      location: nil,
      latitude: nil,
      longitude: nil,
      site_code: nil,
      site_name: nil,
      location_source: nil,
      location_pinned: false
    }
  end

  defp ash_opts(nil), do: [authorize?: true]
  defp ash_opts(opts) when is_list(opts), do: opts

  defp ash_opts(scope) do
    if ToOpts.impl_for(scope) do
      [scope: scope]
    else
      [actor: scope]
    end
  end

  defp normalize_error(%Forbidden{}), do: :forbidden
  defp normalize_error(%NotFound{}), do: :not_found

  defp normalize_error(%{errors: errors} = error) when is_list(errors) do
    cond do
      Enum.any?(errors, &match?(%Forbidden{}, &1)) -> :forbidden
      Enum.any?(errors, &match?(%NotFound{}, &1)) -> :not_found
      true -> error
    end
  end

  defp normalize_error(other), do: other

  defp emit_audit(action, scope, uid, device, details) do
    AuditWriter.write_async(
      action: action,
      resource_type: "device_location",
      resource_id: uid,
      resource_name: device.name || device.hostname || uid,
      actor: extract_actor(scope),
      details: details
    )
  end

  defp extract_actor(nil), do: nil
  defp extract_actor(opts) when is_list(opts), do: extract_actor(Keyword.get(opts, :actor))

  defp extract_actor(scope) when is_map(scope) do
    user =
      case ToOpts.impl_for(scope) do
        nil -> scope
        _impl -> scope |> ToOpts.get_actor() |> unwrap_actor()
      end

    case user do
      %{id: _id} = actor -> Map.take(actor, [:id, :email])
      %{"id" => _id} = actor -> %{id: actor["id"], email: actor["email"]}
      _ -> nil
    end
  end

  defp extract_actor(_other), do: nil

  defp unwrap_actor({:ok, actor}), do: actor
  defp unwrap_actor(_), do: nil
end
