defmodule ServiceRadar.Jobs.JobSchedule do
  @moduledoc """
  Background job schedule resource for managing recurring job configurations.

  JobSchedules define when background jobs should be executed via cron expressions.
  They integrate with Oban for job execution and support dynamic configuration
  updates without requiring application restart.

  ## Fields

  - `:job_key` - Unique identifier for the job type
  - `:cron` - Cron expression defining execution schedule
  - `:timezone` - Timezone for cron evaluation (default: Etc/UTC)
  - `:args` - JSON arguments passed to the job worker
  - `:enabled` - Whether the schedule is active
  - `:unique_period_seconds` - Uniqueness constraint period
  - `:last_enqueued_at` - When the job was last enqueued

  ## Cron Expression Validation

  Cron expressions are validated using Oban's cron parser to ensure
  they are syntactically correct before being saved.
  """

  use Ash.Resource,
    domain: ServiceRadar.Jobs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOban]

  alias ServiceRadar.Inventory.Identity.DuplicateSweep
  alias ServiceRadar.Policies.Checks.ActorIsNil

  @identity_reconciliation_job_key "device_identity_reconciliation"
  @identity_reconciliation_cron "*/5 * * * *"
  @schedule_fields [:cron, :timezone, :args, :enabled, :unique_period_seconds]
  @schedule_manage_actions [
    :create,
    :update,
    :enable,
    :disable,
    :update_last_enqueued,
    :run_identity_reconciliation
  ]
  @schedule_timestamp_fields [:last_enqueued_at]

  postgres do
    table "ng_job_schedules"
    repo ServiceRadar.Repo
    schema "platform"
  end

  oban do
    triggers do
      trigger :identity_reconciliation do
        queue :maintenance
        # AshOban defaults these to 3 and 2. Oban fetches by priority before age,
        # so in a queue that holds priority-0 work the scheduler and worker are
        # not fetched while any of that work is available: the schedule runs
        # only when something raises it. Priority 0 puts them in arrival order.
        # Every AshOban trigger and scheduled action sets it for the same reason.
        scheduler_priority 0
        worker_priority 0
        # Avoid immediate retry storms on a 5-minute schedule; the next cron tick retries.
        max_attempts 1
        extra_args &ServiceRadar.Oban.AshObanQueueResolver.job_meta/1
        read_action :identity_reconciliation
        scheduler_cron @identity_reconciliation_cron
        action :run_identity_reconciliation

        scheduler_module_name ServiceRadar.Jobs.JobSchedule.IdentityReconciliationScheduler
        worker_module_name ServiceRadar.Jobs.JobSchedule.IdentityReconciliationWorker
      end
    end
  end

  code_interface do
    define :get_by_job_key, action: :by_job_key, args: [:job_key]
    define :list_enabled, action: :enabled
  end

  actions do
    defaults [:read]

    read :by_job_key do
      argument :job_key, :string, allow_nil?: false
      get? true
      filter expr(job_key == ^arg(:job_key))
    end

    read :enabled do
      description "All enabled schedules"
      filter expr(enabled == true)
    end

    read :identity_reconciliation do
      description "Identity reconciliation schedules eligible for execution"
      filter expr(job_key == ^@identity_reconciliation_job_key and enabled == true)
      pagination keyset?: true, default_limit: 1
    end

    create :create do
      accept [:job_key | @schedule_fields]

      validate fn changeset, _context ->
        cron = Ash.Changeset.get_attribute(changeset, :cron)
        validate_cron_expression(cron)
      end
    end

    update :update do
      # Non-atomic: uses function validation for cron expression
      require_atomic? false
      accept @schedule_fields

      validate fn changeset, _context ->
        cron = Ash.Changeset.get_attribute(changeset, :cron)

        if cron do
          validate_cron_expression(cron)
        else
          :ok
        end
      end
    end

    update :enable do
      change set_attribute(:enabled, true)
    end

    update :disable do
      change set_attribute(:enabled, false)
    end

    update :update_last_enqueued do
      description "Update the last_enqueued_at timestamp"
      accept @schedule_timestamp_fields
    end

    update :run_identity_reconciliation do
      description "Run scheduled device identity reconciliation (AshOban)"
      require_atomic? false
      # Keep failed ReconciliationRun writes outside an Ash transaction so adding a changeset
      # error does not roll them back.
      transaction? false

      change fn changeset, _context ->
        require Logger

        schedule = changeset.data
        actor = ServiceRadar.Actors.SystemActor.system(:identity_reconciliation_job)

        Logger.info("Starting identity reconciliation job #{schedule.job_key} (#{schedule.id})")

        max_merges = extract_max_merges(schedule.args)

        base_opts = [
          actor: actor,
          trigger: :scheduled,
          job_schedule_id: schedule.id
        ]

        reconcile_opts =
          if is_integer(max_merges) and max_merges > 0 do
            Keyword.put(base_opts, :max_merges, max_merges)
          else
            base_opts
          end

        case ServiceRadar.Inventory.IdentityReconciler.reconcile_duplicates(reconcile_opts) do
          {:ok, stats} ->
            Logger.info("Identity reconciliation completed: #{inspect(stats)}")
            Ash.Changeset.change_attribute(changeset, :last_enqueued_at, DateTime.utc_now())

          {:error, reason} ->
            details = DuplicateSweep.classify_error(reason)
            summary = DuplicateSweep.format_error_summary(reason)

            Logger.warning(
              "Identity reconciliation failed: #{summary}",
              job_key: schedule.job_key,
              job_schedule_id: schedule.id,
              stage: details.stage,
              scan: details.scan,
              sqlstate: details.sqlstate,
              error_class: details.error_class,
              duration_ms: details.duration_ms
            )

            Ash.Changeset.add_error(
              changeset,
              message: "identity reconciliation failed: #{summary}"
            )
        end
      end
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    # The AshOban cron scheduler/worker read this resource with NO actor
    # (cron-inserted scheduler jobs carry no stored actor). PR #2713
    # (a78c5645, 2026-02-06) restricted reads to viewer+, which silently
    # filtered the scheduler's nil-actor read to zero rows: the scheduler
    # kept completing while enqueueing nothing, and identity reconciliation
    # never ran again (ng_job_schedules.last_enqueued_at froze at the
    # deploy). Scope a nil-actor bypass to the scheduler's read action only,
    # mirroring the nil-actor allowance the same PR kept for system manage
    # actions below.
    bypass action(:identity_reconciliation) do
      authorize_if ActorIsNil
    end

    read_viewer_plus()

    # Operators and admins can create and update
    policy action(@schedule_manage_actions) do
      authorize_if actor_attribute_equals(:role, :operator)
      authorize_if actor_attribute_equals(:role, :admin)
      # Allow system operations (no actor)
      authorize_if ActorIsNil
    end
  end

  attributes do
    integer_primary_key :id

    attribute :job_key, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "Unique identifier for the job type"
    end

    attribute :cron, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "Cron expression for schedule"
    end

    attribute :timezone, :string do
      default "Etc/UTC"
      public? true
      constraints max_length: 50
      description "Timezone for cron evaluation"
    end

    attribute :args, :map do
      default %{}
      public? true
      description "Arguments passed to the job worker"
    end

    attribute :enabled, :boolean do
      default true
      public? true
      description "Whether this schedule is active"
    end

    attribute :unique_period_seconds, :integer do
      public? true
      description "Uniqueness constraint period in seconds"
    end

    attribute :last_enqueued_at, :utc_datetime_usec do
      public? true
      description "When the job was last enqueued"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  calculations do
    calculate :status_label,
              :string,
              expr(
                if enabled do
                  "Enabled"
                else
                  "Disabled"
                end
              )
  end

  identities do
    identity :unique_job_key, [:job_key]
  end

  def identity_reconciliation_job_key, do: @identity_reconciliation_job_key
  def identity_reconciliation_cron, do: @identity_reconciliation_cron

  # Cron expression validation using Oban's parser
  defp validate_cron_expression(nil), do: :ok
  defp validate_cron_expression(""), do: {:error, field: :cron, message: "cannot be empty"}

  defp validate_cron_expression(cron) when is_binary(cron) do
    case Oban.Cron.Expression.parse(cron) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        {:error, field: :cron, message: "invalid cron expression: #{Exception.message(error)}"}
    end
  end

  defp extract_max_merges(%{"max_merges" => value}), do: parse_positive_int(value)
  defp extract_max_merges(%{max_merges: value}), do: parse_positive_int(value)
  defp extract_max_merges(_), do: nil

  defp parse_positive_int(value) when is_integer(value) and value > 0, do: value

  defp parse_positive_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> int
      _ -> nil
    end
  end

  defp parse_positive_int(_), do: nil
end
