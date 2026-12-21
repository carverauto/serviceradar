defmodule ServiceRadar.Dashboards.Calculations.ResolvedFolderVariables do
  @moduledoc """
  An authored dashboard's inherited folder variables
  (`ServiceRadar.Dashboards.FolderVariables.merge_chain/1` over the chain from
  its folder, or from the `at_folder_id` argument, up to the root).

  One recursive query serves the whole batch of records.
  """

  use Ash.Resource.Calculation

  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Dashboards.FolderVariables

  @impl true
  def load(_query, _opts, _context), do: [:folder_id]

  @impl true
  def calculate(records, _opts, context) do
    at_folder_id = Map.get(context.arguments || %{}, :at_folder_id)
    starts = Enum.map(records, &(at_folder_id || &1.folder_id))
    chains = FolderTree.chains(starts)

    {:ok,
     Enum.map(starts, fn
       nil ->
         %{}

       start ->
         chains
         |> Map.get(to_string(start), [])
         |> Enum.map(& &1.variables)
         |> FolderVariables.merge_chain()
     end)}
  end
end
