defmodule ServiceRadar.Ash.Errors do
  @moduledoc """
  Classifies the errors an Ash read returns.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound

  @doc """
  Whether a read error means that the row does not exist.

  A read by id reports a missing row either as a bare `NotFound` or as an
  `Ash.Error.Invalid` that holds one.
  """
  @spec not_found?(term()) :: boolean()
  def not_found?(%NotFound{}), do: true

  def not_found?(%Invalid{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &match?(%NotFound{}, &1))

  def not_found?(_error), do: false
end
