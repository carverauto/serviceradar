defmodule ServiceRadar.Inventory.Changes.OperStatusTransition do
  @moduledoc """
  Tracks `if_oper_status` transitions atomically on conflict-upsert writes to
  `platform.discovered_interfaces`:

    * When the incoming non-null `if_oper_status` differs from the stored value
      (using `IS DISTINCT FROM` so `NULL -> status` is captured), record the
      stored value in `prev_if_oper_status` and the observation `timestamp` in
      `oper_status_changed_at`.
    * When the incoming `if_oper_status` is `1` (up), update `last_up_at` to the
      observation `timestamp`.
    * When the incoming `if_oper_status` is unchanged or `NULL`, preserve the
      existing `prev_if_oper_status` and `oper_status_changed_at`.
    * A `NULL` incoming `if_oper_status` never overwrites the stored value, so a
      poll that omits the status cannot fabricate a transition on the next poll.
    * An observation older than the stored `timestamp` leaves the status and
      transition fields untouched, and `last_up_at` never moves backwards.
    * `timestamp` is `timestamptz` while the transition columns are naive UTC
      `timestamp`, so the observation time is converted `AT TIME ZONE 'UTC'`.
  """

  use Ash.Resource.Change

  import Ash.Expr

  @doc "Initial operational-status transition fields for a newly observed interface row."
  @spec initial_oper_status_timestamps(integer() | nil, DateTime.t() | nil) :: %{
          oper_status_changed_at: DateTime.t() | nil,
          prev_if_oper_status: nil,
          last_up_at: DateTime.t() | nil
        }
  def initial_oper_status_timestamps(status, %DateTime{} = observed_at) when is_integer(status) do
    ts = observed_at |> DateTime.truncate(:second) |> Map.put(:microsecond, {0, 6})

    %{
      oper_status_changed_at: ts,
      prev_if_oper_status: nil,
      last_up_at: if(status == 1, do: ts)
    }
  end

  def initial_oper_status_timestamps(_status, _observed_at) do
    %{oper_status_changed_at: nil, prev_if_oper_status: nil, last_up_at: nil}
  end

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.atomic_update(:if_oper_status, if_oper_status_expr())
    |> Ash.Changeset.atomic_update(:prev_if_oper_status, prev_if_oper_status_expr())
    |> Ash.Changeset.atomic_update(:oper_status_changed_at, oper_status_changed_at_expr())
    |> Ash.Changeset.atomic_update(:last_up_at, last_up_at_expr())
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:atomic,
     %{
       if_oper_status: if_oper_status_expr(),
       prev_if_oper_status: prev_if_oper_status_expr(),
       oper_status_changed_at: oper_status_changed_at_expr(),
       last_up_at: last_up_at_expr()
     }}
  end

  defp if_oper_status_expr do
    expr(
      if not is_nil(upsert_conflict(:if_oper_status)) and
           (is_nil(timestamp) or upsert_conflict(:timestamp) >= timestamp) do
        upsert_conflict(:if_oper_status)
      else
        if_oper_status
      end
    )
  end

  defp prev_if_oper_status_expr do
    expr(
      if not is_nil(upsert_conflict(:if_oper_status)) and
           (is_nil(timestamp) or upsert_conflict(:timestamp) >= timestamp) and
           fragment(
             "? IS DISTINCT FROM ?",
             if_oper_status,
             upsert_conflict(:if_oper_status)
           ) do
        if_oper_status
      else
        prev_if_oper_status
      end
    )
  end

  defp oper_status_changed_at_expr do
    expr(
      if not is_nil(upsert_conflict(:if_oper_status)) and
           (is_nil(timestamp) or upsert_conflict(:timestamp) >= timestamp) and
           fragment(
             "? IS DISTINCT FROM ?",
             if_oper_status,
             upsert_conflict(:if_oper_status)
           ) do
        fragment("(? AT TIME ZONE 'UTC')", upsert_conflict(:timestamp))
      else
        oper_status_changed_at
      end
    )
  end

  defp last_up_at_expr do
    expr(
      if upsert_conflict(:if_oper_status) == 1 and
           (is_nil(timestamp) or upsert_conflict(:timestamp) >= timestamp) and
           (is_nil(last_up_at) or
              fragment("(? AT TIME ZONE 'UTC')", upsert_conflict(:timestamp)) > last_up_at) do
        fragment("(? AT TIME ZONE 'UTC')", upsert_conflict(:timestamp))
      else
        last_up_at
      end
    )
  end
end
