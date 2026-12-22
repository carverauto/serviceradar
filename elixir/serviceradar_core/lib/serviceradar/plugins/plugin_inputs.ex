defmodule ServiceRadar.Plugins.PluginInputs do
  @moduledoc """
  First-class generic plugin input payload contract.

  Schema: `serviceradar.plugin_inputs.v1`

  This payload allows control-plane resolved SRQL inputs (devices, interfaces,
  or other entities) to be passed to WASM plugins without plugin-side SRQL
  execution or API credentials.
  """

  alias ServiceRadar.Plugins.IdentityUtils
  alias ServiceRadar.Plugins.MapUtils
  alias ServiceRadar.Plugins.PayloadUtils

  @schema_id "serviceradar.plugin_inputs.v1"
  @target_pages_schema_id "serviceradar.plugin_target_pages.v1"
  @paginated_targets_capability "get_target_page"
  @soft_limit_bytes 262_144
  @hard_limit_bytes 1_000_000
  @wasm_payload_limit_bytes 2_097_152
  @single_target_page_overhead_bytes 256
  @paginated_hard_limit_bytes 16_000_000
  @max_items_per_input 500
  @paginated_max_items_per_input 10_000
  @default_chunk_size 100
  @paginated_default_chunk_size 5_000

  @schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => [
      "schema",
      "policy_id",
      "policy_version",
      "agent_id",
      "generated_at",
      "inputs"
    ],
    "properties" => %{
      "schema" => %{"type" => "string", "const" => @schema_id},
      "policy_id" => %{"type" => "string", "minLength" => 1},
      "policy_version" => %{"type" => "integer", "minimum" => 1},
      "agent_id" => %{"type" => "string", "minLength" => 1},
      "generated_at" => %{"type" => "string"},
      "template" => %{"type" => "object"},
      "inputs" => %{
        "type" => "array",
        "minItems" => 1,
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => [
            "name",
            "entity",
            "query",
            "chunk_index",
            "chunk_total",
            "chunk_hash",
            "items"
          ],
          "properties" => %{
            "name" => %{"type" => "string", "minLength" => 1},
            "entity" => %{"type" => "string", "minLength" => 1},
            "query" => %{"type" => "string", "minLength" => 1},
            "chunk_index" => %{"type" => "integer", "minimum" => 0},
            "chunk_total" => %{"type" => "integer", "minimum" => 1},
            "chunk_hash" => %{"type" => "string", "pattern" => "^[a-f0-9]{64}$"},
            "items" => %{
              "type" => "array",
              "minItems" => 1,
              "maxItems" => @max_items_per_input,
              "items" => %{"type" => "object"}
            }
          }
        }
      }
    }
  }

  # Derived directly from @schema so top-level envelope keys and base input
  # fields cannot drift. Requiring both "delivery" (const "paginated") and
  # "item_count" on every input block also prevents mixed-mode payloads from
  # relaxing limits for inline blocks.
  @paginated_schema @schema
                    |> put_in(
                      ["properties", "inputs", "items", "properties", "delivery"],
                      %{"type" => "string", "const" => "paginated"}
                    )
                    |> put_in(
                      ["properties", "inputs", "items", "properties", "item_count"],
                      %{"type" => "integer", "minimum" => 0}
                    )
                    |> update_in(
                      ["properties", "inputs", "items", "required"],
                      &(&1 ++ ["delivery", "item_count"])
                    )
                    |> put_in(
                      ["properties", "inputs", "items", "properties", "items", "minItems"],
                      0
                    )
                    |> put_in(
                      ["properties", "inputs", "items", "properties", "items", "maxItems"],
                      @paginated_max_items_per_input
                    )

  # The top-level keys the control plane owns in a `serviceradar.plugin_inputs.v1`
  # payload. Derived from @schema rather than restated, so the list and the schema
  # that enforces it cannot drift.
  #
  # A package `config_schema` describes the knobs an OPERATOR may set. None of
  # these are operator config: the reconciler generates them, and the operator's
  # knobs live one level down under "template".
  @envelope_keys @schema |> Map.fetch!("properties") |> Map.keys() |> Enum.sort()

  @type input_descriptor :: %{
          required(:name) => String.t(),
          required(:entity) => String.t(),
          required(:query) => String.t()
        }

  @spec schema_id() :: String.t()
  def schema_id, do: @schema_id

  @spec target_pages_schema_id() :: String.t()
  def target_pages_schema_id, do: @target_pages_schema_id

  @spec paginated_targets_capability() :: String.t()
  def paginated_targets_capability, do: @paginated_targets_capability

  @spec envelope_keys() :: [String.t()]
  def envelope_keys, do: @envelope_keys

  @spec soft_limit_bytes() :: pos_integer()
  def soft_limit_bytes, do: @soft_limit_bytes

  @spec hard_limit_bytes() :: pos_integer()
  def hard_limit_bytes, do: @hard_limit_bytes

  @spec paginated_hard_limit_bytes() :: pos_integer()
  def paginated_hard_limit_bytes, do: @paginated_hard_limit_bytes

  @spec wasm_payload_limit_bytes() :: pos_integer()
  def wasm_payload_limit_bytes, do: @wasm_payload_limit_bytes

  @spec paginated_max_items_per_input() :: pos_integer()
  def paginated_max_items_per_input, do: @paginated_max_items_per_input

  @spec paginated_default_chunk_size() :: pos_integer()
  def paginated_default_chunk_size, do: @paginated_default_chunk_size

  @spec paginated_payload?(term()) :: boolean()
  def paginated_payload?(%{"inputs" => inputs}) when is_list(inputs) and inputs != [] do
    Enum.all?(inputs, fn
      %{"delivery" => "paginated"} -> true
      %{delivery: "paginated"} -> true
      _ -> false
    end)
  end

  def paginated_payload?(%{inputs: inputs}) when is_list(inputs) and inputs != [] do
    paginated_payload?(%{"inputs" => inputs})
  end

  def paginated_payload?(_), do: false

  @doc """
  Externalizes paginated input item lists into a host-only
  `serviceradar.plugin_target_pages.v1` envelope so Wasm `get_config` only
  receives compact input metadata while the agent serves pages through
  `get_target_page`.
  """
  @spec externalize_paginated_targets(map()) :: {map(), map() | nil}
  def externalize_paginated_targets(params) when is_map(params) do
    params = stringify_keys(params)

    case Map.get(params, "inputs") do
      inputs when is_list(inputs) and inputs != [] ->
        {wasm_inputs, host_inputs} =
          Enum.map_reduce(inputs, [], fn input, acc ->
            input = stringify_keys(input)
            items = Map.get(input, "items") || []

            item_count =
              if items == [], do: Map.get(input, "item_count") || 0, else: length(items)

            normalized_host_input =
              input
              |> Map.put("delivery", "paginated")
              |> Map.put("item_count", item_count)

            wasm_input = Map.put(normalized_host_input, "items", [])

            {wasm_input, [normalized_host_input | acc]}
          end)

        host_params = %{
          "schema" => @target_pages_schema_id,
          "inputs" => Enum.reverse(host_inputs)
        }

        {Map.put(params, "inputs", wasm_inputs), host_params}

      _ ->
        {params, nil}
    end
  end

  @spec validate(map()) :: :ok | {:error, [String.t()]}
  def validate(params) when is_map(params) do
    params = stringify_keys(params)

    if plugin_inputs_payload?(params) do
      do_validate(params)
    else
      :ok
    end
  end

  def validate(_), do: {:error, ["plugin inputs payload must be an object"]}

  @spec payload_size_bytes(map()) :: non_neg_integer()
  def payload_size_bytes(payload) when is_map(payload),
    do: PayloadUtils.payload_size_bytes(payload)

  @doc """
  Splits `items` into one payload per chunk.

  Pass `single_chunk: true` when the consuming plugin's work belongs to the
  assignment as a whole rather than to the individual items. Chunking such a
  consumer does not divide its work, it repeats it: every chunk becomes its own
  assignment and each one runs the same whole-instance job. A single chunk is
  therefore never split, and a target set too large to deliver in one payload
  is an error rather than a silent multiplication.
  """
  @spec chunk_single_input_payloads(map(), input_descriptor(), [map()], keyword()) ::
          {:ok, [map()]} | {:error, [String.t()]}
  def chunk_single_input_payloads(base_payload, input, items, opts \\ [])

  def chunk_single_input_payloads(base_payload, input, items, opts)
      when is_map(base_payload) and is_map(input) and is_list(items) do
    single_chunk? = Keyword.get(opts, :single_chunk, false)
    paginated_targets? = Keyword.get(opts, :paginated_targets, false)

    {default_chunk_size, max_items, default_hard_limit} =
      if paginated_targets? do
        {@paginated_default_chunk_size, @paginated_max_items_per_input,
         @paginated_hard_limit_bytes}
      else
        {@default_chunk_size, @max_items_per_input, @hard_limit_bytes}
      end

    chunk_size =
      PayloadUtils.clamp_chunk_size(
        Keyword.get(opts, :chunk_size, default_chunk_size),
        default_chunk_size,
        max_items
      )

    hard_limit = Keyword.get(opts, :hard_limit_bytes, default_hard_limit)
    max_rules = Keyword.get(opts, :max_rules_per_assignment, 256)

    normalized_items =
      items
      |> Enum.map(&normalize_item/1)
      |> Enum.sort_by(&item_sort_key/1)

    with :ok <- validate_paginated_item_bounds(normalized_items, paginated_targets?),
         {:ok, sized_chunks} <-
           chunks_for(
             base_payload,
             input,
             normalized_items,
             chunk_size,
             hard_limit,
             max_items,
             max_rules,
             single_chunk?,
             paginated_targets?
           ),
         {:ok, payloads} <- build_payloads(base_payload, input, sized_chunks, paginated_targets?),
         :ok <- validate_payload_sizes(payloads, hard_limit) do
      {:ok, payloads}
    else
      {:error, _} = error -> error
    end
  end

  def chunk_single_input_payloads(_base_payload, _input, _items, _opts) do
    {:error, ["base payload/input/items types are invalid"]}
  end

  defp build_payloads(base_payload, input, chunks, paginated_targets?) do
    payload_base = MapUtils.stringify_keys(base_payload)
    input = MapUtils.stringify_keys(input)
    total = length(chunks)

    payloads =
      chunks
      |> Enum.with_index()
      |> Enum.map(fn {chunk, index} ->
        input_entry =
          maybe_put_paginated_metadata(
            %{
              "name" => Map.get(input, "name"),
              "entity" => Map.get(input, "entity"),
              "query" => Map.get(input, "query"),
              "chunk_index" => index,
              "chunk_total" => total,
              "chunk_hash" => chunk_hash(chunk),
              "items" => chunk
            },
            paginated_targets?,
            length(chunk)
          )

        payload_base
        |> prune_rule_bindings_for_chunk(chunk)
        |> Map.put("schema", @schema_id)
        |> Map.put("inputs", [input_entry])
      end)

    errors =
      Enum.flat_map(payloads, fn payload ->
        case do_validate(payload) do
          :ok -> []
          {:error, errs} -> errs
        end
      end)

    case errors do
      [] -> {:ok, payloads}
      _ -> {:error, errors}
    end
  end

  defp maybe_put_paginated_metadata(input_entry, true, item_count) do
    input_entry
    |> Map.put("delivery", "paginated")
    |> Map.put("item_count", item_count)
  end

  defp maybe_put_paginated_metadata(input_entry, _paginated_targets?, _item_count),
    do: input_entry

  defp validate_payload_sizes(payloads, hard_limit) do
    PayloadUtils.validate_payload_sizes(
      payloads,
      hard_limit,
      "generated plugin inputs payload exceeds hard size limit"
    )
  end

  defp chunks_for(
         base_payload,
         input,
         items,
         _chunk_size,
         hard_limit,
         max_items,
         _max_rules,
         true,
         paginated_targets?
       ) do
    enforce_single_chunk(base_payload, input, items, hard_limit, max_items, paginated_targets?)
  end

  defp chunks_for(
         base_payload,
         input,
         items,
         chunk_size,
         hard_limit,
         max_items,
         max_rules,
         _single_chunk?,
         paginated_targets?
       ) do
    items
    |> Enum.chunk_every(chunk_size)
    |> Enum.flat_map(&chunk_by_max_rules(&1, max_rules))
    |> then(
      &enforce_size_chunks(base_payload, input, &1, hard_limit, max_items, paginated_targets?)
    )
  end

  defp chunk_by_max_rules(items, max_rules)
       when is_integer(max_rules) and max_rules > 0 and length(items) > 1 do
    {chunks, current, _seen} =
      Enum.reduce(items, {[], [], MapSet.new()}, fn item, {acc, cur, seen} ->
        rule_id = Map.get(item, "credential_rule_id")

        cond do
          is_nil(rule_id) or rule_id == "" or MapSet.member?(seen, rule_id) ->
            {acc, [item | cur], seen}

          MapSet.size(seen) >= max_rules and cur != [] ->
            {[Enum.reverse(cur) | acc], [item], MapSet.new([rule_id])}

          true ->
            {acc, [item | cur], MapSet.put(seen, rule_id)}
        end
      end)

    chunks = if current == [], do: chunks, else: [Enum.reverse(current) | chunks]
    Enum.reverse(chunks)
  end

  defp chunk_by_max_rules(items, _max_rules), do: [items]

  defp prune_rule_bindings_for_chunk(payload_base, chunk) do
    case get_in(payload_base, ["template", "rule_bindings"]) do
      bindings when is_map(bindings) ->
        referenced =
          chunk
          |> Enum.map(&Map.get(&1, "credential_rule_id"))
          |> Enum.reject(&(&1 in [nil, ""]))
          |> MapSet.new()

        pruned = Map.take(bindings, MapSet.to_list(referenced))
        put_in(payload_base, ["template", "rule_bindings"], pruned)

      _ ->
        payload_base
    end
  end

  # A single-chunk input must never be split: each extra chunk is an extra
  # assignment, and an assignment whose work is the whole instance repeats that
  # work rather than dividing it. Both bounds therefore fail loudly, naming the
  # target query as the thing to narrow.
  defp enforce_single_chunk(_base_payload, _input, [], _hard_limit, _max_items, _paginated?),
    do: {:ok, []}

  defp enforce_single_chunk(base_payload, input, items, hard_limit, max_items, paginated_targets?) do
    count = length(items)

    if count > max_items do
      {:error,
       [
         "single-assignment input resolved #{count} targets, above the " <>
           "#{max_items} item limit: narrow the target query"
       ]}
    else
      enforce_single_chunk_size(base_payload, input, items, hard_limit, paginated_targets?)
    end
  end

  defp enforce_single_chunk_size(base_payload, input, items, hard_limit, paginated_targets?) do
    size =
      base_payload
      |> build_test_payload(input, items, paginated_targets?)
      |> PayloadUtils.payload_size_bytes()

    if size > hard_limit do
      {:error,
       [
         "single-assignment input payload is #{size} bytes, above the " <>
           "#{hard_limit} byte limit: narrow the target query"
       ]}
    else
      {:ok, [items]}
    end
  end

  defp enforce_size_chunks(base_payload, input, chunks, hard_limit, max_items, paginated_targets?) do
    PayloadUtils.enforce_size_chunks(
      chunks,
      &split_chunk_until_fits(base_payload, input, &1, hard_limit, max_items, paginated_targets?)
    )
  end

  defp split_chunk_until_fits(
         base_payload,
         input,
         chunk,
         hard_limit,
         max_items,
         paginated_targets?
       ) do
    PayloadUtils.split_chunk_until_fits(
      chunk,
      hard_limit,
      max_items,
      &build_test_payload(base_payload, input, &1, paginated_targets?),
      "single input item exceeds hard size limit"
    )
  end

  defp build_test_payload(base_payload, input, chunk, paginated_targets?) do
    payload_base = MapUtils.stringify_keys(base_payload)
    input = MapUtils.stringify_keys(input)

    input_entry =
      maybe_put_paginated_metadata(
        %{
          "name" => Map.get(input, "name"),
          "entity" => Map.get(input, "entity"),
          "query" => Map.get(input, "query"),
          "chunk_index" => 0,
          "chunk_total" => 1,
          "chunk_hash" => chunk_hash(chunk),
          "items" => chunk
        },
        paginated_targets?,
        length(chunk)
      )

    payload_base
    |> prune_rule_bindings_for_chunk(chunk)
    |> Map.put("schema", @schema_id)
    |> Map.put("inputs", [input_entry])
  end

  defp do_validate(params) do
    if paginated_payload?(params) do
      with :ok <-
             PayloadUtils.validate_schema_and_size(
               params,
               @paginated_schema,
               @paginated_hard_limit_bytes,
               "plugin inputs payload exceeds hard size limit of #{@paginated_hard_limit_bytes} bytes"
             ),
           :ok <- validate_paginated_inputs(params) do
        validate_paginated_wasm_bounds(params)
      end
    else
      PayloadUtils.validate_schema_and_size(
        params,
        @schema,
        @hard_limit_bytes,
        "plugin inputs payload exceeds hard size limit of #{@hard_limit_bytes} bytes"
      )
    end
  end

  defp validate_paginated_item_bounds(_items, false), do: :ok

  defp validate_paginated_item_bounds(items, true) do
    if Enum.any?(items, &single_item_exceeds_wasm_page_limit?/1) do
      {:error,
       [
         "single paginated target item exceeds Wasm page payload limit of #{@wasm_payload_limit_bytes} bytes"
       ]}
    else
      :ok
    end
  end

  defp validate_paginated_inputs(%{"inputs" => inputs}) when is_list(inputs) do
    errors =
      inputs
      |> Enum.with_index()
      |> Enum.flat_map(fn {input, index} ->
        items = Map.get(input, "items") || []
        item_count = Map.get(input, "item_count")

        cond do
          items != [] and is_integer(item_count) and item_count != length(items) ->
            [
              "inputs[#{index}].item_count (#{item_count}) does not match items length (#{length(items)})"
            ]

          items != [] and Enum.any?(items, &single_item_exceeds_wasm_page_limit?/1) ->
            [
              "inputs[#{index}] contains a target item exceeding Wasm page payload limit of #{@wasm_payload_limit_bytes} bytes"
            ]

          true ->
            []
        end
      end)

    case errors do
      [] -> :ok
      _ -> {:error, errors}
    end
  end

  defp validate_paginated_inputs(_params), do: :ok

  defp validate_paginated_wasm_bounds(params) do
    {wasm_params, _host_params} = externalize_paginated_targets(params)
    validate_wasm_config_size(wasm_params)
  end

  @doc """
  Checks the compact guest configuration after target externalization.
  Run overrides are attached later, so the agent checks the merged size
  again before returning the whole configuration through `get_config`.
  """
  @spec validate_externalized_wasm_config(map(), map() | nil) :: :ok | {:error, [String.t()]}
  def validate_externalized_wasm_config(wasm_params, %{"schema" => @target_pages_schema_id})
      when is_map(wasm_params),
      do: validate_wasm_config_size(wasm_params)

  def validate_externalized_wasm_config(_wasm_params, _host_params), do: :ok

  defp validate_wasm_config_size(wasm_params) do
    compact_size = PayloadUtils.payload_size_bytes(wasm_params)

    if compact_size > @wasm_payload_limit_bytes do
      {:error,
       [
         "paginated plugin config is #{compact_size} bytes after externalizing targets, " <>
           "exceeding the #{@wasm_payload_limit_bytes} byte Wasm payload limit"
       ]}
    else
      :ok
    end
  end

  defp single_item_exceeds_wasm_page_limit?(item) do
    byte_size(Jason.encode!(item)) + @single_target_page_overhead_bytes >
      @wasm_payload_limit_bytes
  end

  defp plugin_inputs_payload?(%{"schema" => @schema_id}), do: true
  defp plugin_inputs_payload?(%{"inputs" => _}), do: true
  defp plugin_inputs_payload?(_), do: false

  defp normalize_item(%{} = item), do: stringify_keys(item)
  defp normalize_item(_), do: %{}

  defp item_sort_key(item) do
    IdentityUtils.item_identity(item)
  end

  defp chunk_hash(items) do
    IdentityUtils.chunk_hash(items, &item_sort_key/1)
  end

  defp stringify_keys(value), do: MapUtils.stringify_keys(value)
end
