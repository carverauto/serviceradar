defmodule ServiceRadar.Identity.Passkeys do
  @moduledoc """
  Shared persistence and serialization rules for passkey ceremonies.

  Take the account lock before touching a pending enrollment or an existing
  credential. Password changes already hold it when they call clear/2.
  A credential or challenge created first is removed by the change. Going
  second must observe the new password or the missing challenge.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.Passkey
  alias ServiceRadar.Identity.PasskeyChallenge
  alias ServiceRadar.Identity.User

  require Ash.Query

  @actor SystemActor.system(:passkeys)
  @lifetime_seconds 120

  @doc "Run an operation with the current account under the password writer's lock."
  def locked(id, operation) do
    [User, Passkey, PasskeyChallenge]
    |> NotificationQueue.transact(fn ->
      User
      |> Ash.Query.for_read(:by_id, %{id: id}, actor: @actor)
      |> Ash.Query.lock("FOR NO KEY UPDATE")
      |> Ash.read_one(actor: @actor)
      |> case do
        {:ok, %User{} = user} -> operation.(user)
        {:ok, nil} -> {:refused, :missing}
        {:error, _} -> {:error, :unavailable}
      end
    end)
    |> case do
      # A refusal commits consumption of a challenge. A storage failure rolls back.
      {:ok, {:refused, reason}} -> {:error, reason}
      result -> result
    end
  end

  @doc "Remove credentials and pending enrollment together under the account lock."
  def clear(user_id, opts) do
    with :ok <- clear_for(Passkey, user_id, opts) do
      clear_for(PasskeyChallenge, user_id, opts)
    end
  end

  defp clear_for(resource, user_id, opts) do
    # The :clear action authorizes administrators independently of the
    # owner-only :read filter. This is one scoped DELETE returning no data.
    options =
      Keyword.merge(opts,
        authorize?: true,
        authorize_query?: false,
        strategy: :atomic,
        return_errors?: true
      )

    resource
    |> Ash.Query.filter(user_id == ^user_id)
    |> Ash.bulk_destroy(:clear, %{}, options)
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  def start(browser, purpose, expected, enrollment \\ %{}) do
    attrs = %{
      session_digest: digest(browser),
      purpose: purpose,
      user_id: enrollment[:user_id],
      label: enrollment[:label],
      expected: expected,
      expires_at: DateTime.shift(DateTime.utc_now(), second: @lifetime_seconds)
    }

    Ash.create(PasskeyChallenge, attrs, action: :start, actor: @actor)
  end

  @doc "DELETE RETURNING gives a challenge to exactly one caller, including across replicas."
  def consume(browser, purpose) do
    session_digest = digest(browser)

    PasskeyChallenge
    |> Ash.Query.filter(session_digest == ^session_digest and purpose == ^purpose)
    |> Ash.bulk_destroy(:destroy, %{},
      actor: @actor,
      strategy: :atomic,
      return_records?: true,
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success, records: [record]} ->
        if DateTime.after?(record.expires_at, DateTime.utc_now()),
          do: {:ok, record},
          else: {:error, :expired}

      %Ash.BulkResult{status: :success} ->
        {:error, :expired}

      _failure ->
        {:error, :unavailable}
    end
  end

  defp digest(browser), do: :crypto.hash(:sha256, browser)
end
