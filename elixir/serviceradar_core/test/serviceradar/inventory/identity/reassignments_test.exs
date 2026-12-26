defmodule ServiceRadar.Inventory.Identity.ReassignmentsTest do
  @moduledoc """
  Parity tests ensuring `Reassignments.reassigned_tables/0` stays synchronized
  with what `MergeEngine.do_merge_devices/7` actually reassigns, plus guard
  checks for `Reassignments.reassign_stateful_alert_rule_states/2`.
  """

  use ExUnit.Case, async: true

  alias AshPostgres.DataLayer.Info
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.Identity.EndpointInventoryMoves
  alias ServiceRadar.Inventory.Identity.Reassignments

  @sql_table_regex ~r/\b(?:UPDATE|DELETE\s+FROM|INSERT\s+INTO)\s+platform\.([a-z0-9_]+)/i
  @reassignment_aliases MapSet.new([:Reassignments, :EndpointInventoryMoves])

  describe "reassigned_tables/0" do
    test "entries are well-formed, unique, and point to exported handlers" do
      entries = Reassignments.reassigned_tables()

      assert entries != []

      tables = Enum.map(entries, & &1.table)
      assert length(tables) == length(Enum.uniq(tables))

      Enum.each(entries, fn entry ->
        assert %{table: table, columns: columns, handler: {mod, fun, arity}} = entry
        assert table =~ ~r/^platform\.[a-z0-9_]+$/
        assert is_list(columns) and columns != []
        assert Enum.all?(columns, &(is_binary(&1) and &1 != ""))
        assert length(columns) == length(Enum.uniq(columns))
        assert Code.ensure_loaded?(mod)
        assert function_exported?(mod, fun, arity)
      end)
    end

    test "declared handlers match MergeEngine.do_merge_devices/7 exactly" do
      declared_handlers = MapSet.new(Reassignments.reassigned_tables(), & &1.handler)

      actual_handlers =
        "lib/serviceradar/inventory/identity/merge_engine.ex"
        |> read_core_file!()
        |> Code.string_to_quoted!()
        |> extract_merge_handlers()

      assert declared_handlers == actual_handlers
    end

    test "declared tables match the tables actually mutated by each handler" do
      declared_by_handler =
        Reassignments.reassigned_tables()
        |> Enum.group_by(& &1.handler, & &1.table)
        |> Map.new(fn {handler, tables} -> {handler, MapSet.new(tables)} end)

      reassignments_ast =
        "lib/serviceradar/inventory/identity/reassignments.ex"
        |> read_core_file!()
        |> Code.string_to_quoted!()

      aliases = extract_aliases(reassignments_ast)

      availability_ast =
        "lib/serviceradar/inventory/availability.ex"
        |> read_core_file!()
        |> Code.string_to_quoted!()

      endpoint_moves_ast =
        "lib/serviceradar/inventory/identity/endpoint_inventory_moves.ex"
        |> read_core_file!()
        |> Code.string_to_quoted!()

      actual_by_handler =
        declared_by_handler
        |> Map.keys()
        |> Map.new(fn handler ->
          {handler,
           actual_tables_for_handler(
             handler,
             reassignments_ast,
             aliases,
             availability_ast,
             endpoint_moves_ast
           )}
        end)

      assert declared_by_handler == actual_by_handler
    end
  end

  describe "reassign_stateful_alert_rule_states/2 guards" do
    test "rejects identical, empty, and non-binary device IDs" do
      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:same", "sr:same")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("", "sr:to")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:from", "")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states(nil, "sr:to")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:from", :invalid)
      end
    end
  end

  defp read_core_file!(relative_path) do
    ["../../../..", relative_path]
    |> Path.join()
    |> Path.expand(__DIR__)
    |> File.read!()
  end

  defp extract_merge_handlers(ast) do
    body = find_function_body!(ast, :defp, :do_merge_devices, 7)

    body
    |> Macro.prewalk(MapSet.new(), fn
      {{:., _, [{:__aliases__, _, [alias_name]}, fun]}, _, args} = node, acc
      when is_atom(fun) and is_list(args) ->
        cond do
          MapSet.member?(@reassignment_aliases, alias_name) ->
            {node, MapSet.put(acc, {resolve_merge_alias(alias_name), fun, length(args)})}

          alias_name == :Availability and fun == :move_evidence ->
            {node, MapSet.put(acc, {Availability, fun, length(args)})}

          true ->
            {node, acc}
        end

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  defp resolve_merge_alias(:Reassignments), do: Reassignments
  defp resolve_merge_alias(:EndpointInventoryMoves), do: EndpointInventoryMoves

  defp actual_tables_for_handler(
         {Reassignments, fun, arity},
         reassignments_ast,
         aliases,
         _availability_ast,
         _endpoint_moves_ast
       ) do
    body = find_function_body!(reassignments_ast, :def, fun, arity)

    sql_tables = extract_sql_tables(body)
    resource_tables = extract_ash_resource_tables(body, aliases)
    MapSet.union(sql_tables, resource_tables)
  end

  defp actual_tables_for_handler(
         {Availability, :move_evidence, 2},
         _reassignments_ast,
         _aliases,
         availability_ast,
         _endpoint_moves_ast
       ) do
    availability_ast
    |> find_module_attribute!(:move_evidence)
    |> extract_sql_tables()
  end

  defp actual_tables_for_handler(
         {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2},
         _reassignments_ast,
         _aliases,
         _availability_ast,
         endpoint_moves_ast
       ) do
    endpoint_moves_ast
    |> find_module_attribute!(:endpoint_inventory_current_device_uid_tables)
    |> MapSet.new(&("platform." <> &1))
  end

  defp extract_sql_tables(ast) do
    ast
    |> Macro.prewalk(MapSet.new(), fn
      str, acc when is_binary(str) ->
        tables =
          @sql_table_regex
          |> Regex.scan(str, capture: :all_but_first)
          |> Enum.map(fn [table] -> "platform." <> String.downcase(table) end)

        {str, Enum.reduce(tables, acc, &MapSet.put(&2, &1))}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  defp extract_ash_resource_tables(ast, aliases) do
    ast
    |> Macro.prewalk(MapSet.new(), fn
      {:__aliases__, _, [alias_name]} = node, acc ->
        case Map.get(aliases, alias_name) do
          nil ->
            {node, acc}

          mod ->
            case ash_postgres_table(mod) do
              nil -> {node, acc}
              table -> {node, MapSet.put(acc, table)}
            end
        end

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  defp ash_postgres_table(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :spark_dsl_config, 0) do
      schema = Info.schema(mod)
      table = Info.table(mod)
      if is_binary(table), do: "#{schema}.#{table}"
    end
  end

  defp extract_aliases(ast) do
    ast
    |> Macro.prewalk(%{}, fn
      {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
        {node, Map.put(acc, List.last(parts), Module.concat(parts))}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  defp find_function_body!(ast, kind, target_name, target_arity) do
    {_ast, body} =
      Macro.prewalk(ast, nil, fn
        {^kind, _, [{:when, _, [{^target_name, _, args}, _guard]}, [do: body]]} = node, nil
        when is_list(args) and length(args) == target_arity ->
          {node, body}

        {^kind, _, [{^target_name, _, args}, [do: body]]} = node, nil
        when is_list(args) and length(args) == target_arity ->
          {node, body}

        node, acc ->
          {node, acc}
      end)

    body || flunk("could not find #{kind} #{target_name}/#{target_arity}")
  end

  defp find_module_attribute!(ast, attr_name) do
    {_ast, value} =
      Macro.prewalk(ast, nil, fn
        {:@, _, [{^attr_name, _, [value]}]} = node, nil -> {node, value}
        node, acc -> {node, acc}
      end)

    value || flunk("could not find module attribute @#{attr_name}")
  end
end
