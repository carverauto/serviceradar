defmodule ServiceRadar.Observability.ZenRule do
  @moduledoc """
  Zen rule definitions for log normalization.

  Rules compile to GoRules/Zen JSON decision models. The ingestion path evaluates
  Zen rules in core-elx through the Rustler NIF.
  """

  use ServiceRadar.Observability.ZenPresetResource,
    table: "zen_rules",
    accept: [
      :name,
      :description,
      :enabled,
      :order,
      :stream_name,
      :subject,
      :template,
      :builder_config,
      :jdm_definition,
      :agent_id,
      :pack_id,
      :pack_version,
      :managed,
      :template_fingerprint,
      :parameter_overrides
    ],
    fields: [
      {:name, :string, [allow_nil?: false]},
      {:description, :string, []},
      {:enabled, :boolean, [default: true]},
      {:order, :integer, [default: 100]},
      {:stream_name, :string, [allow_nil?: false, default: "events"]},
      {:subject, :string, [allow_nil?: false]},
      {:format, :atom,
       [
         allow_nil?: false,
         default: :json,
         constraints: [one_of: [:json, :protobuf, :otel_metrics]]
       ]},
      {:template, :string, [allow_nil?: false]},
      {:builder_config, :map, [default: %{}]},
      {:jdm_definition, :map,
       [
         description:
           "User-authored JDM JSON from the rule editor (takes precedence over template)"
       ]},
      {:compiled_jdm, :map, [default: %{}, public?: false]},
      {:kv_revision, :integer, [public?: false]},
      {:agent_id, :string, [allow_nil?: false, default: "default-agent"]},
      {:pack_id, :string, []},
      {:pack_version, :string, []},
      {:managed, :boolean, [default: false, allow_nil?: false]},
      {:template_fingerprint, :string, []},
      {:parameter_overrides, :map, [default: %{}, allow_nil?: false]}
    ],
    active_sort: [order: :asc, inserted_at: :asc],
    create_validations: [ServiceRadar.Observability.Validations.ZenRule],
    update_validations: [ServiceRadar.Observability.Validations.ZenRule],
    create_changes: [
      ServiceRadar.TelemetryWriter.QueueRuleSnapshot,
      ServiceRadar.Observability.Changes.CompileZenRule,
      ServiceRadar.Observability.Changes.SyncZenRule
    ],
    update_changes: [
      ServiceRadar.TelemetryWriter.QueueRuleSnapshot,
      ServiceRadar.Observability.Changes.CompileZenRule,
      ServiceRadar.Observability.Changes.SyncZenRule
    ],
    destroy_changes: [
      ServiceRadar.TelemetryWriter.QueueRuleSnapshot,
      ServiceRadar.Observability.Changes.SyncZenRule
    ],
    extra_operator_actions: [:set_kv_revision],
    extra_code_interface: [quote(do: define(:set_kv_revision, action: :set_kv_revision))],
    extra_actions: [
      quote do
        update :set_kv_revision do
          accept [:kv_revision]
        end
      end
    ]
end
