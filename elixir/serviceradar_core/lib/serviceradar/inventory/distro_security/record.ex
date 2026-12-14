defmodule ServiceRadar.Inventory.DistroSecurity.Record do
  @moduledoc """
  Everything one distribution source says about one package in one release.

  Entries are encoded when the record is built, so a run holds its records as
  compact JSON and not as millions of terms. Entries are sorted by CVE, which
  makes the content hash independent of the order in the source.
  """

  @enforce_keys [:namespace, :release, :package_name, :entries, :entry_count, :content_hash]
  defstruct @enforce_keys

  @typedoc """
  What the source says about one CVE. The fields that name versions depend on
  the package format; the module in `DistroSecurity.Rules` that decides it
  describes them. An `affected` entry without any has no fix yet.
  """
  @type entry :: %{
          required(:cve) => String.t(),
          required(:status) => :affected | :not_affected | :under_investigation,
          optional(:fixed) => String.t(),
          optional(:ranges) => [
            %{
              optional(:introduced) => String.t(),
              optional(:fixed) => String.t(),
              optional(:last_affected) => String.t(),
              optional(:minors) => [non_neg_integer()]
            }
          ],
          optional(:rating) => String.t(),
          optional(:note) => String.t()
        }

  @type t :: %__MODULE__{
          namespace: String.t(),
          release: String.t(),
          package_name: String.t(),
          entries: String.t(),
          entry_count: pos_integer(),
          content_hash: binary()
        }

  @spec new(String.t(), String.t(), String.t(), [entry(), ...]) :: t()
  def new(namespace, release, package_name, [_ | _] = entries) do
    encoded =
      entries
      |> Enum.sort_by(& &1.cve)
      |> Enum.map(&ordered/1)
      |> Jason.encode!()

    %__MODULE__{
      namespace: namespace,
      release: release,
      package_name: package_name,
      entries: encoded,
      entry_count: length(entries),
      content_hash: :crypto.hash(:sha256, encoded)
    }
  end

  # The order of a map's keys is not stable between runs of the VM.
  defp ordered(%{} = map) do
    map
    |> Enum.map(fn {key, value} -> {key, ordered(value)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp ordered(values) when is_list(values), do: Enum.map(values, &ordered/1)
  defp ordered(value), do: value
end
