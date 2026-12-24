defmodule ServiceRadar.Camera.TimelineVisibility do
  @moduledoc """
  Validation and normalization helpers for per-camera recording timeline event
  visibility defaults (`muted_labels`, `muted_sources`, `min_severity`).

  Visibility defaults control what appears on `/cameras/:camera_source_id/recordings`
  to keep high-traffic cameras legible. Muting on the timeline never suppresses
  event ingestion, SRQL queries, or alert evaluation.
  """

  @metadata_key "timeline_visibility"
  @allowed_sources ~w(visual_ai mqtt vapix vantage_sdk plugin)
  @max_muted_labels 64

  @type t :: %{
          muted_labels: [String.t()],
          muted_sources: [String.t()],
          min_severity: non_neg_integer()
        }

  @spec metadata_key() :: String.t()
  def metadata_key, do: @metadata_key

  @spec allowed_sources() :: [String.t()]
  def allowed_sources, do: @allowed_sources

  @spec default() :: t()
  def default, do: %{muted_labels: [], muted_sources: [], min_severity: 0}

  @doc "Extracts normalized timeline visibility defaults from a camera source or metadata map."
  @spec from_source(map() | nil) :: t()
  def from_source(%{metadata: metadata}) when is_map(metadata) do
    metadata
    |> Map.get(@metadata_key)
    |> normalize()
  end

  def from_source(metadata) when is_map(metadata) do
    metadata
    |> Map.get(@metadata_key)
    |> normalize()
  end

  def from_source(_), do: default()

  @doc "Normalizes arbitrary visibility settings into a validated canonical map."
  @spec normalize(map() | nil) :: t()
  def normalize(raw) when is_map(raw) do
    %{
      muted_labels: normalize_label_list(fetch(raw, :muted_labels)),
      muted_sources: normalize_source_list(fetch(raw, :muted_sources)),
      min_severity: normalize_min_severity(fetch(raw, :min_severity))
    }
  end

  def normalize(_), do: default()

  @doc "Converts a normalized visibility struct to string-keyed JSON metadata for persistence."
  @spec to_metadata_value(map()) :: map()
  def to_metadata_value(prefs) do
    normalized = normalize(prefs)

    %{
      "muted_labels" => normalized.muted_labels,
      "muted_sources" => normalized.muted_sources,
      "min_severity" => normalized.min_severity
    }
  end

  @doc "Normalizes a human label into a stable lowercase slug key."
  @spec label_key(String.t() | atom() | nil) :: String.t()
  def label_key(nil), do: ""

  def label_key(raw) do
    raw
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "_")
    |> String.trim("_")
  end

  @doc "Parses a CSV string or list of label keys into a deduplicated bounded list."
  @spec normalize_label_list(term()) :: [String.t()]
  def normalize_label_list(list) when is_list(list) do
    list
    |> Enum.map(&label_key/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(@max_muted_labels)
  end

  def normalize_label_list(raw) when is_binary(raw) do
    raw
    |> String.split(",")
    |> normalize_label_list()
  end

  def normalize_label_list(_), do: []

  @doc "Parses a CSV string or list of source kinds into validated source strings."
  @spec normalize_source_list(term()) :: [String.t()]
  def normalize_source_list(list) when is_list(list) do
    list
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
    |> Enum.filter(&(&1 in @allowed_sources))
    |> Enum.uniq()
  end

  def normalize_source_list(raw) when is_binary(raw) do
    raw
    |> String.split(",")
    |> normalize_source_list()
  end

  def normalize_source_list(_), do: []

  @doc "Normalizes a minimum OCSF severity filter (`0` = all, `1..6` = severity_id threshold)."
  @spec normalize_min_severity(term()) :: non_neg_integer()
  def normalize_min_severity(val) when is_integer(val) and val >= 0 and val <= 6, do: val

  def normalize_min_severity(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 and n <= 6 -> n
      _ -> 0
    end
  end

  def normalize_min_severity(_), do: 0

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
