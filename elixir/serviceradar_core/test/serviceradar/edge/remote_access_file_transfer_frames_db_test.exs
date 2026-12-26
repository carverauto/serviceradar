defmodule ServiceRadar.Edge.RemoteAccessFileTransferFramesDbTest do
  @moduledoc """
  Agent file-transfer frames against stored transfers: only the agent and session that own a
  transfer may update it, and a finished transfer keeps its first outcome.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.RemoteAccessFileTransfer
  alias ServiceRadar.Edge.RemoteAccessFileTransfers
  alias ServiceRadar.Edge.RemoteAccessSession

  @moduletag :integration

  @system_actor SystemActor.system(:remote_access_file_transfer_frames_test)

  defmodule AuditSink do
    @moduledoc false

    def write_async(opts) do
      send(self(), {:audit, opts[:action]})
      :ok
    end
  end

  test "a frame updates a transfer only for the agent and session that own it" do
    transfer = create_transfer!()
    before = stored(transfer)
    frame = outcome_frame(transfer, "completed")

    assert {:error, :file_transfer_agent_mismatch} =
             handle(%{frame | agent_id: "agent-other"})

    assert {:error, :file_transfer_agent_mismatch} = handle(Map.delete(frame, :agent_id))

    assert {:error, :file_transfer_session_mismatch} =
             handle(%{frame | session_id: Ecto.UUID.generate()})

    assert {:error, :file_transfer_session_mismatch} = handle(Map.delete(frame, :session_id))
    assert stored(transfer) == before

    assert {:ok, _transfer} = handle(frame)
    assert stored(transfer).status == :completed
  end

  test "a finished transfer keeps its outcome when its agent reports something else" do
    for status <- ["completed", "denied", "failed", "canceled", "quota_exhausted"] do
      transfer = create_transfer!()
      assert {:ok, _transfer} = handle(outcome_frame(transfer, status))
      finished = stored(transfer)
      other_status = if status == "completed", do: "failed", else: "completed"

      for frame <- [
            outcome_frame(transfer, other_status),
            frame(transfer, "file_transfer_progress", %{status: "started"}),
            frame(transfer, "file_transfer_progress", %{
              status: "in_progress",
              bytes_transferred: 1
            })
          ] do
        assert {:error, :file_transfer_already_finished} = handle(frame)
        assert stored(transfer) == finished
      end
    end
  end

  test "a repeated outcome returns the stored transfer and is not recorded again" do
    transfer = create_transfer!()
    frame = outcome_frame(transfer, "completed")

    assert {:ok, _transfer} = handle(frame)
    assert_received {:audit, :remote_access_file_transfer_completed}
    finished = stored(transfer)

    assert {:ok, repeated} = handle(frame)
    assert repeated.id == transfer.id
    assert repeated.status == :completed
    assert stored(transfer) == finished
    refute_received {:audit, _action}
  end

  test "an update from a copy read before the transfer finished is refused" do
    unfinished_copy = create_transfer!()
    assert {:ok, _transfer} = handle(outcome_frame(unfinished_copy, "completed"))
    finished = stored(unfinished_copy)

    assert {:error, _stale} =
             RemoteAccessFileTransfers.fail(unfinished_copy, "late failure", opts())

    assert stored(unfinished_copy) == finished
  end

  defp handle(frame), do: RemoteAccessFileTransfers.handle_agent_frame(frame, opts())

  defp opts, do: [recording: nil, audit_writer: AuditSink]

  defp outcome_frame(transfer, status) do
    frame(transfer, "file_transfer_outcome", %{
      status: status,
      bytes_transferred: 2048,
      files_transferred: 1,
      sha256: String.duplicate("b", 64)
    })
  end

  defp frame(transfer, frame_type, payload) do
    %{
      session_id: transfer.session_id,
      agent_id: transfer.agent_id,
      frame_type: frame_type,
      data: Jason.encode!(Map.put(payload, :transfer_id, transfer.id))
    }
  end

  defp stored(transfer) do
    transfer.id
    |> RemoteAccessFileTransfer.get_by_id!(actor: @system_actor)
    |> Map.take([
      :status,
      :byte_count,
      :file_count,
      :sha256,
      :failure_reason,
      :started_at,
      :completed_at,
      :updated_at
    ])
  end

  defp create_transfer! do
    session =
      RemoteAccessSession.create_session!(
        %{
          attach_ticket_hash: Ecto.UUID.generate(),
          attach_expires_at:
            DateTime.utc_now() |> DateTime.shift(minute: 1) |> DateTime.truncate(:second),
          target_host: "192.0.2.10",
          protocol: :ssh,
          adapter: :ssh,
          agent_id: "agent-owner",
          credential_custody_mode: :user_present
        },
        actor: @system_actor
      )

    RemoteAccessFileTransfer.create_transfer!(
      %{
        session_id: session.id,
        target_host: session.target_host,
        agent_id: session.agent_id,
        operation: :download,
        direction: :read,
        credential_custody_mode: session.credential_custody_mode,
        target_path: "/var/log/example.log",
        redacted_path: "/var/log/example.log",
        path_hash: String.duplicate("a", 64)
      },
      actor: @system_actor
    )
  end
end
