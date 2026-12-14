defmodule ServiceRadar.Camera.ArchiveDestinationActivation do
  @moduledoc """
  Lets the control plane of a hosted install choose the bucket that new
  recordings are uploaded to.

  The first activation also turns cloud upload on. Later ones only move uploads
  to another bucket of the same storage, so a customer who turned upload off
  keeps it off however often the control plane repeats the call.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Storage.StorageEntitlements

  @actor SystemActor.system(:archive_destination_activation)
  @credential_slots [
    :writer_credential_secret_id,
    :reader_credential_secret_id,
    :retention_credential_secret_id
  ]

  @type refusal ::
          :archive_destination_not_found
          | :archive_destination_operator_managed
          | :archive_destination_reference_mismatch
          | :archive_credentials_missing
          | :storage_plan_missing

  @doc "Makes a registered control-plane destination the active one."
  @spec activate(Ecto.UUID.t()) :: {:ok, map()} | {:error, refusal() | term()}
  def activate(binding_id) when is_binary(binding_id) do
    with {:ok, binding} <- delivered_binding(binding_id),
         {:ok, settings} <- RecordingArchiveSettings.get_settings(actor: @actor),
         :ok <- same_storage(settings.active_archive_binding_id, binding),
         :ok <- credentials_delivered(settings),
         :ok <- plan_applied(),
         {:ok, settings} <- save(settings, binding) do
      {:ok, projection(settings, binding)}
    end
  end

  @doc "The active destination and whether cloud upload is on."
  @spec status() :: {:ok, map()} | {:error, term()}
  def status do
    with {:ok, settings} <- RecordingArchiveSettings.get_settings(actor: @actor),
         {:ok, binding} <- active_binding(settings.active_archive_binding_id) do
      {:ok, projection(settings, binding)}
    end
  end

  defp delivered_binding(binding_id) do
    case active_binding(binding_id) do
      {:ok, %ArchiveBinding{} = binding} ->
        if ArchiveBinding.control_plane?(binding),
          do: {:ok, binding},
          else: {:error, :archive_destination_operator_managed}

      {:ok, nil} ->
        {:error, :archive_destination_not_found}

      {:error, _reason} = error ->
        error
    end
  end

  defp active_binding(nil), do: {:ok, nil}

  defp active_binding(binding_id),
    do: Ash.get(ArchiveBinding, binding_id, actor: @actor, not_found_error?: false)

  defp same_storage(nil, _binding), do: :ok

  defp same_storage(active_id, binding) do
    with {:ok, active} <- active_binding(active_id) do
      cond do
        is_nil(active) ->
          :ok

        not ArchiveBinding.control_plane?(active) ->
          {:error, :archive_destination_operator_managed}

        active.provisioning_ref == binding.provisioning_ref ->
          :ok

        # Another reference is another storage: its video would stop counting
        # toward the limit and would never be overwritten.
        true ->
          {:error, :archive_destination_reference_mismatch}
      end
    end
  end

  defp credentials_delivered(settings) do
    delivered? =
      Enum.all?(@credential_slots, fn slot ->
        case Map.get(settings, slot) do
          nil ->
            false

          secret_id ->
            {:ok, secret} = RecordingArchiveSettings.inspect_credential_secret(secret_id)
            secret.managed_by_cloud? and secret.status == :available
        end
      end)

    if delivered?, do: :ok, else: {:error, :archive_credentials_missing}
  end

  defp plan_applied do
    case StorageEntitlements.effective_state() do
      %{hosted?: true, applied?: true, recordings: %{enabled: true}} -> :ok
      _state -> {:error, :storage_plan_missing}
    end
  end

  defp save(%{active_archive_binding_id: id} = settings, %{id: id}), do: {:ok, settings}

  defp save(%{active_archive_binding_id: nil}, binding),
    do:
      RecordingArchiveSettings.save_settings(
        %{active_archive_binding_id: binding.id, archive_enabled: true},
        actor: @actor
      )

  defp save(_settings, binding),
    do:
      RecordingArchiveSettings.save_settings(%{active_archive_binding_id: binding.id},
        actor: @actor
      )

  defp projection(settings, binding) do
    %{
      schema_version: 1,
      binding_id: binding && binding.id,
      generation: binding && binding.generation,
      provisioning_ref: binding && binding.provisioning_ref,
      archive_enabled: settings.archive_enabled
    }
  end
end
