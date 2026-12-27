defmodule ServiceRadar.CredentialDestinationTestHelpers do
  @moduledoc false

  # Shared by the database tests of the rule in
  # `ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized`.

  import ExUnit.Assertions

  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret

  @system SystemActor.system(:credential_destination_test)

  def assert_refused(result, field), do: assert(message(result, field) =~ "needs permission")

  def message(result, field) do
    assert {:error, %Invalid{errors: errors}} = result
    assert %{message: message} = Enum.find(errors, &match?(%{field: ^field}, &1))
    message
  end

  def create(resource, attrs, actor),
    do: Ash.create(resource, attrs, action: :create, actor: actor)

  def update(record, attrs, actor), do: Ash.update(record, attrs, action: :update, actor: actor)

  def reload(%resource{id: id}, load \\ []),
    do: Ash.get!(resource, id, actor: @system, load: load)

  def secret!(provider, kind) do
    attrs = %{
      name: unique_name(),
      provider: provider,
      credential_kind: kind,
      secret_payload: "example-payload"
    }

    {:ok, secret} = create(NetworkCredentialSecret, attrs, @system)
    secret
  end

  def unique_name, do: "Example #{Ash.UUID.generate()}"
end
