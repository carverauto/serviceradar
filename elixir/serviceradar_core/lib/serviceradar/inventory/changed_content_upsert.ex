defmodule ServiceRadar.Inventory.ChangedContentUpsert do
  @moduledoc "An upsert that leaves a stored row alone when its content is unchanged."

  import Ecto.Query

  @doc """
  The `:on_conflict` query that rewrites the existing row only when one of
  `content_fields` differs from the incoming row. `follow_fields` (the
  timestamps) are written along with a change but never cause one.

  `extra_changed` and `extra_set` cover columns that need more than a plain
  comparison or copy.
  """
  @spec query(String.t(), [atom()], [atom()], Ecto.Query.dynamic_expr(), keyword()) ::
          Ecto.Query.t()
  def query(
        table,
        content_fields,
        follow_fields,
        extra_changed \\ dynamic(false),
        extra_set \\ []
      ) do
    changed =
      Enum.reduce(content_fields, extra_changed, fn field, acc ->
        dynamic(
          [row],
          ^acc or
            fragment(
              "? IS DISTINCT FROM EXCLUDED.?",
              field(row, ^field),
              identifier(^Atom.to_string(field))
            )
        )
      end)

    set = Enum.map(content_fields ++ follow_fields, &{&1, incoming(&1)}) ++ extra_set

    from(row in table, where: ^changed, update: ^[set: set])
  end

  defp incoming(field),
    do: dynamic([_row], fragment("EXCLUDED.?", identifier(^Atom.to_string(field))))
end
