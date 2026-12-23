defmodule ServiceRadar.Security.RateLimiterTakeTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Security.RateLimiter

  setup_all do
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)
    :ok
  end

  setup do
    clear = fn ->
      :ets.whereis(RateLimiter.__table__()) != :undefined &&
        :ets.delete_all_objects(RateLimiter.__table__())
    end

    clear.()
    on_exit(clear)
  end

  test "requests sent at the same moment cannot pass the limit together" do
    results =
      1..50
      |> Enum.map(fn _ -> Task.async(fn -> RateLimiter.take(auth_password_account: "a") end) end)
      |> Task.await_many()

    assert Enum.count(results, &match?({:ok, _places}, &1)) == 5
  end

  test "a request takes a place in every limit or in none" do
    for _ <- 1..5,
        do:
          {:ok, _places} =
            RateLimiter.take(auth_password_account: "a", auth_password_address: "ip")

    assert {:error, {:auth_password_account, "a"}, retry_after} =
             RateLimiter.take(auth_password_account: "a", auth_password_address: "ip")

    assert retry_after in 1..60
    {limit, _window} = RateLimiter.resolve_bucket(:auth_password_address)
    assert RateLimiter.remaining(:auth_password_address, "ip") == limit - 5
  end

  test "a place given back is free again and the others stay taken" do
    [first | _] = for _ <- 1..5, do: elem(RateLimiter.take(auth_password_account: "a"), 1)

    RateLimiter.give_back(first)

    assert {:ok, _places} = RateLimiter.take(auth_password_account: "a")
    assert {:error, _limit, _retry_after} = RateLimiter.take(auth_password_account: "a")
  end

  test "a counted attempt is dropped once the window of its bucket is over" do
    now = System.system_time(:second)

    entries = [
      {{:auth_password_account, "over"}, [now - 120]},
      {{:auth_password_account, "open"}, [now - 10]},
      {{:auth_account_lockout, "open"}, [now - 120]},
      # The limiter does not know the window of a bucket without a name.
      {{:unnamed, "open"}, [now - 120]}
    ]

    :ets.insert(RateLimiter.__table__(), entries)
    send(RateLimiter, :cleanup)
    :sys.get_state(RateLimiter)

    assert Enum.sort(:ets.tab2list(RateLimiter.__table__())) == Enum.sort(tl(entries))
  end

  test "a node that joins frees no places of attempts made in the same second" do
    now = System.system_time(:second)
    key = {:auth_known_browser, "browser-1"}
    :ets.insert(RateLimiter.__table__(), {key, List.duplicate(now, 7)})

    # Snapshots of a peer that saw the same attempts, three more, and fewer.
    for {attempts, left} <- [{7, 3}, {10, 0}, {2, 0}] do
      GenServer.cast(RateLimiter, {:snapshot_merge, [{key, List.duplicate(now, attempts)}]})
      :sys.get_state(RateLimiter)
      assert RateLimiter.remaining(:auth_known_browser, "browser-1") == left
    end
  end

  test "a place given back at a peer is free here" do
    {:ok, places} = RateLimiter.take(auth_password_account: "a")

    send(RateLimiter, {:peer_give_back, places})
    :sys.get_state(RateLimiter)

    assert RateLimiter.remaining(:auth_password_account, "a") == 5
  end
end
