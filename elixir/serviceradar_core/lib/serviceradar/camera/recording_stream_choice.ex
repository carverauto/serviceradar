defmodule ServiceRadar.Camera.RecordingStreamChoice do
  @moduledoc """
  Picks the stream of a camera that a recording rule records.

  Only streams that can be recorded (`relay_eligible`) are considered. When the
  rule's choice cannot be met, the reason is returned and no other stream takes
  its place.
  """

  alias ServiceRadar.Camera.StreamFigures

  @type choice :: :highest | :lowest | {:named, String.t()}
  @type reason :: :no_matching_stream | :streams_not_comparable

  @doc """
  Picks one of `streams` for `choice`.

  `kept` is the ID of the stream chosen before for this same choice, or `nil`. It
  is chosen again while the camera still offers it, so that new figures from a
  firmware update do not switch streams.
  """
  @spec choose(choice(), [map()], String.t() | nil) :: {:ok, map()} | {:error, reason()}
  def choose(choice, streams, kept \\ nil) do
    candidates = streams |> Enum.filter(&(&1.relay_eligible == true)) |> candidates(choice)

    case {Enum.find(candidates, &(&1.id == kept)), candidates} do
      {nil, []} -> {:error, :no_matching_stream}
      {nil, [only]} -> {:ok, only}
      {nil, several} -> pick(choice, several)
      {stream, _candidates} -> {:ok, stream}
    end
  end

  defp candidates(streams, {:named, name}) do
    wanted = String.downcase(name)
    Enum.filter(streams, &(String.downcase(&1.profile_name) == wanted))
  end

  defp candidates(streams, _choice), do: streams

  # Names that differ only in case: the exact one, otherwise the first by name.
  defp pick({:named, name}, streams) do
    {:ok, Enum.min_by(streams, &{&1.profile_name != name, &1.profile_name})}
  end

  defp pick(choice, streams) do
    streams = Enum.map(streams, &{&1, StreamFigures.read(&1)})

    with :error <- pick_by_size(choice, streams),
         :error <- pick_by(choice, streams, :bitrate_bps) do
      {:error, :streams_not_comparable}
    else
      {:ok, tied} -> {:ok, first_by_name(tied)}
    end
  end

  # Streams of the same size are told apart by bitrate.
  defp pick_by_size(choice, streams) do
    case pick_by(choice, streams, :pixels) do
      {:ok, [_, _ | _] = tied} -> pick_by(choice, tied, :bitrate_bps)
      other -> other
    end
  end

  # A stream without the figure could be the one asked for, so all must have it.
  defp pick_by(choice, streams, figure) do
    values = Enum.map(streams, fn {_stream, figures} -> Map.fetch!(figures, figure) end)

    if Enum.all?(values) do
      wanted = if choice == :highest, do: Enum.max(values), else: Enum.min(values)
      {:ok, Enum.filter(streams, fn {_, figures} -> Map.fetch!(figures, figure) == wanted end)}
    else
      :error
    end
  end

  defp first_by_name(tied) do
    {stream, _figures} = Enum.min_by(tied, fn {stream, _figures} -> stream.profile_name end)
    stream
  end
end
