defmodule ServiceRadar.Repo.Migrations.RemoveCredentialPayloadFromVersionHistory do
  @moduledoc """
  Removes the stored credential payload from existing
  `platform.network_credential_secret_versions` rows.

  Version rows record who changed a credential and which of its public fields
  changed. The payload belongs only in `platform.network_credential_secrets`;
  `NetworkCredentialSecret` no longer copies it into `changes`.

  Every other key in `changes`, and every other column, is left as it was.
  `down/0` is a no-op: the removed values cannot be restored.
  """

  use Ecto.Migration

  def up do
    # serviceradar:allow-startup-maintenance - one UPDATE of the credential
    # version table, which gains a row per operator or rotation change and is
    # pruned by AuditVersionRetentionWorker. It takes row locks only on rows
    # that still have the key, is idempotent, and touches no telemetry table.
    execute(remove_payload_sql())
  end

  def down, do: :ok

  @doc false
  def remove_payload_sql do
    """
    UPDATE platform.network_credential_secret_versions
    SET changes = changes - 'encrypted_secret_payload'
    WHERE changes ? 'encrypted_secret_payload'
    """
  end
end
