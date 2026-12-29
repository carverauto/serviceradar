defmodule ServiceRadar.SysmonProfiles.Targeting do
  @moduledoc """
  Host Health selectors used by profile writes, previews and the compiler.
  A preview counts matching inventory rows. Priority and local overrides
  determine which agents ultimately use a profile.
  """

  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceHostnameRdns
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher
  alias ServiceRadar.SRQLTargetQuery

  require Ash.Query

  @empty "Provide a device filter or explicitly use in:devices for the fleet."
  @unsupported "Use only Host Health device filters such as uid, ip, hostname or tags.role. Time and result controls are unsupported."
  @controls ~w(include_inactive include_retired)
  @text_fields ~w(hostname mac agent_id gateway_id availability_source_agent_id vendor_name)
  @boolean_fields ~w(is_available is_compliant is_trusted managed is_managed)

  # The parser also accepts unterminated quotes and unmatched list delimiters
  # as literal text. Restrict written values to complete scalars or lists.
  @item ~S/(?:[^\s"'`()\[\],]+|"(?:[^"\\]|\\.)+"|'(?:[^'\\]|\\.)+')/
  @items "\\s*#{@item}(?:\\s*,\\s*#{@item})*\\s*"
  @value ~r/\A(?:#{@item}|\(#{@items}\)|\[#{@items}\])\z/u
  @order_clause ~S/[a-z_][a-z0-9_.-]*(?:\s*:(?:asc|desc))?/
  @order_clauses ~r/\A\s*#{@order_clause}(?:\s*,\s*#{@order_clause})*\s*\z/iu
  @quoted_order ~r/\A(["'])((?:(?!\1)[^\\]|\\.)+)\1\z/su

  @spec preview(term(), term()) :: {:ok, non_neg_integer()} | {:error, String.t() | Ash.Error.t()}
  def preview(query, actor) do
    with {:ok, _normalized, filters} <- parse(query) do
      filters |> device_query(actor) |> Ash.count(actor: actor)
    end
  end

  @doc "Normalize a non-empty selector without reading inventory."
  @spec validate(term()) :: {:ok, String.t()} | {:error, String.t()}
  def validate(query) do
    with {:ok, normalized, _filters} <- parse(query), do: {:ok, normalized}
  end

  @doc "Intersect a saved selector with the agent's device independently of the SRQL text."
  @spec matches_device?(term(), String.t(), term()) :: {:ok, boolean()} | {:error, Ash.Error.t()}
  def matches_device?(query, device_uid, actor) do
    case parse(query) do
      {:ok, _normalized, filters} ->
        filters
        |> device_query(actor)
        |> Ash.Query.filter(uid == ^device_uid)
        |> Ash.exists(actor: actor)

      {:error, _invalid_selector} ->
        # Skip legacy selectors we cannot enforce. A failed inventory read
        # above must still propagate to the configuration compiler.
        {:ok, false}
    end
  end

  defp device_query(filters, actor) do
    Device
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> SRQLDeviceMatcher.apply_filters(filters)
  end

  defp parse(query) when is_binary(query) do
    case String.trim(query) do
      "" -> {:error, @empty}
      text -> parse_selector(text)
    end
  end

  defp parse(_query), do: {:error, @empty}

  defp parse_selector(text) do
    with {:ok, normalized} <- SRQLTargetQuery.validate(text, entity: :devices),
         {:ok, %{"filters" => filters} = ast} <- SRQLAst.parse(normalized),
         true <- is_nil(ast["time_filter"]),
         true <- complete_selector?(normalized, filters),
         :ok <- check_controls(filters),
         true <- Enum.all?(filters, &supported?/1) do
      {:ok, normalized, Enum.map(SRQLDeviceMatcher.extract_filters(ast), &cast_filter/1)}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, @unsupported}
    end
  end

  # Inclusion controls only remove default restrictions. Alone they could
  # match the fleet without the operator explicitly choosing in:devices.
  defp check_controls([]), do: :ok

  defp check_controls(filters) do
    controls = for %{"field" => field} <- filters, field in @controls, do: field

    cond do
      length(controls) == length(filters) -> {:error, @empty}
      Enum.uniq(controls) != controls -> {:error, "Specify each inclusion control only once."}
      true -> :ok
    end
  end

  # Sorting does not affect membership. Ignore it only alongside actual filters
  # so that a sort alone cannot turn an implicit in:devices into a fleet target.
  # Other controls such as mode: and repeated in: must still fail the count.
  defp complete_selector?(normalized, filters) do
    tokens = DeviceHostnameRdns.srql_tokens(normalized)

    terms =
      if filters == [], do: tokens, else: Enum.reject(tokens, &order_token?/1)

    case terms do
      ["in:devices" | tokens] when length(tokens) == length(filters) ->
        Enum.all?(tokens, fn token ->
          case String.split(token, ":", parts: 2) do
            [_, value] -> Regex.match?(@value, value)
            _ -> false
          end
        end)

      _ ->
        false
    end
  end

  defp order_token?(token) do
    case String.split(token, ":", parts: 2) do
      [key, value] ->
        String.downcase(key) in ["sort", "order"] and
          Regex.match?(@order_clauses, decode_order_value(value))

      _ ->
        false
    end
  end

  defp decode_order_value(value) do
    case Regex.run(@quoted_order, value) do
      [_, _quote, inner] -> Regex.replace(~r/\\(.)/su, inner, fn _, ch -> ch end)
      nil -> value
    end
  end

  # The device matcher implements LIKE as a substring comparison. An anchored
  # prefix or suffix would lose its anchor, broadening the selected cohort.
  defp supported?(%{"field" => field, "op" => "like", "value" => value})
       when field in @text_fields or field == "ip" do
    is_binary(value) and Regex.match?(~r/\A%[^%*]+%\z/u, value) and
      String.trim(String.trim(value, "%")) != ""
  end

  # Settings also offers scalar Device attributes the shared matcher can
  # enforce, but which are deliberately unavailable to credential rules.
  defp supported?(%{"field" => field, "op" => op, "value" => value})
       when field in @text_fields and op in ["eq", "in"] do
    Enum.all?(List.wrap(value), &literal?/1)
  end

  defp supported?(%{"field" => field, "op" => op, "value" => value})
       when field in @boolean_fields,
       do: op == "eq" and is_boolean(boolean_value(value))

  defp supported?(%{"field" => "type_id"} = filter), do: supported?(%{filter | "field" => "type"})

  defp supported?(%{"field" => "ip", "op" => op, "value" => value}) when op in ["eq", "in"] do
    Enum.all?(List.wrap(value), &(is_binary(&1) and DeviceLookup.canonical_ip(&1) != nil))
  end

  defp supported?(%{"field" => "uid", "op" => op, "value" => value}) when op in ["eq", "in"] do
    Enum.all?(List.wrap(value), &device_uid?/1)
  end

  # Device.os is a map and status is not a scalar Device attribute.
  defp supported?(%{"field" => field}) when field in ["ip", "uid", "os", "status"], do: false

  defp supported?(filter), do: SRQLDeviceMatcher.filters_supported?(%{"filters" => [filter]})

  defp literal?(value),
    do: is_binary(value) and String.trim(value) != "" and not String.contains?(value, ["*", "%"])

  # Match the spellings accepted by the devices SRQL parser and Settings.
  defp boolean_value(value) when is_binary(value) do
    case String.downcase(value) do
      truthy when truthy in ["true", "1", "yes"] -> true
      falsy when falsy in ["false", "0", "no"] -> false
      _ -> nil
    end
  end

  defp boolean_value(_value), do: nil

  # The generic equality matcher passes scalar SRQL strings straight to Ash.
  defp cast_filter(%{field: field, value: value} = filter) when field in @boolean_fields,
    do: %{filter | value: boolean_value(value)}

  defp cast_filter(%{field: field, op: "eq", value: value} = filter)
       when field in ["type", "type_id"],
       do: %{filter | value: String.to_integer(value)}

  defp cast_filter(filter), do: filter

  defp device_uid?("sr:" <> uuid), do: uuid?(uuid)
  defp device_uid?(uuid), do: uuid?(uuid)

  defp uuid?(uuid), do: byte_size(uuid) == 36 and match?({:ok, _}, Ecto.UUID.cast(uuid))
end
