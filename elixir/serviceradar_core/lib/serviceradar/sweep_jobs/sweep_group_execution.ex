defmodule ServiceRadar.SweepJobs.SweepGroupExecution do
  @moduledoc """
  Execution tracking for sweep groups.

  Each time a sweep group runs, an execution record is created to track:
  - Execution status (pending, running, completed, failed)
  - Timing (started_at, completed_at, duration)
  - Results summary (hosts_total, hosts_available)
  - Which agent executed the sweep

  ## Lifecycle

  1. `pending` - Execution scheduled/queued
  2. `running` - Sweep in progress
  3. `completed` - Sweep finished successfully
  4. `failed` - Sweep encountered an error

  ## Usage

      # Start an execution
      execution =
        SweepGroupExecution
        |> Ash.Changeset.for_create(:start, %{sweep_group_id: group.id, agent_id: "agent-1"})
        |> Ash.create!()

      # Mark as completed
      execution
      |> Ash.Changeset.for_update(:complete, %{hosts_total: 100, hosts_available: 95})
      |> Ash.update!()
  """

  use Ash.Resource,
    domain: ServiceRadar.SweepJobs,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer]

  @execution_start_fields [:sweep_group_id, :agent_id, :config_version]
  @execution_result_fields [:hosts_total, :hosts_available, :hosts_failed]
  @banner_grab_summary_fields [:banner_grab_summary]

  postgres do
    table "sweep_group_executions"
    repo ServiceRadar.Repo
    schema "platform"

    # An execution describes one run of one group and is meaningless once that
    # group is gone, so deleting the group takes its executions with it. Without
    # this the foreign key defaults to NO ACTION and a single execution row makes
    # its sweep group undeletable.
    references do
      reference :sweep_group, on_delete: :delete
    end

    custom_indexes do
      index [:sweep_group_id, :started_at],
        name: "sweep_group_executions_group_started_idx"

      index [:status],
        name: "sweep_group_executions_status_idx"
    end
  end

  paper_trail do
    primary_key_type :uuid
    table_name "sweep_group_execution_versions"
    mixin {ServiceRadar.SweepJobs.SweepGroupExecution.PaperTrailMixin, :mixin, []}
    change_tracking_mode :full_diff
    attributes_as_attributes [:sweep_group_id]
    store_action_name? true
    store_action_inputs? true
    create_version_on_destroy? true
    ignore_attributes [:inserted_at, :updated_at]
  end

  actions do
    defaults [:read, :destroy]

    create :start do
      description "Start a new execution"

      accept @execution_start_fields

      change set_attribute(:status, :running)
      change set_attribute(:started_at, &DateTime.utc_now/0)
    end

    update :complete do
      description "Mark execution as completed"
      require_atomic? false

      accept @execution_result_fields

      change set_attribute(:status, :completed)
      change set_attribute(:completed_at, &DateTime.utc_now/0)

      change fn changeset, _context ->
        started_at = changeset.data.started_at
        completed_at = DateTime.utc_now()

        if started_at do
          duration_ms = DateTime.diff(completed_at, started_at, :millisecond)
          Ash.Changeset.change_attribute(changeset, :duration_ms, duration_ms)
        else
          changeset
        end
      end
    end

    update :fail do
      description "Mark execution as failed"
      require_atomic? false

      argument :error_message, :string, allow_nil?: false

      change set_attribute(:status, :failed)
      change set_attribute(:completed_at, &DateTime.utc_now/0)

      change fn changeset, _context ->
        error_msg = Ash.Changeset.get_argument(changeset, :error_message)

        changeset
        |> Ash.Changeset.change_attribute(:error_message, error_msg)
        |> then(fn cs ->
          started_at = cs.data.started_at
          completed_at = DateTime.utc_now()

          if started_at do
            duration_ms = DateTime.diff(completed_at, started_at, :millisecond)
            Ash.Changeset.change_attribute(cs, :duration_ms, duration_ms)
          else
            cs
          end
        end)
      end
    end

    update :update_progress do
      description "Update execution progress"

      accept @execution_result_fields
    end

    update :record_banner_grab_phase do
      description "Record the completed banner-grab phase summary for audit"
      require_atomic? false

      accept @banner_grab_summary_fields
    end

    read :by_group do
      argument :sweep_group_id, :uuid, allow_nil?: false

      filter expr(sweep_group_id == ^arg(:sweep_group_id))

      prepare build(sort: [started_at: :desc])
    end

    read :recent do
      argument :limit, :integer, default: 10

      prepare build(sort: [started_at: :desc])
      prepare build(limit: arg(:limit))
    end

    read :running do
      filter expr(status == :running)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    operator_action_type([:create, :update])
    admin_action_type(:destroy)
    read_all()
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :pending
      constraints one_of: [:pending, :running, :completed, :failed, :cancelled]
      description "Current execution status"
    end

    attribute :started_at, :utc_datetime do
      allow_nil? true
      public? true
      description "When execution started"
    end

    attribute :completed_at, :utc_datetime do
      allow_nil? true
      public? true
      description "When execution completed"
    end

    attribute :duration_ms, :integer do
      allow_nil? true
      public? true
      description "Execution duration in milliseconds"
    end

    attribute :hosts_total, :integer do
      allow_nil? true
      public? true
      default 0
      description "Total hosts targeted"
    end

    attribute :hosts_available, :integer do
      allow_nil? true
      public? true
      default 0
      description "Hosts that responded"
    end

    attribute :hosts_failed, :integer do
      allow_nil? true
      public? true
      default 0
      description "Hosts that failed to respond"
    end

    attribute :error_message, :string do
      allow_nil? true
      public? true
      description "Error message if failed"
    end

    attribute :agent_id, :string do
      allow_nil? true
      public? true
      description "Which agent executed this sweep"
    end

    attribute :config_version, :string do
      allow_nil? true
      public? true
      description "Config version hash used for this execution"
    end

    attribute :sweep_group_id, :uuid do
      allow_nil? false
      public? true
      description "The sweep group that was executed"
    end

    attribute :scanner_metrics, :map do
      allow_nil? true
      public? true
      default %{}

      description """
      Scanner performance metrics from the agent.
      Contains: packets_sent, packets_recv, packets_dropped, ring_blocks_processed,
      ring_blocks_dropped, retries_attempted, retries_successful, ports_allocated,
      ports_released, port_exhaustion_count, rate_limit_deferrals, rate_limit_waits,
      source_port_waits, rate_limit_wait_time_ms, source_port_wait_time_ms,
      rx_drop_rate_percent
      """
    end

    attribute :banner_grab_summary, :map do
      allow_nil? true
      public? true
      default %{}

      description """
      Banner-grab phase summary counters from the agent.
      Contains phase-level totals only; individual probe observations are not
      written to AshPaperTrail.
      """
    end

    attribute :received_chunk_indexes, {:array, :integer} do
      allow_nil? false
      public? true
      default []
      description "Distinct data-chunk indexes already ingested for this execution"
    end

    attribute :expected_chunk_count, :integer do
      allow_nil? true
      public? true
      description "Data-chunk count carried on the results, once known"
    end

    attribute :expected_chunk_indexes, {:array, :integer} do
      allow_nil? true
      public? true

      description """
      Exact data-chunk indexes the agent durably appended, set from a cancel
      marker. When nil the expected set is 0..expected_chunk_count-1.
      """
    end

    attribute :close_cancelled, :boolean do
      allow_nil? false
      public? true
      default false
      description "Latched when any record of the execution is cancelled"
    end

    attribute :close_terminal_seen, :boolean do
      allow_nil? false
      public? true
      default false
      description "Latched when the final data chunk or the cancel marker is ingested"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :sweep_group, ServiceRadar.SweepJobs.SweepGroup do
      allow_nil? false
      define_attribute? false
      destination_attribute :id
      source_attribute :sweep_group_id
    end

    has_many :host_results, ServiceRadar.SweepJobs.SweepHostResult do
      destination_attribute :execution_id
    end
  end

  calculations do
    calculate :success_rate,
              :float,
              expr(
                if hosts_total > 0 do
                  hosts_available * 100.0 / hosts_total
                else
                  0.0
                end
              )
  end
end
