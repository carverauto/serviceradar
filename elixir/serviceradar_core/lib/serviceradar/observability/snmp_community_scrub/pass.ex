defmodule ServiceRadar.Observability.SnmpCommunityScrub.Pass do
  @moduledoc """
  A pass over the stored rows, one page at a time.

  A page is read, its rows are redacted in memory, and then written. A row whose
  text holds a community is what identifies the copies of that text elsewhere.
  The copies are therefore redacted first, in a sweep over every table that can
  hold one, and then those on the page itself. A sweep is long, so a page with traps
  goes on to the end of their day before it, unless it is full or reading it takes too
  long. While a copy is left, the rows that identify it are left as well and counted
  as unresolved, so that the next pass finds the copy again. Only the last pass
  (`:last?`) redacts them.

  A row that could not be written is counted once, although several sweeps and its own
  page can try to write it. A row that holds a trap is counted on its own page. Any
  other one is counted where it fails first, and the pass remembers a hash of its key.

  `position/1` is what a restarted pass needs. It holds no text: a sweep that was
  interrupted reads its page again, up to the same end, and continues at the same
  place. If other traps are there now, because retention dropped rows, the sweep
  begins again.

  A row whose text is too large for a pattern keeps that text and is counted as
  unchecked. Only the last pass redacts the copies that such a row shows, because
  the traps that identify them have to be left as well until then.
  """

  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Observability.SnmpCommunityScrub.Columns
  alias ServiceRadar.Observability.SnmpCommunityScrub.Page
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  @window_seconds 3_600
  # Copies are few, and a sweep covers a whole table.
  @copies_window_seconds 86_400
  # How long a page with traps goes on to the end of their day.
  @read_ms 300_000
  # How often a page is read again because its rows changed in between.
  @tries 5

  @enforce_keys [:targets, :before, :opts, :target, :cursor, :counts]
  defstruct [
    :targets,
    :before,
    :opts,
    # The target that is read, or `nil` at the end of the pass, and the place in it.
    :target,
    :cursor,
    :counts,
    # The hashes of the rows without a trap that could not be written, and of the rows that could
    # not be read.
    :failed,
    # The sweep of the current page: its target (`nil` when it is over), its place, which page it
    # belongs to and where that ends, and how many copies it had to leave.
    :sweep,
    # The page that was read and not written yet.
    :page,
    # The texts whose copies were swept in this run, and whether none was left.
    swept: %{},
    tries: 0,
    # Into how many parts a window is divided, so that a statement keeps its time limit.
    part: 1
  ]

  @type t :: %__MODULE__{}

  @counts ["changed", "unresolved", "unchecked"]
  @over "end"

  @doc "The position of a pass that has not begun."
  @spec new_position() :: map()
  def new_position do
    Map.merge(Map.new(@counts, &{&1, 0}), %{
      "target" => nil,
      "time" => nil,
      "id" => nil,
      "part" => 1,
      "write_rows" => nil,
      "failed" => [],
      "sweep" => nil
    })
  end

  @doc """
  Continues the pass at `position`. Rows written `before` can come from an earlier
  release; only among those is a row without evidence counted as unchecked. A
  position in a table that is not listed any more, as when the warehouse was
  disabled, says nothing about the others: the pass begins again.
  """
  @spec resume(map(), [Target.t()], NaiveDateTime.t(), keyword()) :: t()
  def resume(position, targets, before, opts) do
    position = if listed?(targets, position["target"]), do: position, else: new_position()

    %__MODULE__{
      targets: targets,
      before: before,
      opts: Keyword.put(opts, :write_rows, position["write_rows"]),
      target: find(targets, position["target"] || hd(targets).name),
      cursor: cursor(position),
      counts: Map.take(position, @counts),
      failed: MapSet.new(position["failed"]),
      part: position["part"],
      sweep: resume_sweep(position["sweep"], targets)
    }
  end

  defp resume_sweep(nil, _targets), do: nil

  defp resume_sweep(sweep, targets) do
    if listed?(targets, sweep["target"]) do
      %{
        target: find(targets, sweep["target"]),
        cursor: cursor(sweep),
        part: sweep["part"],
        page: sweep["page"],
        until: until(sweep["until"]),
        left: sweep["left"]
      }
    end
  end

  @doc "Where the pass is, as the arguments of a job hold it."
  @spec position(t()) :: map()
  def position(pass) do
    pass
    |> place()
    |> Map.merge(pass.counts)
    |> Map.merge(%{
      "failed" => Enum.sort(pass.failed),
      "write_rows" => pass.opts[:write_rows],
      "sweep" => sweep_position(pass.sweep)
    })
  end

  defp sweep_position(nil), do: nil

  defp sweep_position(%{until: until} = sweep) do
    until = if until == :done, do: @over, else: key(until)
    Map.merge(place(sweep), %{"page" => sweep.page, "until" => until, "left" => sweep.left})
  end

  defp place(%{target: target, cursor: cursor, part: part}) do
    Map.merge(key(cursor), %{"target" => if(target, do: target.name, else: @over), "part" => part})
  end

  defp key({time, id}), do: %{"time" => time && NaiveDateTime.to_iso8601(time), "id" => id}

  defp until(@over), do: :done
  defp until(key), do: cursor(key)

  defp cursor(%{"time" => time, "id" => id}), do: {time && NaiveDateTime.from_iso8601!(time), id}

  defp find(targets, name), do: Enum.find(targets, &(&1.name == name))
  defp listed?(targets, name), do: name in [nil, @over] or find(targets, name) != nil

  @doc "Reads a page, sweeps a page of copies, or writes the page that was read."
  @spec step(t()) :: {:ok, t()} | {:error, atom()}
  def step(%{page: nil} = pass) do
    read(pass, %{
      rows: [],
      next: pass.cursor,
      trap_texts: [],
      # The end of a page that is read again.
      until: pass.sweep && pass.sweep.until,
      latest: System.monotonic_time(:millisecond) + @read_ms
    })
  end

  def step(%{page: page} = pass) do
    trap_texts = Enum.reject(page.trap_texts, &is_map_key(pass.swept, &1))

    cond do
      unfinished?(page, pass.opts) -> read(pass, page)
      trap_texts == [] -> write(pass)
      true -> sweep(pass, trap_texts)
    end
  end

  defp read(%{target: target} = pass, %{until: until} = page) do
    filter = {:candidates, pass.before}

    # A resumed sweep must reconstruct its original source page even if its copies timed out.
    opts = if until, do: Keyword.delete(pass.opts, :write_rows), else: pass.opts

    case Page.read(target, filter, page.next, @window_seconds, pass.part, opts) do
      {:ok, rows, next, part} ->
        over? = until != nil and not before?(next, until)
        rows = if over?, do: Enum.reject(rows, &before?(until, {&1.time, &1.id})), else: rows
        rows = page.rows ++ Enum.map(rows, &redact(pass, target, &1))
        trap_texts = rows |> Enum.flat_map(& &1.trap_texts) |> Enum.uniq()
        next = if over?, do: until, else: next

        {:ok,
         %{pass | part: part, page: %{page | rows: rows, next: next, trap_texts: trap_texts}}}

      {:error, {:too_long, skip_next}} ->
        skip_read(pass, page, skip_next)

      {:error, _reason} = error ->
        error
    end
  end

  defp skip_read(pass, %{rows: [_ | _], until: nil} = page, _skip_next) do
    {:ok, %{pass | page: %{page | until: page.next}}}
  end

  defp skip_read(%{target: target} = pass, %{until: until} = page, skip_next) do
    over? = until != nil and not before?(skip_next, until)
    next = if over?, do: until, else: skip_next
    pass = count_failed_read(pass, target, next)

    if page.rows == [] and is_nil(until) do
      {:ok, advance(%{pass | page: nil, sweep: nil, tries: 0}, next)}
    else
      {:ok, %{pass | page: %{page | next: next}}}
    end
  end

  defp unfinished?(%{until: until, next: next}, _opts) when until != nil, do: before?(next, until)

  defp unfinished?(
         %{trap_texts: [_ | _], rows: rows, next: {%NaiveDateTime{} = next, _}} = page,
         opts
       ) do
    not Page.full?(rows, opts) and
      NaiveDateTime.to_date(next) == NaiveDateTime.to_date(hd(rows).time) and
      System.monotonic_time(:millisecond) < page.latest
  end

  defp unfinished?(_page, _opts), do: false

  # Whether a cursor is in front of another one. Without an id it is in front of all rows of its
  # time, and without a time in front of the whole table.
  defp before?(:done, _cursor), do: false
  defp before?(_cursor, :done), do: true
  defp before?({nil, nil}, {%NaiveDateTime{}, _id}), do: true
  defp before?({nil, id}, {nil, other}), do: (id || "") < (other || "")

  defp before?({time, id}, {other_time, other_id}) do
    case NaiveDateTime.compare(time, other_time) do
      :lt -> true
      :eq -> (id || "") < (other_id || "")
      :gt -> false
    end
  end

  defp redact(pass, target, row) do
    {columns, trap_texts, readable?} =
      Columns.redact(target, row.columns, key_templates(pass, row), row[:alert_id])

    Map.merge(row, %{redacted: columns, trap_texts: trap_texts, readable?: readable?})
  end

  # The rows of the page are left out of the sweep: they are written after it.
  defp sweep(pass, trap_texts) do
    page = page_key(pass.page)

    case pass.sweep do
      %{page: ^page, target: nil, left: left} ->
        {:ok, swept(pass, trap_texts, left == 0)}

      %{page: ^page} = sweep ->
        sweep_page(pass, sweep, trap_texts)

      # There was no sweep yet, or it was looking for the texts of another page.
      _none ->
        first = next_copies(pass.targets, nil)

        sweep = %{
          target: first,
          cursor: {nil, nil},
          part: pass.part,
          page: page,
          until: pass.page.next,
          left: 0
        }

        sweep_page(pass, sweep, trap_texts)
    end
  end

  # Tells one page from another without its texts: only by the rows that hold a community.
  defp page_key(page),
    do: :erlang.phash2(for(%{trap_texts: [_ | _]} = row <- page.rows, do: {row.id, row.time}))

  defp sweep_page(pass, %{target: target} = sweep, trap_texts) do
    filter = {:copies, SnmpTrapCopies.copy_words(trap_texts)}
    own = own_keys(pass)

    case Page.read(target, filter, sweep.cursor, @copies_window_seconds, sweep.part, pass.opts) do
      {:ok, rows, next, part} ->
        rows = Enum.reject(rows, &MapSet.member?(own, {target.name, &1.id, &1.time}))
        copies = Enum.map(rows, &sweep_row_copies(pass, target, &1, trap_texts))

        with {:ok, pass, result} <- update(pass, target, copies, sweep) do
          if result.missed != [] and pass.tries < @tries do
            {:ok, %{pass | sweep: sweep, tries: pass.tries + 1}}
          else
            left = result.missed ++ result.refused
            unread = Enum.reject(copies, & &1.readable?)
            sweep = %{sweep | left: sweep.left + length(left) + length(unread), part: part}
            sweep = advance_sweep(sweep, next, pass.targets)
            without_trap = Enum.filter(left, &(redact(pass, target, &1).trap_texts == []))

            pass =
              pass
              |> count_failed(target, without_trap, "unresolved")
              |> count_failed(target, unread, "unchecked")

            {:ok, %{pass | sweep: sweep, tries: 0}}
          end
        end

      {:error, {:too_long, skip_next}} ->
        sweep = advance_sweep(%{sweep | left: sweep.left + 1}, skip_next, pass.targets)
        pass = count_failed_read(pass, target, skip_next)
        {:ok, %{pass | sweep: sweep, tries: 0}}

      {:error, _reason} = error ->
        error
    end
  end

  defp sweep_row_copies(pass, target, row, trap_texts) do
    redacted = redact_copies(pass, target, row, row.columns, trap_texts)
    unresolved = unresolved_trap_texts(pass)

    if redacted.redacted != row.columns and unresolved != [] do
      redact_copies(pass, target, row, row.columns, Enum.uniq(trap_texts ++ unresolved))
    else
      redacted
    end
  end

  defp unresolved_trap_texts(pass) do
    for {trap_text, false} <- pass.swept, do: trap_text
  end

  defp own_keys(%{target: target, page: page}),
    do: MapSet.new(page.rows, &{target.name, &1.id, &1.time})

  defp advance_sweep(sweep, :done, targets),
    do: %{sweep | target: next_copies(targets, sweep.target), cursor: {nil, nil}, part: 1}

  defp advance_sweep(sweep, next, _targets), do: %{sweep | cursor: next}

  defp next_copies(targets, current),
    do: targets |> Enum.filter(& &1.copies?) |> next_target(current)

  # The rows that identify a copy come last. When the job stops in between, or another row is
  # left, they still tell what the copies on the page are.
  defp write(%{target: target, page: page} = pass) do
    {traps, others} =
      page.rows
      |> Enum.map(&own_copies(pass, &1, page.trap_texts))
      |> Enum.split_with(&(&1.trap_texts != []))

    with {:ok, pass, others_left} <- write_rows(pass, others),
         left? = others_left != [] or Enum.any?(others ++ traps, & &1[:copies_left?]),
         pass = if(left?, do: swept(pass, page.trap_texts, false), else: pass),
         {held, traps} = Enum.split_with(traps, &held?(pass, &1)),
         {:ok, pass, traps_left} <- write_rows(pass, traps) do
      {read, unread} = Enum.split_with(others ++ traps, & &1.readable?)

      # A sweep can come to a row again that it cannot read, so the pass remembers that one.
      {too_large, unchecked} =
        read
        |> Enum.filter(&unchecked?(pass, target, &1))
        |> Enum.split_with(&Columns.too_large?(target, &1.redacted))

      pass =
        pass
        |> count_failed(target, others_left, "unresolved")
        |> count("unresolved", length(held) + length(traps_left))
        |> count("unchecked", length(unchecked))
        |> count_failed(target, too_large ++ unread, "unchecked")

      {:ok, advance(%{pass | page: nil, sweep: nil, tries: 0}, page.next)}
    end
  end

  # Returns the rows that are left, or only the pass when its page has to be read again.
  defp write_rows(pass, rows) do
    with {:ok, pass, result} <- update(pass, pass.target, rows, nil) do
      if result.missed != [] and pass.tries < @tries,
        do: {:ok, %{pass | page: nil, tries: pass.tries + 1}},
        else: {:ok, pass, result.missed ++ result.refused}
    end
  end

  defp swept(pass, trap_texts, clean?),
    do: %{pass | swept: Map.merge(pass.swept, Map.new(trap_texts, &{&1, clean?}))}

  defp unchecked?(pass, target, row) do
    earlier_release?(pass, row) and
      not Columns.checked?(
        target,
        row.redacted,
        row.origin,
        Keyword.get(pass.opts, :group_names, [])
      )
  end

  # A copy of its text is left, and nothing else tells what that copy is.
  defp held?(pass, row), do: not last?(pass) and Enum.any?(row.trap_texts, &(not pass.swept[&1]))

  # An accepted alert input has no such time and is gone once it is evaluated.
  defp earlier_release?(_pass, %{created: nil}), do: false

  defp earlier_release?(pass, %{created: created}),
    do: NaiveDateTime.before?(created, pass.before)

  defp own_copies(%{target: %{copies?: true} = target} = pass, row, trap_texts) do
    case Enum.uniq(trap_texts ++ unresolved_trap_texts(pass)) do
      [] -> row
      all -> redact_copies(pass, target, row, row.redacted, all)
    end
  end

  defp own_copies(_pass, row, _trap_texts), do: row

  # In a row that could not be read, a copy can be left. The next pass finds the row only while
  # the copies in it that were found are there as well.
  defp redact_copies(pass, target, row, columns, trap_texts) do
    {redacted, copies?} =
      Columns.redact_copies(target, columns, trap_texts, key_templates(pass, row), row[:alert_id])

    Map.merge(row, %{
      redacted: if(copies? or last?(pass), do: redacted, else: columns),
      readable?: copies? and Map.get(row, :readable?, true),
      copies_left?: not copies?
    })
  end

  defp last?(pass), do: Keyword.get(pass.opts, :last?, false)

  # Without a route, a key has the form that needs no template.
  defp key_templates(pass, row),
    do: pass.opts |> Keyword.get(:key_templates, %{}) |> Map.get(row[:route], [nil])

  defp advance(pass, :done),
    do: %{pass | target: next_target(pass.targets, pass.target), cursor: {nil, nil}, part: 1}

  defp advance(pass, next), do: %{pass | cursor: next}

  defp next_target(targets, nil), do: List.first(targets)

  defp next_target(targets, current) do
    targets |> Enum.drop_while(&(&1.name != current.name)) |> Enum.at(1)
  end

  defp update(pass, target, rows, sweep) do
    case Page.write(target, rows, pass.opts) do
      {:ok, result, opts} ->
        {:ok, count(%{pass | opts: opts}, "changed", result.written), result}

      {:retry, written, opts} ->
        pass = count(%{pass | opts: opts, sweep: sweep, tries: 0}, "changed", written)
        # A smaller source page leaves former neighbours outside it. Sweep those copies too.
        if sweep,
          do: {:ok, pass},
          else: {:ok, %{pass | page: nil, swept: Map.drop(pass.swept, pass.page.trap_texts)}}

      {:error, _reason} = error ->
        error
    end
  end

  defp count(pass, name, more), do: update_in(pass.counts[name], &(&1 + more))

  defp count_failed(pass, target, rows, name) do
    failed = MapSet.union(pass.failed, MapSet.new(rows, &row_hash(target, &1, name)))
    more = MapSet.size(failed) - MapSet.size(pass.failed)
    count(%{pass | failed: failed}, name, more)
  end

  defp count_failed_read(pass, target, scope) do
    hash = :erlang.phash2({"unchecked", target.name, scope}, 4_294_967_296)
    failed = MapSet.put(pass.failed, hash)
    more = MapSet.size(failed) - MapSet.size(pass.failed)
    count(%{pass | failed: failed}, "unchecked", more)
  end

  defp row_hash(target, row, name),
    do: :erlang.phash2({name, target.name, row.id, row.time}, 4_294_967_296)
end
