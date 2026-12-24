defmodule ServiceRadar.Identity.Changes.MarkUserTokens do
  @moduledoc """
  Fills in a user-wide `ServiceRadar.Identity.RevokedToken`: every token issued
  to `user_id` before now is refused.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Identity.RevokedToken

  # Longer than the longest lifetime a token can be configured to have.
  @ttl_days 366

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    now = DateTime.utc_now()

    Ash.Changeset.force_change_attributes(changeset, %{
      jti: changeset |> Ash.Changeset.get_attribute(:user_id) |> RevokedToken.user_marker_jti(),
      revoked_at: now,
      revoked_before: now,
      expires_at: DateTime.shift(now, day: @ttl_days)
    })
  end
end
