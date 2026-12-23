defmodule ServiceRadar.Camera.PtzSession.Movement do
  @moduledoc """
  One press of a direction or zoom control: when it started, the last move
  frame sent for it, and the strongest speeds it reached. It becomes one audit row.
  """

  @enforce_keys [:hold_id, :last_seq, :started_at]
  defstruct [:hold_id, :last_seq, :started_at, pan: 0, tilt: 0, zoom: 0]

  @type t :: %__MODULE__{}

  @spec start(map(), non_neg_integer()) :: t()
  def start(move, seq) do
    track(
      %__MODULE__{hold_id: move.hold_id, last_seq: seq, started_at: DateTime.utc_now()},
      move,
      seq
    )
  end

  @doc "Adds a change of direction or speed within the same press."
  @spec track(t(), map(), non_neg_integer()) :: t()
  def track(%__MODULE__{} = movement, move, seq) do
    %{
      movement
      | last_seq: seq,
        pan: strongest(movement.pan, move.pan),
        tilt: strongest(movement.tilt, move.tilt),
        zoom: strongest(movement.zoom, move.zoom)
    }
  end

  @doc "The movement's audit fields."
  @spec finish(t(), atom()) :: map()
  def finish(%__MODULE__{} = movement, reason) do
    movement
    |> Map.take([:started_at, :pan, :tilt, :zoom])
    |> Map.merge(%{
      event_kind: :movement,
      ended_at: Enum.max([movement.started_at, DateTime.utc_now()], DateTime),
      reason: Atom.to_string(reason)
    })
  end

  defp strongest(current, new), do: if(abs(new) > abs(current), do: new, else: current)
end
