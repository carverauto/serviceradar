defmodule ServiceRadar.Events.AuditWriter do
  @moduledoc """
  Publishes audit logs through `ServiceRadar.Events.InternalLogPublisher`.

  Provides a simple, idiomatic interface for recording audit trail events
  across the Elixir stack. Payloads use OCSF Log Activity (class_uid: 1008)
  on `logs.internal.audit`. `ServiceRadar.Events.InternalLogPublisher` owns
  the delivery, persistence and optional live-copy contract.

  ## Usage

      # Synchronous write
      AuditWriter.write(
        action: :create,
        resource_type: "integration_source",
        resource_id: source.id,
        resource_name: source.name,
        actor: current_user,
        details: %{endpoint: source.endpoint}
      )

      # Async write (fire and forget)
      AuditWriter.write_async(
        action: :update,
        resource_type: "user",
        resource_id: user.id,
        resource_name: user.email,
        actor: admin
      )

  ## Actions

  Supported actions map to OCSF activity IDs:
  - `:create` - Resource created (activity_id: 1)
  - `:read` - Resource accessed (activity_id: 2)
  - `:update` - Resource modified (activity_id: 3)
  - `:delete` - Resource removed (activity_id: 4)

  Custom action atoms are also supported and will use activity_id 3 (Update)
  with the action name preserved in the message.

  ## Required Options

  - `:action` - Atom describing the action (:create, :update, :delete, etc.)
  - `:resource_type` - String identifying the resource type (e.g., "user", "integration_source")
  - `:resource_id` - String or UUID of the resource

  ## Optional Options

  - `:resource_name` - Human-readable name for the resource
  - `:actor` - Map with :id, :email keys (user who performed action)
  - `:details` - Map of additional details to include
  - `:message` - Custom message (auto-generated if not provided)
  - `:severity` - :informational (default), :low, :medium, :high, :critical
  """

  alias ServiceRadar.Events.InternalLogPublisher
  alias ServiceRadar.EventWriter.OCSF

  require Logger

  @type action :: :create | :read | :update | :delete | atom()
  @type severity :: :informational | :low | :medium | :high | :critical

  @type opts :: [
          action: action(),
          resource_type: String.t(),
          resource_id: String.t() | Ecto.UUID.t(),
          resource_name: String.t() | nil,
          actor: map() | nil,
          details: map() | nil,
          message: String.t() | nil,
          severity: severity(),
          status: :success | :failure
        ]

  @doc """
  Publish an audit log synchronously.

  Returns `:ok` on success, `{:error, reason}` on failure.
  """
  @spec write(opts()) :: :ok | {:error, term()}
  def write(opts) do
    with {:ok, event} <- build_event(opts),
         :ok <- InternalLogPublisher.publish("audit", event) do
      :ok
    else
      {:error, reason} -> report_publish_failure(opts, reason)
    end
  rescue
    e ->
      Logger.error("Failed to publish audit log: #{inspect(e)}")
      report_publish_failure(opts, e)
  end

  # A lost audit record must be countable, not only a log line: a caller of
  # write_async/1 never sees the result.
  defp report_publish_failure(opts, reason) do
    :telemetry.execute(
      [:serviceradar, :audit, :publish_failed],
      %{count: 1},
      %{resource_type: failure_tag(opts, :resource_type), action: failure_tag(opts, :action)}
    )

    {:error, reason}
  end

  defp failure_tag(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp failure_tag(_opts, _key), do: nil

  @doc """
  Write an audit event asynchronously (fire and forget).

  Spawns a task to write the event. A failure is logged and counted on the
  `[:serviceradar, :audit, :publish_failed]` telemetry event, not returned.
  """
  @spec write_async(opts()) :: :ok
  def write_async(opts) do
    if Application.get_env(:serviceradar_core, :audit_writer_async?, true) do
      Task.start(fn -> write_async_result(opts) end)
    else
      write_async_result(opts)
    end

    :ok
  end

  defp write_async_result(opts) do
    case write(opts) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Async audit log publish failed: #{inspect(reason)}")
    end
  end

  @doc """
  Build an OCSF event map without writing it.

  Useful for batch operations or testing.
  """
  @spec build_event(opts()) :: {:ok, map()} | {:error, term()}
  def build_event(opts) do
    with {:ok, action} <- fetch_required(opts, :action),
         {:ok, resource_type} <- fetch_required(opts, :resource_type),
         {:ok, resource_id} <- fetch_required(opts, :resource_id) do
      resource_name = Keyword.get(opts, :resource_name)
      actor = Keyword.get(opts, :actor)
      details = Keyword.get(opts, :details, %{})
      severity = Keyword.get(opts, :severity, :informational)
      failed = Keyword.get(opts, :status, :success) == :failure

      {activity_id, activity_name, action_verb} = activity_for_action(action)
      severity_id = severity_to_id(severity)

      message =
        Keyword.get(opts, :message) ||
          build_message(resource_type, resource_name, action_verb, actor)

      now = DateTime.utc_now()

      event = %{
        id: Ash.UUIDv7.generate(),
        time: now,
        class_uid: OCSF.class_event_log_activity(),
        category_uid: OCSF.category_system_activity(),
        type_uid: OCSF.type_uid(OCSF.class_event_log_activity(), activity_id),
        activity_id: activity_id,
        activity_name: activity_name,
        severity_id: severity_id,
        severity: OCSF.severity_name(severity_id),
        message: message,
        status_id: if(failed, do: OCSF.status_failure(), else: OCSF.status_success()),
        status: if(failed, do: "Failure", else: "Success"),
        status_code: nil,
        status_detail: nil,
        metadata:
          OCSF.build_metadata(
            product_name: "ServiceRadar Core",
            correlation_uid: "#{resource_type}:#{resource_id}"
          ),
        observables: build_observables(resource_type, resource_id, resource_name),
        trace_id: nil,
        span_id: nil,
        actor: build_actor(actor),
        device: nil,
        src_endpoint: nil,
        log_name: resource_type,
        log_provider: "serviceradar.core",
        log_level: severity_to_level(severity),
        log_version: nil,
        unmapped: build_unmapped(resource_type, resource_id, action_verb, details),
        raw_data: nil,
        created_at: now
      }

      {:ok, event}
    end
  end

  # Private helpers

  defp fetch_required(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} when not is_nil(value) -> {:ok, value}
      _ -> {:error, {:missing_required, key}}
    end
  end

  defp activity_for_action(:create), do: {OCSF.activity_log_create(), "Create", "created"}
  defp activity_for_action(:read), do: {OCSF.activity_log_read(), "Read", "accessed"}
  defp activity_for_action(:update), do: {OCSF.activity_log_update(), "Update", "updated"}
  defp activity_for_action(:delete), do: {OCSF.activity_log_delete(), "Delete", "deleted"}
  defp activity_for_action(:enable), do: {OCSF.activity_log_update(), "Update", "enabled"}
  defp activity_for_action(:disable), do: {OCSF.activity_log_update(), "Update", "disabled"}
  defp activity_for_action(:revoke), do: {OCSF.activity_log_update(), "Update", "revoked"}

  defp activity_for_action(action) when is_atom(action) do
    {OCSF.activity_log_update(), "Update", Atom.to_string(action)}
  end

  defp severity_to_id(:informational), do: OCSF.severity_informational()
  defp severity_to_id(:low), do: OCSF.severity_low()
  defp severity_to_id(:medium), do: OCSF.severity_medium()
  defp severity_to_id(:high), do: OCSF.severity_high()
  defp severity_to_id(:critical), do: OCSF.severity_critical()
  defp severity_to_id(_), do: OCSF.severity_informational()

  defp severity_to_level(:informational), do: "info"
  defp severity_to_level(:low), do: "notice"
  defp severity_to_level(:medium), do: "warning"
  defp severity_to_level(:high), do: "error"
  defp severity_to_level(:critical), do: "critical"
  defp severity_to_level(_), do: "info"

  defp build_message(resource_type, resource_name, action_verb, nil) do
    name_part = if resource_name, do: " '#{resource_name}'", else: ""
    "#{humanize(resource_type)}#{name_part} #{action_verb}"
  end

  defp build_message(resource_type, resource_name, action_verb, actor) do
    actor_email = Map.get(actor, :email, "system")
    name_part = if resource_name, do: " '#{resource_name}'", else: ""
    "#{humanize(resource_type)}#{name_part} #{action_verb} by #{actor_email}"
  end

  defp humanize(string) when is_binary(string) do
    string
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp build_observables(resource_type, resource_id, resource_name) do
    observables = [
      %{name: to_string(resource_id), type: "Resource UID", type_id: 99}
    ]

    observables =
      if resource_name do
        [%{name: resource_name, type: "Resource Name", type_id: 99} | observables]
      else
        observables
      end

    [%{name: resource_type, type: "Resource Type", type_id: 99} | observables]
  end

  defp build_actor(nil), do: nil

  defp build_actor(actor) when is_map(actor) do
    actor_id = Map.get(actor, :id) || Map.get(actor, "id")
    actor_email = Map.get(actor, :email) || Map.get(actor, "email")

    user =
      %{}
      |> maybe_put(:uid, to_string_safe(actor_id))
      |> maybe_put(:email_addr, actor_email)
      |> maybe_put(:name, actor_email)

    if map_size(user) > 0, do: %{user: user}
  end

  defp build_actor(_), do: nil

  defp build_unmapped(resource_type, resource_id, action_verb, details) do
    base = %{
      "resource_type" => resource_type,
      "resource_id" => to_string(resource_id),
      "action" => action_verb
    }

    if is_map(details) and map_size(details) > 0 do
      Map.put(base, "details", stringify_keys(details))
    else
      base
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), stringify_value(v)}
      {k, v} -> {k, stringify_value(v)}
    end)
  end

  defp stringify_value(v) when is_atom(v) and not is_nil(v) and not is_boolean(v) do
    Atom.to_string(v)
  end

  defp stringify_value(v) when is_map(v), do: stringify_keys(v)
  defp stringify_value(v), do: v

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp to_string_safe(nil), do: nil
  defp to_string_safe(value), do: to_string(value)
end
