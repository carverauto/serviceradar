defmodule ServiceRadar.NetworkDiscovery.Validations.SeedAuthorized do
  @moduledoc """
  Requires `settings.credentials.manage` to add or change a seed of a discovery
  job that carries an SNMP credential.

  The mapper uses the job's credential for every seed without a credential of
  its own, so a new seed is a new destination for it.
  """

  use Ash.Resource.Validation

  alias Ash.Changeset.OriginalDataNotAvailable
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized
  alias ServiceRadar.Credentials.Validations.CredentialReference
  alias ServiceRadar.NetworkDiscovery.MapperJob

  require Logger

  @impl true
  def atomic(%{data: %OriginalDataNotAvailable{}}, _opts, context) do
    if CredentialDestinationAuthorized.permitted?(context.actor),
      do: :ok,
      else: {:not_atomic, "checking the job's credential requires the loaded seed"}
  end

  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, _opts, context) do
    if CredentialDestinationAuthorized.permitted?(context.actor) or
         CredentialReference.changed(changeset, :seed) == :unchanged do
      :ok
    else
      changeset |> Ash.Changeset.get_attribute(:mapper_job_id) |> check_job()
    end
  end

  # The job is required, so the missing value is reported without this check.
  defp check_job(nil), do: :ok

  defp check_job(job_id) do
    actor = SystemActor.system(:mapper_seed_validation)

    case Ash.get(MapperJob, job_id, actor: actor, not_found_error?: false) do
      {:ok, %{snmp_credential_secret_id: secret_id}} when not is_nil(secret_id) ->
        CredentialDestinationAuthorized.refusal(:seed)

      {:ok, _without_credential} ->
        :ok

      {:error, reason} ->
        Logger.error("Discovery job lookup failed during validation: #{inspect(reason)}")
        {:error, field: :seed, message: "Could not read this job. Retry the change."}
    end
  end
end
