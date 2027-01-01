defmodule ServiceRadar.Camera.EdgeSnapshot do
  @moduledoc """
  Asks a camera's agent for one still and caches the answer
  (OpenSpec `add-camera-walls-and-dashboard-catalog`, design D6).

  `request/2` claims the camera's `ServiceRadar.Camera.Snapshot` row and sends
  `camera.capture_snapshot` to the assigned agent, which runs the plugin
  assignment that discovered the camera. The command names that assignment and
  the vendor's camera id. It carries no address and no credential.

  The claim is taken before `request/2` returns; the command is sent from a task
  under `ServiceRadar.Reload.TaskSupervisor`, so the caller never waits for the
  agent. A refused dispatch is recorded on the row and reported by the next
  request.

  The rate limit is the claim, so it holds across every viewer and replica:

    * one request a minute while no answer has come back;
    * one request per `ServiceRadar.Camera.Poster.fresh_seconds/0` after a still
      or a reported failure, except `start_deadline_exceeded`: the agent was too
      busy to ask the camera, so it is tried again after the original minute.

  The image comes back in the command result. `split_result/1` removes it before
  the result is persisted or broadcast, because operators can read command rows,
  and `handle_command_result/3` stores it. Every write of a result names the
  request in its `WHERE`, so the result of a superseded request changes nothing.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Poster
  alias ServiceRadar.Camera.Snapshot
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.AgentCommandBus

  require Ash.Expr
  require Logger

  @command_type "camera.capture_snapshot"
  @capability "camera_snapshot"
  @claim_seconds 60
  @ttl_seconds 45
  @task_supervisor ServiceRadar.Reload.TaskSupervisor

  # The agent was too busy to run the request, so the camera was never asked.
  @retry_soon ~w(start_deadline_exceeded)

  @doc "The agent command type that fetches a still."
  @spec command_type() :: String.t()
  def command_type, do: @command_type

  @doc """
  Requests a still for `source` unless one was requested recently.

  Returns why the camera has no newer still yet: `"pending"`, or the class of
  the last failure. It does not wait for the dispatch. Options: `:now`, and
  `:dispatch`, which stands in for `AgentCommandBus.dispatch/4`.
  """
  @spec request(Source.t(), keyword()) :: String.t()
  def request(source, opts \\ [])

  def request(%Source{retired_at: %DateTime{}}, _opts), do: "camera_retired"
  def request(%Source{missing_since: %DateTime{}}, _opts), do: "camera_missing"

  def request(%Source{} = source, opts) do
    if Enum.all?(
         [source.assigned_agent_id, source.discovery_assignment_id, source.vendor_camera_id],
         &present?/1
       ),
       do: claim_and_dispatch(source, opts),
       else: "snapshot_unsupported"
  end

  defp claim_and_dispatch(source, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    request_id = Ash.UUIDv7.generate()

    case claim(source, request_id, now) do
      {:ok, %Snapshot{request_id: ^request_id} = row} -> dispatch(source, row, opts)
      {:ok, %Snapshot{} = row} -> reason(row)
      {:error, error} -> log_failure("claim", source.id, error)
    end
  end

  defp claim(source, request_id, now) do
    Snapshot
    |> Ash.Changeset.for_create(
      :claim,
      %{
        camera_source_id: source.id,
        request_id: request_id,
        requested_at: now,
        next_request_at: DateTime.shift(now, second: @claim_seconds)
      },
      actor: actor()
    )
    |> Ash.create()
  end

  defp dispatch(source, row, opts) do
    dispatch = Keyword.get(opts, :dispatch, &AgentCommandBus.dispatch/4)

    case Task.Supervisor.start_child(@task_supervisor, fn ->
           send_command(dispatch, source, row)
         end) do
      {:ok, _pid} -> :ok
      {:error, error} -> log_failure("dispatch", source.id, error)
    end

    reason(row)
  end

  defp send_command(dispatch, source, row) do
    payload = %{
      plugin_assignment_id: source.discovery_assignment_id,
      vendor_camera_id: source.vendor_camera_id
    }

    case dispatch.(source.assigned_agent_id, @command_type, payload,
           ttl_seconds: @ttl_seconds,
           required_capability: @capability,
           context: %{camera_source_id: source.id, request_id: row.request_id}
         ) do
      {:ok, _command_id} ->
        :ok

      # The claim stands, so an offline agent is tried again after a minute.
      {:error, error} ->
        fail(row, row.request_id, %{failure_class: dispatch_failure_class(error)})
    end
  end

  defp dispatch_failure_class({:agent_offline, _agent_id}), do: "agent_offline"

  defp dispatch_failure_class({:agent_capability_missing, _agent, _cap}),
    do: "agent_upgrade_required"

  defp dispatch_failure_class(_error), do: "dispatch_failed"

  defp reason(%Snapshot{failure_class: nil}), do: "pending"
  defp reason(%Snapshot{failure_class: failure_class}), do: failure_class

  @doc """
  Splits a command result into the part that may be persisted and broadcast,
  and the image (`nil` for other command types and for a failure).
  """
  @spec split_result(map()) :: {map(), binary() | nil}
  def split_result(%{command_type: @command_type} = data) do
    payload = if is_map(data[:payload]), do: data.payload, else: %{}

    with true <- data[:success] == true,
         encoded when is_binary(encoded) <- payload["image_base64"],
         {:ok, image} <- Base.decode64(encoded),
         true <- Snapshot.valid_jpeg?(image) do
      {%{data | payload: %{"image_bytes" => byte_size(image)}}, image}
    else
      _no_image ->
        {Map.merge(data, %{success: false, payload: %{"failure_class" => failure_class(payload)}}),
         nil}
    end
  end

  def split_result(data), do: {data, nil}

  defp failure_class(%{"failure_class" => class}) when is_binary(class) do
    if class =~ ~r/\A[a-z][a-z_]{0,63}\z/, do: class, else: "unknown"
  end

  defp failure_class(%{"error" => "payload_too_large"}), do: "image_too_large"
  defp failure_class(%{"image_base64" => _invalid}), do: "image_invalid"
  defp failure_class(_payload), do: "unknown"

  @doc "Caches the outcome of a persisted `camera.capture_snapshot` result."
  @spec handle_command_result(map(), binary() | nil, DateTime.t()) :: :ok
  def handle_command_result(%{command_type: @command_type} = data, image, received_at) do
    with {:ok, %AgentCommand{context: context}} <-
           AgentCommand.get_by_id(data.command_id, actor: actor()),
         %{"camera_source_id" => source_id, "request_id" => request_id} <- context,
         {:ok, %Snapshot{} = row} <- Ash.get(Snapshot, source_id, actor: actor()) do
      settle(row, request_id, data, image, received_at)
    else
      # The camera is gone.
      _missing -> :ok
    end
  end

  def handle_command_result(_data, _image, _received_at), do: :ok

  defp settle(row, request_id, data, nil, received_at) do
    failure_class = data.payload["failure_class"]

    params =
      if failure_class in @retry_soon,
        do: %{failure_class: failure_class},
        else: %{
          failure_class: failure_class,
          next_request_at: DateTime.shift(received_at, second: Poster.fresh_seconds())
        }

    fail(row, request_id, params)
  end

  defp settle(row, request_id, _data, image, received_at) do
    row
    |> Ash.Changeset.for_update(
      :store,
      %{
        image: image,
        captured_at: received_at,
        next_request_at: DateTime.shift(received_at, second: Poster.fresh_seconds())
      },
      actor: actor()
    )
    |> for_request(request_id)
    |> Ash.update()
    |> settled(row)
  end

  defp fail(row, request_id, params) do
    row
    |> Ash.Changeset.for_update(:fail, params, actor: actor())
    |> for_request(request_id)
    |> Ash.update()
    |> settled(row)
  end

  defp for_request(changeset, request_id),
    do: Ash.Changeset.filter(changeset, Ash.Expr.expr(request_id == ^request_id))

  defp settled({:ok, _row}, _claimed), do: :ok

  defp settled({:error, error}, claimed) do
    # A later request holds the claim.
    if !superseded?(error), do: log_failure("store", claimed.camera_source_id, error)
    :ok
  end

  defp superseded?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp superseded?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &superseded?/1)
  defp superseded?(_error), do: false

  # The error is named by class only: an Ash error can quote the image.
  defp log_failure(step, source_id, error) do
    Logger.warning("Camera snapshot #{step} failed",
      camera_source_id: source_id,
      error: error |> Map.get(:__struct__) |> inspect()
    )

    "snapshot_unavailable"
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp actor, do: SystemActor.system(:camera_edge_snapshot)
end
