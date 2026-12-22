defmodule ServiceRadarWebNGWeb.MobileOAuthRotationDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers
  use ExUnitProperties

  import Ecto.Query, only: [from: 2]
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  test "a refresh whose response was lost can be retried", %{user: user} do
    {grant, first} = sign_in(user, installation())
    {:ok, lost} = refresh(first.refresh_token)

    assert {:ok, retried} = refresh(first.refresh_token)
    assert usable_refresh_tokens(grant) == 1
    assert {:ok, _} = refresh(retried.refresh_token)
    assert refresh(lost.refresh_token) == {:error, :invalid_grant}
  end

  test "replaying a token after its successor was used ends the sign-in", %{user: user} do
    {grant, first} = sign_in(user, installation())
    {:ok, second} = refresh(first.refresh_token)
    {:ok, third} = refresh(second.refresh_token)

    assert refresh(first.refresh_token) == {:error, :invalid_grant}
    assert refresh(third.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "a retry after the window ends the sign-in", %{user: user} do
    {grant, first} = sign_in(user, installation())
    {:ok, _} = refresh(first.refresh_token)
    age(first.refresh_token, 61)

    assert refresh(first.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "retrying does not extend the window", %{user: user} do
    {_grant, first} = sign_in(user, installation())
    {:ok, _} = refresh(first.refresh_token)
    age(first.refresh_token, 50)
    {:ok, _} = refresh(first.refresh_token)
    age(first.refresh_token, 11)

    assert refresh(first.refresh_token) == {:error, :invalid_grant}
  end

  # Whatever order tokens are presented in, one grant never has two usable
  # refresh tokens, and once it has ended nothing brings it back.
  property "at most one refresh token is ever usable", %{user: user} do
    step = one_of([constant(:newest), {:older, integer(1..4)}, {:age, integer(1..90)}])

    check all(steps <- list_of(step, min_length: 1, max_length: 12), max_runs: 40) do
      {grant, tokens} = sign_in(user, installation())

      Enum.reduce(steps, [tokens.refresh_token], fn step, issued ->
        ended? = reload(grant).revoked_at != nil
        {result, issued} = run(step, issued)

        if ended?, do: assert(result in [:aged, {:error, :invalid_grant}])

        expected = if reload(grant).revoked_at, do: 0, else: 1
        assert usable_refresh_tokens(grant) == expected
        issued
      end)
    end
  end

  defp run(:newest, [newest | _] = issued), do: present(newest, issued)
  defp run({:older, back}, issued), do: issued |> Enum.at(min(back, length(issued) - 1)) |> present(issued)

  defp run({:age, seconds}, issued) do
    Enum.each(issued, &age(&1, seconds))
    {:aged, issued}
  end

  defp present(token, issued) do
    case refresh(token) do
      {:ok, tokens} -> {:issued, [tokens.refresh_token | issued]}
      {:error, _} = error -> {error, issued}
    end
  end

  # Moves the time a token was spent into the past, in place of waiting.
  defp age(plaintext, seconds) do
    hash = OAuth.sha256_hex(plaintext)

    ServiceRadar.Repo.update_all(
      from(t in {"mcp_oauth_refresh_tokens", ServiceRadar.Identity.McpOAuthRefreshToken},
        where: t.token_hash == ^hash and not is_nil(t.revoked_at),
        update: [set: [revoked_at: datetime_add(t.revoked_at, ^(-seconds), "second")]]
      ),
      []
    )
  end
end
