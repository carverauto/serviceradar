defmodule ServiceRadar.Identity.OAuthIdpTokenClaimCleanupDbTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.CliAuthCleanupWorker
  alias ServiceRadar.Identity.OAuthIdpTokenClaim
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:oauth_idp_token_claim_cleanup_db_test)
    %{actor: actor}
  end

  test "the daily cleanup deletes an expired claim and keeps a live one", %{actor: actor} do
    now = DateTime.utc_now()
    expired = digest()
    live = digest()

    {:ok, _} = OAuthIdpTokenClaim.claim(expired, DateTime.add(now, -60, :second), actor: actor)
    {:ok, _} = OAuthIdpTokenClaim.claim(live, DateTime.add(now, 3600, :second), actor: actor)

    assert :ok = CliAuthCleanupWorker.perform(%Oban.Job{args: %{}})

    assert {:error, _} = Ash.get(OAuthIdpTokenClaim, expired, actor: actor)
    assert {:ok, claim} = Ash.get(OAuthIdpTokenClaim, live, actor: actor)

    :ok = Ash.destroy(claim, actor: actor)
  end

  test "a live claim cannot be taken again, an expired one can", %{actor: actor} do
    now = DateTime.utc_now()
    held = digest()
    lapsed = digest()

    {:ok, _} = OAuthIdpTokenClaim.claim(held, DateTime.add(now, 3600, :second), actor: actor)
    {:ok, _} = OAuthIdpTokenClaim.claim(lapsed, DateTime.add(now, -60, :second), actor: actor)

    {:ok, again} = OAuthIdpTokenClaim.claim(held, DateTime.add(now, 7200, :second), actor: actor)
    assert Ash.Resource.get_metadata(again, :upsert_skipped) == true

    {:ok, retaken} =
      OAuthIdpTokenClaim.claim(lapsed, DateTime.add(now, 3600, :second), actor: actor)
    refute Ash.Resource.get_metadata(retaken, :upsert_skipped) == true

    for id <- [held, lapsed] do
      {:ok, claim} = Ash.get(OAuthIdpTokenClaim, id, actor: actor)
      :ok = Ash.destroy(claim, actor: actor)
    end
  end

  defp digest do
    :sha256 |> :crypto.hash(:crypto.strong_rand_bytes(32)) |> Base.encode16(case: :lower)
  end
end
