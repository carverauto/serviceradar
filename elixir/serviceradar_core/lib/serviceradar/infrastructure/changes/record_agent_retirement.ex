defmodule ServiceRadar.Infrastructure.Changes.RecordAgentRetirement do
  @moduledoc """
  Merges operator retirement metadata (`retired_at`, `retired_reason`, `retired_by`)
  into `ocsf_agents.metadata` when an agent is retired via `:retire`.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, context) do
    patch = retirement_metadata(changeset, context)

    merged =
      case Ash.Changeset.get_attribute(changeset, :metadata) do
        existing when is_map(existing) -> Map.merge(existing, patch)
        _ -> patch
      end

    Ash.Changeset.force_change_attribute(changeset, :metadata, merged)
  end

  defp retirement_metadata(changeset, context) do
    base = %{"retired_at" => DateTime.to_iso8601(DateTime.utc_now())}

    base =
      case normalize_reason(Ash.Changeset.get_argument(changeset, :reason)) do
        nil -> base
        reason -> Map.put(base, "retired_reason", reason)
      end

    case retired_by(context) do
      nil -> base
      actor_label -> Map.put(base, "retired_by", actor_label)
    end
  end

  defp normalize_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_reason(_), do: nil

  defp retired_by(%{actor: actor}) when is_map(actor) do
    cond do
      email = non_empty_string(Map.get(actor, :email)) ->
        email

      id = non_empty_string(Map.get(actor, :id)) ->
        id

      is_atom(Map.get(actor, :role)) and not is_nil(Map.get(actor, :role)) ->
        Atom.to_string(Map.get(actor, :role))

      true ->
        nil
    end
  end

  defp retired_by(_), do: nil

  defp non_empty_string(%Ash.CiString{string: value}), do: non_empty_string(value)

  defp non_empty_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_), do: nil
end
