defmodule ServiceRadar.Dashboards.Calculations.ResolvedFolderVariables do
  @moduledoc """
  An authored dashboard's inherited folder variables
  (`ServiceRadar.Dashboards.FolderVariables.merge_chain/1` over the chain from
  its folder, or from the `at_folder_id` argument, up to the root).

  Only folders the actor may list contribute, so a dashboard shared directly
  with someone never discloses the variables of a folder they cannot see, the
  same rule that keeps such a folder out of the dashboard's path.

  One recursive query and one authorized folder read serve the whole batch.
  """

  use Ash.Resource.Calculation

  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Dashboards.FolderVariables

  require Ash.Query

  @impl true
  def load(_query, _opts, _context), do: [:folder_id]

  @impl true
  def calculate(records, _opts, context) do
    at_folder_id = Map.get(context.arguments || %{}, :at_folder_id)
    starts = Enum.map(records, &(at_folder_id || &1.folder_id))
    chains = FolderTree.chains(starts)
    visible = visible_ids(chains, context)

    {:ok,
     Enum.map(starts, fn
       nil ->
         %{}

       start ->
         chains
         |> Map.get(to_string(start), [])
         |> Enum.filter(&MapSet.member?(visible, &1.id))
         |> Enum.map(& &1.variables)
         |> FolderVariables.merge_chain()
     end)}
  end

  defp visible_ids(chains, context) do
    ids = chains |> Map.values() |> List.flatten() |> Enum.map(& &1.id) |> Enum.uniq()

    if ids == [] do
      MapSet.new()
    else
      Folder
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id])
      |> Ash.read!(actor: context.actor, authorize?: context.authorize?)
      |> MapSet.new(& &1.id)
    end
  end
end
