defmodule ServiceRadar.TestSupport.LeafSettings do
  @moduledoc false

  def leaf_settings(config) do
    {[], fields} =
      config
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reduce({[], %{}}, fn line, {path, acc} ->
        case {path, line} do
          {_, "#" <> _} ->
            {path, acc}

          {["jetstream"], "domain:" <> value} ->
            {path, Map.put(acc, :domain, String.trim(value))}

          {["", "remotes", "leafnodes"], "deny_exports:" <> list} ->
            {path, Map.put(acc, :deny_exports, Jason.decode!(list))}

          {["", "remotes", "leafnodes"], "account:" <> name} ->
            {path, Map.put(acc, :account, Jason.decode!(name))}

          {[_ | rest], close} when close in ["}", "]", "},", "],"] ->
            {rest, acc}

          _ ->
            if String.ends_with?(line, ["{", "["]) do
              name =
                line
                |> String.trim_trailing(String.last(line))
                |> String.trim()
                |> String.trim_trailing("=")
                |> String.trim()

              {[name | path], acc}
            else
              {path, acc}
            end
        end
      end)

    fields
  end
end
