defmodule ServiceRadar.Observability.SnmpCommunityScrub.PassTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.SnmpCommunityScrub.Pass
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target
  alias ServiceRadar.Observability.SnmpCommunityScrub.Warehouse

  # Every value below is invented.
  @community "example-value"
  @text "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "
  @day ~N[2026-03-01 00:00:00]
  @before ~N[2026-03-10 00:00:00]

  defmodule Store do
    @moduledoc """
    Rows in memory. A statement over more than `:most` rows reaches its time limit, and
    `:fail` tells for the id of a row what happens instead of its write.
    """

    def next_time(_target, from, opts) do
      {:ok,
       opts
       |> rows()
       |> Enum.map(& &1.time)
       |> Enum.find(&(from == nil or NaiveDateTime.compare(&1, from) != :lt))}
    end

    def page(_target, filter, {time, id}, until, limit, opts) do
      found =
        Enum.filter(
          rows(opts),
          &(key(&1.time, &1.id) > key(time, id || "") and NaiveDateTime.before?(&1.time, until))
        )

      timeout? = Keyword.get(opts, :page_timeout, fn _filter, _time, _until -> false end)

      cond do
        timeout?.(filter, time, until) -> {:error, :too_long}
        length(found) > Keyword.get(opts, :most, 1_000) -> {:error, :too_long}
        true -> {:ok, Enum.take(found, limit)}
      end
    end

    def update(target, changes, opts) do
      if opts[:warehouse_query],
        do: Warehouse.update(target, changes, opts),
        else: write_rows(changes, opts)
    end

    defp write_rows(changes, opts) do
      none = %{written: 0, missed: [], refused: []}

      # Row by row, as in CNPG: what was written before an outage stays written.
      Enum.reduce_while(changes, {:ok, none}, fn {row, columns}, {:ok, result} ->
        case Keyword.get(opts, :fail, fn _id -> nil end).(row.id) do
          :unavailable ->
            {:halt, {:error, :unavailable}}

          nil ->
            Agent.update(opts[:rows], &put_in(&1[row.id].columns, columns))
            {:cont, {:ok, %{result | written: result.written + 1}}}

          outcome ->
            {:cont, {:ok, Map.update!(result, outcome, &[row | &1])}}
        end
      end)
    end

    def rows(opts) do
      opts[:rows] |> Agent.get(&Map.values/1) |> Enum.sort_by(&key(&1.time, &1.id))
    end

    defp key(time, id), do: {NaiveDateTime.to_iso8601(time), id}
  end

  test "a sweep of the first page continues when reading that page again takes too long" do
    # The first hour is busy and the rest of the day is quiet, so the sweep begins with large
    # statements, and the first hour is too much for one of them.
    busy = for second <- 2..100, do: row(second, "plain", nil)
    quiet = for hour <- 1..23, do: row(hour * 3_600, "plain", nil)
    rows = [row(1, @text <> @community, trap()) | busy ++ quiet]
    opts = [rows: store!(rows), most: 50]

    stopped =
      Pass.new_position()
      |> Pass.resume(targets(), @before, opts)
      |> Stream.iterate(&step/1)
      |> Enum.find(& &1.sweep)

    position = stopped |> Pass.position() |> Jason.encode!() |> Jason.decode!()
    assert %{"target" => "stand-in.logs", "time" => nil, "id" => nil, "part" => 1} = position

    assert {:ended, counts} = run(opts, position)
    assert counts == %{"changed" => 1, "unresolved" => 0, "unchecked" => 0}
    assert [%{columns: %{"body" => @text <> "[REDACTED]"}} | _plain] = Store.rows(opts)
  end

  # The text of the bundled trap rule, and one of a custom rule.
  for text <- [@text <> @community, "unit 7 sent #{@community} today"] do
    @trap_text text
    @clean String.replace(text, @community, "[REDACTED]")

    test "a page whose write stops leaves no copy behind: #{@clean}" do
      # The store goes away at either row, or the copy changes after it was read.
      for {id, outcome} <- [{1, :unavailable}, {2, :unavailable}, {2, :missed}] do
        opts = [rows: store!([row(1, @trap_text, trap()), row(2, @trap_text, nil)])]
        once = :counters.new(1, [])

        fail = fn row ->
          if row == id(id) and :counters.get(once, 1) == 0 do
            :counters.add(once, 1, 1)
            outcome
          end
        end

        with {:stopped, position} <- run([fail: fail] ++ opts) do
          assert {:ended, _counts} = run(opts, position)
        end

        assert :counters.get(once, 1) == 1
        assert bodies(opts) == [@clean, @clean]
      end
    end

    test "a copy that cannot be written keeps the trap that explains it: #{@clean}" do
      for outcome <- [:missed, :refused] do
        opts = [rows: store!([row(1, @trap_text, trap()), row(2, @trap_text, nil)])]
        left = [fail: &if(&1 == id(2), do: outcome)] ++ opts

        for _pass <- 1..2 do
          assert {:ended, %{"changed" => 0, "unresolved" => 2}} = run(left)
          assert bodies(opts) == [@trap_text, @trap_text]
        end

        assert {:ended, %{"changed" => 1, "unresolved" => 1}} = run([last?: true] ++ left)
        assert bodies(opts) == [@clean, @trap_text]
      end
    end
  end

  test "counts a copy that cannot be written once, however many traps it repeats" do
    traps = for {day, community} <- [{0, @community}, {1, "example-two"}], do: {day, community}
    text = Enum.map_join(traps, "\n", fn {_day, community} -> @text <> community end)

    rows =
      for {day, community} <- traps,
          do: row(day * 86_400 + 1, @text <> community, trap(community))

    copy = row(3 * 86_400, text, nil)
    # Each trap is on a page of its own, so there is a sweep for each.
    opts = [rows: store!([copy | rows]), page_rows: 1, fail: &if(&1 == copy.id, do: :refused)]

    # The copy, and the two traps that explain it.
    assert {:ended, %{"changed" => 0, "unresolved" => 3}} = run(opts)

    # A run that ends after each step counts the same.
    counts =
      Pass.new_position()
      |> Stream.iterate(fn position ->
        case Pass.resume(position, targets(), @before, opts) do
          %{target: nil} ->
            position

          pass ->
            pass |> step_until_saved() |> Pass.position() |> Jason.encode!() |> Jason.decode!()
        end
      end)
      |> Enum.find(&(&1["target"] == "end"))

    assert counts["unresolved"] == 3
  end

  test "counts a row once, also when some of its values are still used" do
    used = %Target{
      name: "stand-in.actions",
      store: Store,
      table: "actions",
      time: "time",
      created: "time",
      columns: [{"message", :text}, {"input", :jsonb}],
      used: ["input"],
      copies?: true
    }

    # Nothing tells any more what the text behind the trap's words is.
    unknown = @text <> "example text"
    input = %{"note" => unknown, "token" => "password=example-token"}

    action = %{
      row(1, nil, nil)
      | columns: %{"message" => unknown, "input" => Jason.encode!(input)}
    }

    count = fn opts ->
      Pass.new_position() |> Pass.resume([used], @before, opts) |> run_steps()
    end

    assert {:ended, counts} = count.(rows: store!([action]))
    assert counts == %{"changed" => 0, "unresolved" => 0, "unchecked" => 1}

    # A value that is still used keeps every other credential.
    refused = @text <> "community name: example-refused"
    input = %{input | "note" => refused}
    message = refused <> " password=example-token"
    action = %{action | columns: %{"message" => message, "input" => Jason.encode!(input)}}
    opts = [rows: store!([action])]

    assert {:ended, %{"changed" => 0, "unresolved" => 1}} =
             count.([fail: fn _ -> :refused end] ++ opts)

    assert {:ended, %{"changed" => 1, "unresolved" => 0}} = count.(opts)
    assert [%{columns: %{"message" => message, "input" => input}}] = Store.rows(opts)
    refute message =~ "example-"

    assert Jason.decode!(input) == %{
             "note" => @text <> "community name: [REDACTED]",
             "token" => "password=example-token"
           }
  end

  test "keeps the trap that explains a copy while the row of the copy cannot be read" do
    text = "unit 7 sent #{@community} today"
    # Longer than what a pattern can read of such names.
    note = "password " <> String.duplicate("a_", 1_000_000) <> "="

    # The copy is on the page of the trap, or on the next one.
    for page_rows <- [2, 1] do
      rows = [row(1, text, trap()), row(2, text, note)]
      opts = [rows: store!(rows), page_rows: page_rows]

      for _pass <- 1..2 do
        assert {:ended, counts} = run(opts)
        assert counts == %{"changed" => 0, "unresolved" => 1, "unchecked" => 1}
        assert bodies(opts) == [text, text]
      end

      # No later pass could redact the copy, so this one does it without the rest of the row.
      assert {:ended, counts} = run([last?: true] ++ opts)
      assert counts == %{"changed" => 2, "unresolved" => 0, "unchecked" => 1}
      assert bodies(opts) == List.duplicate("unit 7 sent [REDACTED] today", 2)
      assert List.last(Store.rows(opts)).columns["attributes"] == note
    end
  end

  test "counts a row once that its page does not explain and a sweep cannot read" do
    # The copy is read before the trap that explains it.
    note = "password " <> String.duplicate("a_", 1_000_000) <> "="
    rows = [row(1, @text <> @community, note), row(2, @text <> @community, trap())]

    assert {:ended, counts} = run(rows: store!(rows), page_rows: 1)
    assert counts == %{"changed" => 0, "unresolved" => 1, "unchecked" => 1}
  end

  test "leaves no part of a community that begins with the community of another trap" do
    for text <- [&"SNMP trap 1.3.6.1.4.1.99999.0.1: #{&1}", &"unit sent #{&1}"],
        communities <- [["blue", "blue team"], ["blue team", "blue"]] do
      traps =
        for {community, second} <- Enum.with_index(communities),
            do: row(second, text.(community), trap(community))

      copies =
        for {community, second} <- Enum.with_index(communities, 5),
            do: row(second, "Fired: " <> text.(community), "{}")

      # Each trap is on a page of its own, so there is a sweep for each.
      opts = [rows: store!(traps ++ copies), page_rows: 1]
      assert {:ended, %{"unresolved" => 0, "unchecked" => 0}} = run(opts)

      assert bodies(opts) ==
               List.duplicate(text.("[REDACTED]"), 2) ++
                 List.duplicate("Fired: " <> text.("[REDACTED]"), 2)
    end
  end

  test "redacts a copy stored inside another trap's attributes when traps are on separate pages" do
    first = row(1, @text <> "blue", trap("blue"))

    second_attrs =
      Jason.encode!(%{
        "snmp" => %{"community" => "blue team", "varbinds" => []},
        "note" => @text <> "blue"
      })

    second = row(86_401, @text <> "blue team", second_attrs)
    opts = [rows: store!([first, second]), page_rows: 1]

    assert {:ended, %{"unresolved" => 0, "unchecked" => 0}} = run(opts)
    assert bodies(opts) == [@text <> "[REDACTED]", @text <> "[REDACTED]"]
    assert [_, cleaned_second] = Store.rows(opts)
    assert Jason.decode!(cleaned_second.columns["attributes"])["note"] == @text <> "[REDACTED]"
  end

  test "a timed-out warehouse page checkpoints a smaller retry before sending another write" do
    rows = for n <- 1..8, do: row(n, "SNMP community: example-test", nil)
    opts = [rows: store!(rows), page_rows: 8, warehouse_query: &write_timeout/1]
    read = Pass.new_position() |> Pass.resume(targets(), @before, opts) |> step()
    position = read |> step() |> Pass.position() |> Jason.encode!() |> Jason.decode!()

    assert_received :attempt
    refute_received :attempt
    assert %{"time" => nil, "id" => nil, "unresolved" => 0} = position
    retry = position |> Pass.resume(targets(), @before, opts) |> step()
    assert length(retry.page.rows) in 1..7
    assert hd(retry.page.rows).id == id(1)

    assert {:ended, %{"changed" => 0, "unresolved" => 8}} = run_steps(retry)
    assert {:ended, %{"changed" => 8}} = run(Keyword.delete(opts, :warehouse_query))
    assert bodies(opts) == List.duplicate("SNMP community: [REDACTED]", 8)
  end

  test "a sweep retries the same copies after a write timeout without losing the source" do
    text = "unit 7 sent #{@community} today"
    copies = for n <- 1..4, do: row(n, text, nil)
    opts = [rows: store!(copies ++ [row(86_401, text, trap())]), page_rows: 4]
    slow = [warehouse_query: &write_timeout/1] ++ opts

    source =
      Pass.new_position()
      |> Pass.resume(targets(), @before, slow)
      |> Stream.iterate(&step/1)
      |> Enum.find(&match?(%{page: %{next: :done, trap_texts: [_ | _]}}, &1))

    position = source |> step() |> Pass.position() |> Jason.encode!() |> Jason.decode!()
    assert_received :attempt
    refute_received :attempt
    assert %{"sweep" => %{"time" => nil, "id" => nil, "left" => 0}} = position
    assert {:ended, %{"changed" => 0, "unresolved" => 5}} = run(slow, position)
    assert bodies(opts) == List.duplicate(text, 5)

    assert {:ended, %{"changed" => 5, "unresolved" => 0}} = run(opts, position)
    assert bodies(opts) == List.duplicate("unit 7 sent [REDACTED] today", 5)
  end

  defp write_timeout(_sql) do
    send(self(), :attempt)
    {:error, :too_long}
  end

  test "advances past a persistent minimum-size read timeout and reports incomplete coverage" do
    blocked_time = NaiveDateTime.add(@day, 10)
    rows = [row(10, @text <> @community, trap()), row(20, "SNMP community: later-value", nil)]

    timeout? = fn _filter, time, _until ->
      NaiveDateTime.compare(time, blocked_time) == :eq
    end

    opts = [rows: store!(rows), page_timeout: timeout?]
    assert {:ended, counts} = run(opts)
    assert counts["unchecked"] == 1
    assert counts["changed"] == 1
    assert bodies(opts) == [@text <> @community, "SNMP community: [REDACTED]"]
  end

  test "retains the source trap when a sweep read hits a persistent minimum-size timeout" do
    copy_time = NaiveDateTime.add(@day, 10)
    custom = "unit 7 sent #{@community} today"
    rows = [row(10, custom, nil), row(20, custom, trap())]

    timeout? = fn filter, time, _until ->
      match?({:copies, _}, filter) and NaiveDateTime.compare(time, copy_time) == :eq
    end

    opts = [rows: store!(rows), page_rows: 1, page_timeout: timeout?]
    assert {:ended, %{"changed" => 0, "unresolved" => 1, "unchecked" => 1}} = run(opts)
    assert bodies(opts) == [custom, custom]

    assert {:ended, %{"changed" => 1, "unresolved" => 0, "unchecked" => 1}} =
             run([last?: true] ++ opts)

    assert bodies(opts) == [custom, "unit 7 sent [REDACTED] today"]
  end

  test "verifies pending-input targets without a created timestamp and reports remaining copies" do
    pending_target = %Target{
      name: "stand-in.alert_evaluation_work",
      store: Store,
      table: "alert_evaluation_work",
      time: "time",
      columns: [{"payload", :jsonb}],
      created: nil,
      copies?: true
    }

    truncated =
      Jason.encode!(%{
        "body" => ~s({"event":"trap","snmp":{"community":"example-community"},"password":"p")
      })

    malformed =
      Jason.encode!(%{
        "body" => ~s({"event":"trap","snmp":{"community":"example-pending"},})
      })

    serialized = fn body -> Jason.encode!(%{"body" => body}) end
    masked = ~s("community":"[REDACTED]","varbinds":[])
    trap = ~s("event":"trap","snmp":{#{masked}})
    custom = "unit 7 sent example-pending today"

    copy_only = Jason.encode!(%{"message" => @text <> @community, "unmapped" => %{}})

    clean =
      Jason.encode!(%{
        "message" => @text <> "[REDACTED]",
        "unmapped" => %{}
      })

    for {payload, expected_unchecked} <- [
          {truncated, 1},
          {malformed, 1},
          {serialized.(~s({#{trap},"message":"#{custom}",})), 1},
          {serialized.(~s({#{trap},"body":"#{custom}",})), 1},
          {serialized.(~s({"event":"trap","snmp":{#{masked},"detail":"#{custom}"},})), 1},
          {serialized.(~s({#{trap},"message":"interface down"})), 0},
          {serialized.(~s({#{trap},"message":"unit 7 sent [REDACTED] today"})), 0},
          {serialized.(~s({"bgp":{"community":"example-route"},"message":"route update",})), 0},
          {copy_only, 1},
          {clean, 0}
        ] do
      pending_row = %{
        id: id(1),
        time: NaiveDateTime.add(@day, 1),
        created: nil,
        origin: nil,
        columns: %{"payload" => payload}
      }

      opts = [rows: store!([pending_row])]

      assert {:ended, counts} =
               Pass.new_position()
               |> Pass.resume([pending_target], @before, opts)
               |> run_steps()

      assert counts == %{"changed" => 0, "unresolved" => 0, "unchecked" => expected_unchecked}
      assert [%{columns: %{"payload" => ^payload}}] = Store.rows(opts)
    end
  end

  # What is only read is lost with the run.
  defp step_until_saved(pass) do
    next = step(pass)

    if next.page == nil or next.sweep != pass.sweep,
      do: next,
      else: step_until_saved(next)
  end

  defp run(opts, position \\ Pass.new_position()),
    do: position |> Pass.resume(targets(), @before, opts) |> run_steps()

  defp run_steps(%{target: nil} = pass), do: {:ended, pass.counts}

  defp run_steps(pass) do
    case Pass.step(pass) do
      {:ok, next} -> run_steps(next)
      {:error, :unavailable} -> {:stopped, Pass.position(pass)}
    end
  end

  defp step(pass) do
    assert {:ok, next} = Pass.step(pass)
    next
  end

  defp store!(rows) do
    start_supervised!({Agent, fn -> Map.new(rows, &{&1.id, &1}) end}, id: make_ref())
  end

  defp bodies(opts), do: for(row <- Store.rows(opts), do: row.columns["body"])

  defp targets do
    [
      %Target{
        name: "stand-in.logs",
        store: Store,
        table: "logs",
        time: "timestamp",
        columns: [{"body", :text}, {"attributes", :json_text}],
        created: "timestamp",
        copies?: true
      }
    ]
  end

  defp trap(community \\ @community),
    do: Jason.encode!(%{"snmp" => %{"community" => community, "varbinds" => []}})

  defp id(second), do: String.pad_leading("#{second}", 6, "0")

  defp row(second, body, attributes) do
    %{
      id: id(second),
      time: NaiveDateTime.add(@day, second),
      created: NaiveDateTime.add(@day, second),
      origin: "syslog",
      columns: %{"body" => body, "attributes" => attributes}
    }
  end
end
