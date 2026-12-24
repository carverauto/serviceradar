defmodule ServiceRadar.Integrations.Validations.TileSource do
  @moduledoc """
  Validates that the tile addresses and the attribution of `MapboxSettings` make
  a tile source together. `TileUrl` checks each address on its own.

  Reads the record as it will be saved, so that changing one field cannot leave
  a combination that the apps cannot use.
  """

  use Ash.Resource.Validation

  @max_length 200

  @impl true
  def validate(changeset, _opts, _context) do
    check(
      Ash.Changeset.get_attribute(changeset, :tile_url_light),
      Ash.Changeset.get_attribute(changeset, :tile_url_dark),
      Ash.Changeset.get_attribute(changeset, :tile_attribution)
    )
  end

  @doc "The rule itself, over the light address, the dark address and the attribution."
  @spec check(String.t() | nil, String.t() | nil, String.t() | nil) :: :ok | {:error, keyword()}
  def check(light, dark, attribution) do
    cond do
      dark && !light ->
        error(:tile_url_dark, "needs a light address too")

      light && !attribution ->
        error(:tile_attribution, "is required with a tile address")

      attribution ->
        check_attribution(attribution)

      true ->
        :ok
    end
  end

  defp check_attribution(text) do
    cond do
      String.length(text) > @max_length ->
        error(:tile_attribution, "must be at most #{@max_length} characters")

      text =~ ~r/[\p{Cc}\p{Zl}\p{Zp}]/u ->
        error(:tile_attribution, "must be one line of text")

      text =~ ~r/[<>]|&#?\w+;/ ->
        error(:tile_attribution, "must be plain text, without HTML")

      true ->
        :ok
    end
  end

  defp error(field, message), do: {:error, field: field, message: message}
end
