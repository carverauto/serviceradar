defmodule ServiceRadar.Repo.Migrations.CreateOauthIdpTokenClaims do
  @moduledoc """
  Single-use claims on the IdP refresh token of a web login, so one login token
  reaches at most one authorization grant. Holds SHA-256 digests only.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    create table(:oauth_idp_token_claims, primary_key: false, prefix: @prefix) do
      add(:token_digest, :text, primary_key: true)
      add(:expires_at, :utc_datetime_usec, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:oauth_idp_token_claims, [:expires_at], prefix: @prefix))
  end

  def down do
    drop(table(:oauth_idp_token_claims, prefix: @prefix))
  end
end
