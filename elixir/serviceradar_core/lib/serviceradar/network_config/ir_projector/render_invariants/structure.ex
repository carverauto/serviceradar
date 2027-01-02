defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.Structure do
  @moduledoc """
  Structural IR shape validation and shared normalization helpers used by
  `RenderInvariants` check modules.
  """

  @spec validate_ir_shapes(term()) :: :ok | {:error, term()}
  def validate_ir_shapes(ir) when is_map(ir) do
    with :ok <- validate_services_shape(ir),
         :ok <- validate_interfaces_shape(ir),
         :ok <- validate_entry_collection_shape(ir, "acls"),
         :ok <- validate_entry_collection_shape(ir, "prefix_lists"),
         :ok <- validate_firewall_policies_shape(ir) do
      validate_unmodeled_shape(ir)
    end
  end

  def validate_ir_shapes(_), do: {:error, {:invalid_ir_shape, "$"}}

  @spec index_by_name(term()) :: %{optional(String.t()) => map()}
  def index_by_name(items) when is_list(items) do
    Enum.reduce(items, %{}, fn
      %{"name" => name} = item, acc when is_binary(name) -> Map.put_new(acc, name, item)
      _other, acc -> acc
    end)
  end

  def index_by_name(_), do: %{}

  @spec strip_line_spans(term()) :: term()
  def strip_line_spans(map) when is_map(map),
    do: map |> Map.delete("line_span") |> Map.new(fn {k, v} -> {k, strip_line_spans(v)} end)

  def strip_line_spans(list) when is_list(list), do: Enum.map(list, &strip_line_spans/1)
  def strip_line_spans(other), do: other

  defp validate_services_shape(ir) do
    case Map.fetch(ir, "services") do
      :error ->
        :ok

      {:ok, svcs} when is_map(svcs) ->
        Enum.reduce_while(svcs, :ok, fn {k, v}, :ok ->
          key = to_string(k)

          cond do
            not is_map(v) ->
              {:halt, {:error, {:invalid_ir_shape, "services.#{key}"}}}

            key == "ntp" ->
              case validate_optional_string_list(v, "servers", "services.ntp.servers") do
                :ok -> {:cont, :ok}
                err -> {:halt, err}
              end

            true ->
              {:cont, :ok}
          end
        end)

      {:ok, _} ->
        {:error, {:invalid_ir_shape, "services"}}
    end
  end

  defp validate_interfaces_shape(ir) do
    validate_map_list_field(ir, "interfaces", fn iface, path ->
      with :ok <- validate_optional_binary(iface, "name", "#{path}.name") do
        validate_optional_string_list(iface, "ipv4_addresses", "#{path}.ipv4_addresses")
      end
    end)
  end

  defp validate_entry_collection_shape(ir, key) do
    validate_map_list_field(ir, key, fn obj, path ->
      with :ok <- validate_optional_binary(obj, "name", "#{path}.name") do
        validate_map_list_field(
          obj,
          "entries",
          fn entry, epath ->
            case Map.fetch(entry, "seq") do
              :error -> :ok
              {:ok, seq} when is_integer(seq) -> :ok
              {:ok, _} -> {:error, {:invalid_ir_shape, "#{epath}.seq"}}
            end
          end,
          path
        )
      end
    end)
  end

  defp validate_firewall_policies_shape(ir) do
    validate_map_list_field(ir, "firewall_policies", fn fp, path ->
      with :ok <- validate_optional_binary(fp, "name", "#{path}.name") do
        validate_map_list_field(
          fp,
          "rules",
          fn rule, rpath ->
            with :ok <- validate_optional_binary(rule, "name", "#{rpath}.name") do
              Enum.reduce_while(~w(src_zones dst_zones src_addrs dst_addrs services), :ok, fn rk,
                                                                                              :ok ->
                case validate_optional_string_list(rule, rk, "#{rpath}.#{rk}") do
                  :ok -> {:cont, :ok}
                  err -> {:halt, err}
                end
              end)
            end
          end,
          path
        )
      end
    end)
  end

  defp validate_unmodeled_shape(ir) do
    validate_map_list_field(ir, "unmodeled_stanzas", fn _stanza, _path -> :ok end)
  end

  defp validate_map_list_field(map, key, item_validator, prefix \\ nil) do
    field_path = if prefix, do: "#{prefix}.#{key}", else: key

    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        list
        |> Enum.with_index()
        |> Enum.reduce_while(:ok, fn
          {item, idx}, :ok when is_map(item) ->
            case item_validator.(item, "#{field_path}[#{idx}]") do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end

          {_other, idx}, :ok ->
            {:halt, {:error, {:invalid_ir_shape, "#{field_path}[#{idx}]"}}}
        end)

      {:ok, _} ->
        {:error, {:invalid_ir_shape, field_path}}
    end
  end

  defp validate_optional_binary(map, key, path) do
    case Map.fetch(map, key) do
      :error -> :ok
      {:ok, val} when is_binary(val) -> :ok
      {:ok, _} -> {:error, {:invalid_ir_shape, path}}
    end
  end

  defp validate_optional_string_list(map, key, path) do
    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1), do: :ok, else: {:error, {:invalid_ir_shape, path}}

      {:ok, _} ->
        {:error, {:invalid_ir_shape, path}}
    end
  end
end
