defmodule ServiceRadar.Repo.Migrations.AddConsumedAtToDeviceAuthorizations do
  @moduledoc """
  When an approved CLI device authorization was exchanged for its token.

  Null means that it has not been exchanged.
  """

  use Ecto.Migration

  def change do
    alter table(:device_authorizations, prefix: "platform") do
      add(:consumed_at, :utc_datetime_usec)
    end
  end
end
