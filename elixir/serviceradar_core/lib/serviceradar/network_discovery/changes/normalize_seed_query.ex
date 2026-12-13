defmodule ServiceRadar.NetworkDiscovery.Changes.NormalizeSeedQuery do
  @moduledoc false
  use Ash.Resource.Change

  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.SweepJobs.LeaseSchedule

  @impl true
  def change(changeset, _opts, _context) do
    options = Ash.Changeset.get_attribute(changeset, :options) || %{}
    interval = Ash.Changeset.get_attribute(changeset, :interval)

    case MapperTargets.put_query(options, MapperTargets.query(%{options: options})) do
      {:ok, %{"seed_query" => _} = normalized} ->
        changeset
        |> Ash.Changeset.change_attribute(:options, normalized)
        |> check_interval(interval)

      {:ok, normalized} ->
        Ash.Changeset.change_attribute(changeset, :options, normalized)

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :options, message: message)
    end
  end

  defp check_interval(changeset, interval) do
    with true <- is_binary(interval),
         {:ok, seconds} when seconds > 0 <- LeaseSchedule.interval_seconds(interval) do
      changeset
    else
      _ ->
        Ash.Changeset.add_error(changeset,
          field: :interval,
          message: "Use a positive whole-second interval for SRQL discovery, such as 15m."
        )
    end
  end
end
