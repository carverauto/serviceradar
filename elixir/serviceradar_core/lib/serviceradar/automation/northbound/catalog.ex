defmodule ServiceRadar.Automation.Northbound.Catalog do
  @moduledoc """
  Eligibility helpers for provider-neutral northbound actions.

  The operator catalog exposes configured, active northbound descriptors.
  Retained Ansible providers are an internal compatibility surface and are
  never synchronized or exposed by this read path.

  A plugin action whose credential requirement declares
  `credential_source: package_rule` has the `rule_input` property of its input
  schema annotated with the credential rules the operator may choose, as
  `enum` (rule ids), `x-enum-labels` (rule id to rule name) and
  `x-credential-rule-options` (a list of `%{"id", "label"}`). Only the rule id
  and name are exposed. The descriptor itself was authorized for the caller by
  `:launchable_for_scope`; the choice is enforced again at dispatch, so the
  annotation is presentation only.

  Empty choices retain `enum: []` and carry
  `x-credential-rule-options-empty: true`; lookup failures carry
  `x-credential-rule-options-error: true`. Required credential inputs are added
  to the schema's `required` list, allowing consumers to block an unsatisfiable
  form while still permitting omitted optional credentials.
  """

  alias ServiceRadar.Automation.Northbound.ActionDescriptor
  alias ServiceRadar.Automation.Northbound.ActionProvider
  alias ServiceRadar.Automation.Northbound.PluginPackageContext

  require Logger

  @type action_summary :: %{
          id: String.t(),
          descriptor_id: String.t() | nil,
          label: String.t(),
          description: String.t() | nil,
          provider_type: String.t(),
          provider_name: String.t() | nil,
          scope: String.t(),
          destination: String.t() | nil,
          input_schema: map(),
          safety_classification: String.t(),
          requires_confirmation: boolean(),
          timeout_seconds: pos_integer(),
          metadata: map()
        }

  @spec eligible_device_actions(term(), keyword()) :: [action_summary()]
  def eligible_device_actions(scope, opts \\ []) do
    scope |> list_device_actions(opts) |> actions_or_empty()
  end

  @spec eligible_interface_actions(term(), keyword()) :: [action_summary()]
  def eligible_interface_actions(scope, opts \\ []) do
    scope |> descriptor_actions("interface", opts) |> actions_or_empty()
  end

  @doc """
  Lists device-scoped actions, preserving read failures so callers can tell an
  empty catalog from an unavailable one.

  With `access: :view`, lists active non-Ansible actions for callers holding
  `northbound.actions.view`; dispatch still requires `northbound.actions.launch`.
  Otherwise lists the actions the caller may launch.
  """
  @spec list_device_actions(term(), keyword()) :: {:ok, [action_summary()]} | {:error, term()}
  def list_device_actions(scope, opts \\ []) do
    descriptor_actions(scope, "device", opts)
  end

  @spec launchable_device_actions?(term()) :: boolean()
  def launchable_device_actions?(scope), do: eligible_device_actions(scope) != []

  @spec launchable_interface_actions?(term()) :: boolean()
  def launchable_interface_actions?(scope), do: eligible_interface_actions(scope) != []

  defp actions_or_empty({:ok, actions}), do: actions
  defp actions_or_empty({:error, _reason}), do: []

  defp descriptor_actions(scope, action_scope, opts) do
    read_action =
      if Keyword.get(opts, :access) == :view, do: :enabled_for_scope, else: :launchable_for_scope

    with {:ok, descriptors} <-
           ActionDescriptor
           |> Ash.Query.for_read(read_action, %{scope: action_scope})
           |> Ash.read(scope: scope),
         {:ok, pairs} <- descriptor_providers(descriptors, scope, Keyword.get(opts, :access)) do
      {:ok,
       Enum.map(pairs, fn {descriptor, provider} ->
         descriptor_summary(descriptor, provider, scope, action_scope, opts)
       end)}
    end
  end

  defp descriptor_providers([], _scope, _access), do: {:ok, []}

  defp descriptor_providers(descriptors, _scope, :view) do
    {:ok,
     for %{provider: %ActionProvider{status: :active, provider_type: type} = provider} =
           descriptor <- descriptors,
         type != :ansible do
       {descriptor, provider}
     end}
  end

  defp descriptor_providers(descriptors, scope, _access) do
    provider_ids = descriptors |> Enum.map(& &1.provider_id) |> Enum.uniq()

    with {:ok, providers} <-
           ActionProvider.list_launch_candidates_by_ids(provider_ids, scope: scope) do
      providers_by_id = Map.new(providers, &{&1.id, &1})

      {:ok,
       for descriptor <- descriptors,
           provider = Map.get(providers_by_id, descriptor.provider_id),
           not is_nil(provider) do
         {descriptor, provider}
       end}
    end
  end

  defp descriptor_summary(descriptor, provider, scope, action_scope, opts) do
    %{
      id: "northbound:#{descriptor.id}",
      descriptor_id: descriptor.id,
      label: descriptor.label,
      description: descriptor.description,
      provider_type: to_string(provider.provider_type),
      provider_name: provider.name,
      scope: action_scope,
      destination: nil,
      input_schema: input_schema(descriptor, provider, scope, opts),
      safety_classification: to_string(descriptor.safety_classification),
      requires_confirmation: descriptor.requires_confirmation,
      timeout_seconds: descriptor.timeout_seconds,
      # Provider-specific descriptor metadata used by the provider-neutral
      # invocation and dispatch paths.
      metadata: descriptor.metadata || %{}
    }
  end

  defp input_schema(descriptor, provider, scope, opts) do
    context = Keyword.get(opts, :plugin_package_context, PluginPackageContext)
    schema = descriptor.input_schema || %{}
    actor = scope_actor(scope)

    schema =
      case context.rule_options(descriptor, provider, actor: actor) do
        {:ok, options} when map_size(options) > 0 ->
          put_rule_options(schema, options)

        {:error, reason} ->
          Logger.warning(
            "rule_options lookup failed for descriptor #{descriptor.id}: #{inspect(reason)}"
          )

          inputs = PluginPackageContext.package_rule_inputs(descriptor.credential_requirements)
          put_rule_options_error(schema, inputs)

        _no_options ->
          schema
      end

    put_required_inputs(
      schema,
      PluginPackageContext.package_rule_required_inputs(descriptor.credential_requirements)
    )
  end

  defp put_required_inputs(schema, []), do: schema

  defp put_required_inputs(schema, inputs) do
    required_key =
      if Map.has_key?(schema, :required) and not Map.has_key?(schema, "required"),
        do: :required,
        else: "required"

    required =
      case Map.get(schema, required_key) do
        values when is_list(values) -> values
        _ -> []
      end

    Map.put(schema, required_key, Enum.uniq(required ++ inputs))
  end

  defp put_rule_options_error(schema, []), do: schema

  defp put_rule_options_error(schema, inputs) do
    {properties_key, properties} = properties(schema)

    properties =
      Enum.reduce(inputs, properties, fn input_key, acc ->
        property_key = Enum.find(Map.keys(acc), input_key, &(to_string(&1) == input_key))
        property = acc |> Map.get(property_key, %{}) |> then(&if is_map(&1), do: &1, else: %{})
        Map.put(acc, property_key, Map.put(property, "x-credential-rule-options-error", true))
      end)

    Map.put(schema, properties_key, properties)
  end

  defp put_rule_options(schema, options_by_input) do
    {properties_key, properties} = properties(schema)

    properties =
      Enum.reduce(options_by_input, properties, fn {input_key, options}, acc ->
        property_key = Enum.find(Map.keys(acc), input_key, &(to_string(&1) == input_key))

        property =
          acc
          |> Map.get(property_key, %{})
          |> rule_option_property(options)

        Map.put(acc, property_key, property)
      end)

    Map.put(schema, properties_key, properties)
  end

  defp properties(schema) do
    cond do
      is_map(Map.get(schema, "properties")) -> {"properties", Map.get(schema, "properties")}
      is_map(Map.get(schema, :properties)) -> {:properties, Map.get(schema, :properties)}
      true -> {"properties", %{}}
    end
  end

  defp rule_option_property(property, options) do
    property = if is_map(property), do: property, else: %{}
    ids = Enum.map(options, & &1["id"])

    property
    |> Map.put("x-credential-rule-options", options)
    |> Map.put("x-enum-labels", Map.new(options, &{&1["id"], &1["label"]}))
    |> Map.put("enum", ids)
    |> then(fn property ->
      if ids == [], do: Map.put(property, "x-credential-rule-options-empty", true), else: property
    end)
  end

  defp scope_actor(%{actor: actor}) when not is_nil(actor), do: actor
  defp scope_actor(%{user: user}) when not is_nil(user), do: user
  defp scope_actor(scope), do: scope
end
