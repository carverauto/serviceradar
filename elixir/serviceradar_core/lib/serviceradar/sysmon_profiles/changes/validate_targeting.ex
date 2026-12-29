defmodule ServiceRadar.SysmonProfiles.Changes.ValidateTargeting do
  @moduledoc """
  Check the effective selector on create, selector edits and activation.
  Untargeted profiles never match. A legacy invalid profile can still be
  disabled or edited without activating it.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias ServiceRadar.SysmonProfiles.Targeting

  @impl true
  def change(changeset, _opts, _context) do
    if changeset.action_type == :create or Changeset.changing_attribute?(changeset, :target_query) or
         Changeset.fetch_change(changeset, :enabled) == {:ok, true} do
      validate_selector(changeset, Changeset.get_attribute(changeset, :target_query))
    else
      changeset
    end
  end

  defp validate_selector(changeset, nil), do: changeset

  defp validate_selector(changeset, query) do
    case String.trim(query) do
      "" ->
        Changeset.change_attribute(changeset, :target_query, nil)

      text ->
        case Targeting.validate(text) do
          {:ok, normalized} ->
            Changeset.change_attribute(changeset, :target_query, normalized)

          {:error, message} ->
            Changeset.add_error(changeset, field: :target_query, message: message)
        end
    end
  end
end
