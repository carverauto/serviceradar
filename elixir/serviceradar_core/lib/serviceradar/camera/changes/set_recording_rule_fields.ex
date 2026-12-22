defmodule ServiceRadar.Camera.Changes.SetRecordingRuleFields do
  @moduledoc """
  Keeps the fields of a recording rule consistent with its action.

  A rule that records needs a stream, and takes the installation's settings for
  what it leaves out. Fields that do not apply are cleared: all recording fields
  of a rule that does not record, the stream name unless a named stream is
  chosen, and the number of days unless retention is limited.

  Invalid values are refused even when the field would be cleared; that is
  ordinary input validation. Valid values that do not apply are cleared.
  """

  use Ash.Resource.Change

  alias Ash.Changeset.OriginalDataNotAvailable
  alias Ash.Error.Changes.InvalidAttribute
  alias ServiceRadar.Validations.ProposedValue

  @fields [
    :action,
    :stream,
    :stream_name,
    :storage,
    :visual_index,
    :retention_mode,
    :retention_days
  ]
  @recording_fields @fields -- [:action]

  @impl true
  def change(changeset, _opts, _context) do
    proposed = Map.new(@fields, &{&1, Ash.Changeset.get_attribute(changeset, &1)})
    fields = resolve(proposed)

    fields
    |> errors()
    |> Enum.reduce(changeset, &Ash.Changeset.add_error(&2, &1))
    |> Ash.Changeset.force_change_attributes(fields)
  end

  @impl true
  def atomic(%{data: %OriginalDataNotAvailable{}}, _opts, _context) do
    {:not_atomic, "the fields of a recording rule depend on each other"}
  end

  def atomic(changeset, _opts, _context) do
    with {:ok, proposed} <- proposed(changeset) do
      fields = resolve(proposed)

      case errors(fields) do
        [] -> {:atomic, fields}
        errors -> {:error, errors}
      end
    end
  end

  defp proposed(changeset) do
    Enum.reduce_while(@fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case ProposedValue.fetch(changeset, field) do
        {:changed, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        :unchanged -> {:cont, {:ok, Map.put(acc, field, Map.get(changeset.data, field))}}
        {:not_atomic, _reason} = not_atomic -> {:halt, not_atomic}
      end
    end)
  end

  defp resolve(%{action: :record} = proposed) do
    retention_mode = proposed.retention_mode || :installation

    %{
      stream: proposed.stream,
      stream_name: if(proposed.stream == :named, do: proposed.stream_name),
      storage: proposed.storage || :installation,
      visual_index: proposed.visual_index || false,
      retention_mode: retention_mode,
      retention_days: if(retention_mode == :limited, do: proposed.retention_days)
    }
  end

  defp resolve(_proposed), do: Map.new(@recording_fields, &{&1, nil})

  defp errors(%{stream: nil, storage: nil}), do: []

  defp errors(fields) do
    Enum.reject(
      [
        is_nil(fields.stream) && required(:stream, "when the rule records"),
        fields.stream == :named && is_nil(fields.stream_name) &&
          required(:stream_name, "when the rule records a named stream"),
        fields.retention_mode == :limited && is_nil(fields.retention_days) &&
          required(:retention_days, "when retention is limited")
      ],
      &(&1 == false)
    )
  end

  defp required(field, reason) do
    InvalidAttribute.exception(field: field, message: "is required #{reason}")
  end
end
