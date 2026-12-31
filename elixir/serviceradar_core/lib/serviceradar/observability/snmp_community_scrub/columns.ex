defmodule ServiceRadar.Observability.SnmpCommunityScrub.Columns do
  @moduledoc """
  Redacts the columns of a stored row.

  Redaction and verification handle active columns separately under the `used`
  policy in `ServiceRadar.Observability.SnmpCommunityScrub.Target`. A group of
  columns that is too large for a pattern stays as it is.
  """

  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Observability.SnmpCommunityScrub.DeliveryKey
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  @type columns :: %{String.t() => String.t() | nil}

  @doc """
  Redacts what the row itself shows to be a community. Returns also what identifies the
  copies of its traps, and whether every column could be read. `key_templates` are the
  templates that can have made the deduplication key of the row.
  """
  @spec redact(Target.t(), columns(), [String.t() | nil], String.t() | nil) ::
          {columns(), [SnmpTrapCopies.trap_text()], boolean()}
  def redact(target, columns, key_templates, alert_id \\ nil) do
    json = Target.json_columns(target)

    {redacted, trap_texts, readable?} =
      redact_groups(groups(target, columns), columns, json)

    {DeliveryKey.redact(columns, redacted, key_templates, alert_id), trap_texts, readable?}
  end

  defp redact_groups(groups, columns, json) do
    for {scope, group} <- groups, reduce: {columns, [], true} do
      {redacted, trap_texts, readable?} ->
        {clean, more} =
          if scope == :traps,
            do: StoredTrapRedaction.redact_traps(group, json),
            else: StoredTrapRedaction.redact(group, json)

        if StoredTrapRedaction.withheld?(group, clean),
          do: {redacted, trap_texts, false},
          else: {Map.merge(redacted, clean), Enum.uniq(trap_texts ++ more), readable?}
    end
  end

  @doc """
  Redacts the copies of `trap_texts` in a row. Returns also whether every column could be
  read. When one could not, only the copies are redacted in its group.
  """
  @spec redact_copies(
          Target.t(),
          columns(),
          [SnmpTrapCopies.trap_text()],
          [String.t() | nil],
          String.t() | nil
        ) ::
          {columns(), boolean()}
  def redact_copies(target, columns, trap_texts, key_templates, alert_id \\ nil) do
    json = Target.json_columns(target)

    {redacted, readable?} =
      for {scope, group} <- groups(target, columns), reduce: {columns, true} do
        {redacted, readable?} ->
          clean = StoredTrapRedaction.redact_copies(group, json, trap_texts, scope)

          if StoredTrapRedaction.withheld?(group, clean),
            do: {Map.merge(redacted, only_copies(group, json, trap_texts, scope)), false},
            else: {Map.merge(redacted, clean), readable?}
      end

    {DeliveryKey.redact(columns, redacted, key_templates, alert_id), readable?}
  end

  defp only_copies(group, json, trap_texts, scope) do
    clean = StoredTrapRedaction.redact_only_copies(group, json, trap_texts, scope)
    if StoredTrapRedaction.withheld?(group, clean), do: group, else: clean
  end

  @doc "Whether `redact_copies/4` cannot read the row when it finds a copy in it."
  @spec too_large?(Target.t(), columns()) :: boolean()
  def too_large?(target, columns) do
    json = Target.json_columns(target)

    Enum.any?(groups(target, columns), fn {scope, group} ->
      scope == :all and StoredTrapRedaction.too_large?(group, json)
    end)
  end

  @doc "Whether a redacted row shows that it holds no community."
  @spec checked?(Target.t(), columns(), String.t() | nil, [String.t()]) :: boolean()
  def checked?(target, columns, origin, group_names) do
    json = Target.json_columns(target)

    Enum.all?(groups(target, columns), fn {scope, group} ->
      StoredTrapRedaction.checked?(group, json, origin, group_names, scope)
    end)
  end

  defp groups(target, columns) do
    {used, others} = Map.split(columns, target.used)
    for {scope, group} <- [all: others, traps: used], group != %{}, do: {scope, group}
  end
end
