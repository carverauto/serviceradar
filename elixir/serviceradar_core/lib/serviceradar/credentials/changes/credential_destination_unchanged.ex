defmodule ServiceRadar.Credentials.Changes.CredentialDestinationUnchanged do
  @moduledoc """
  Ties `CredentialDestinationAuthorized` to the row that is written.

  The rule decides on the record the caller loaded. For an actor without the
  credential permission, the update applies only while the stored credential
  reference and destination attributes still equal that record; otherwise it
  fails as a stale record and stores nothing. An actor with the permission is
  not refused by the rule, so its update is not conditioned.

  ## Options

  The `:reference` and `:destination` options of the resource's
  `CredentialDestinationAuthorized` rule, so that both guard the same
  attributes.
  """

  use Ash.Resource.Change

  import Ash.Expr

  alias Ash.Changeset.OriginalDataNotAvailable
  alias ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized

  @impl true
  def change(changeset, opts, context), do: require_stored(changeset, opts, context)

  @impl true
  def atomic(changeset, opts, context), do: {:ok, require_stored(changeset, opts, context)}

  defp require_stored(%{data: %OriginalDataNotAvailable{}} = changeset, _opts, _context),
    do: changeset

  defp require_stored(changeset, opts, context) do
    if CredentialDestinationAuthorized.permitted?(context.actor) do
      changeset
    else
      opts
      |> CredentialDestinationAuthorized.fields()
      |> Enum.reduce(changeset, &require_field(&2, &1))
    end
  end

  defp require_field(changeset, field) do
    case Map.get(changeset.data, field) do
      nil -> Ash.Changeset.filter(changeset, expr(is_nil(^ref(field))))
      value -> Ash.Changeset.filter(changeset, expr(^ref(field) == ^value))
    end
  end
end
