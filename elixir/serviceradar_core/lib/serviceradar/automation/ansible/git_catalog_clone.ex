defmodule ServiceRadar.Automation.Ansible.GitCatalogClone do
  @moduledoc """
  The local clone of a playbook repository: brings it to the configured ref and lists
  what git tracks in it. `GitCatalogSyncWorker` reads the files.

  Every git call returns its standard error with its output, so a failed call reports
  git's own message and nothing from git reaches the standard error of the core
  process. Core images have no shell that could keep the two streams apart.

  A `runner` is a function `(command, args, opts) -> {output, exit_code}` with the
  contract of `System.cmd/3`.
  """

  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Automation.Ansible.Validations.GitSource

  @type runner :: (String.t(), [String.t()], keyword() -> {String.t(), non_neg_integer()})

  @git_link_mode "120000"
  @max_reason_length 200
  @max_symlinks 40

  # Git prints at most 4095 bytes of a message and its newline. A line close to that can
  # have lost its end, and spaces at the cut are already trimmed.
  @cut_line_bytes 4000
  @ls_files_record ~r/\A([0-7]{6}) [0-9a-f]{40}(?:[0-9a-f]{24})? [0-3]\t(.+)\z/s
  @ls_remote_record ~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\t(\S+)\z/

  # Git prints notices, such as an HTTPS redirect, and trace lines before a listing.
  # No listing record can begin like one of these lines.
  @leading_notices ~r/\A(?:(?:(?:warning|hint|remote): |\d\d:\d\d:\d\d\.\d{6} )[^\n]*\n)+/

  # GitSource accepts only HTTPS addresses, so git is held to the same protocol. The
  # notices above are recognized by their untranslated text.
  @git_env [
    {"GIT_ALLOW_PROTOCOL", "https"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"LANGUAGE", "en"}
  ]

  # From where an address can begin to the end of the text: an opening quote, which is
  # kept, or else the first word that holds a scheme or an @, or that ends the text.
  @address_onward ~r/(?:(?<![A-Za-z0-9])(['"])|(?<![^ \t])[^ \t]*?(?::\/\/|@|\z)).*/s

  @printed_host ~r/(?:<credentials>@|:\/\/)([^\/:?# \t\n'"]+)/

  # The host a transfer error names, with its port.
  @tried_host ~r/
    (?:resolve[ ]host:[ ]|target[ ][a-z0-9 ]{1,20}[ ]')\K[^ \t\n'",;]+ |
    connect(?:ion)?[ ]to[ ]\K[^ \t\n:]+(?:(?:[ ]via[ ][^ \t\n]+)?[ ]port[ ]|:)\d+
  /x

  @doc """
  Clones the repository into `repo_dir`, or fetches and resets the clone already there.
  """
  @spec update(PlaybookRepository.t(), Path.t(), runner()) :: :ok | {:error, term()}
  def update(%PlaybookRepository{git_url: url, git_ref: ref}, repo_dir, runner) do
    clone = %{runner: runner, dir: repo_dir, url: url}

    with :ok <- check_source(:git_url, url),
         :ok <- check_source(:git_ref, ref) do
      if File.dir?(Path.join(repo_dir, ".git")),
        do: fetch(clone, ref),
        else: create(clone, ref)
    end
  end

  @doc """
  Lists the paths git tracks in the clone, each as a `:link` or a `:file`. A path is
  the exact bytes git stores, which need not be valid UTF-8.
  """
  @spec tracked_paths(Path.t(), runner()) ::
          {:ok, [{:link | :file, binary()}]} | {:error, term()}
  def tracked_paths(repo_dir, runner) do
    # With core.symlinks=false a tracked link is a regular file on disk, so git
    # reports which paths are links.
    clone = %{runner: runner, dir: repo_dir, url: nil}

    with {:ok, output} <- git(clone, ["ls-files", "--stage", "-z"], repo_dir),
         {:ok, entries} <- parse_records(output, <<0>>, @ls_files_record, "ls-files") do
      {:ok, for([mode, path] <- entries, do: {path_type(mode), path})}
    end
  end

  @doc """
  The text recorded for a reason returned by this module.
  """
  @spec reason_text(term()) :: String.t()
  def reason_text({:git_failed, _code, reason}), do: reason
  def reason_text({:invalid_git_source, field, message}), do: "#{field} #{message}"

  def reason_text({:cache_directory, reason}),
    do: "the playbook cache directory could not be created: #{:file.format_error(reason)}"

  def reason_text({:git_output, command}),
    do: "git #{command} printed a record that is not in its documented format"

  def reason_text(other), do: other |> inspect() |> String.slice(0, @max_reason_length)

  defp path_type(@git_link_mode), do: :link
  defp path_type(_mode), do: :file

  # Rows stored before the resource checked these values can still hold others.
  defp check_source(field, value) do
    with {:error, message} <- GitSource.check(field, value),
         do: {:error, {:invalid_git_source, field, message}}
  end

  defp fetch(%{url: url, dir: dir} = clone, ref) do
    set_url = ["remote", "set-url", "--end-of-options", "origin", url]

    with {:ok, _} <- git(clone, set_url, dir),
         {:ok, full_ref} <- resolve_ref(clone, ref, "origin", dir),
         fetch = ["fetch", "--depth", "50", "--prune", "--end-of-options", "origin", full_ref],
         {:ok, _} <- git(clone, fetch, dir),
         {:ok, _} <- git(clone, ["reset", "--hard", "FETCH_HEAD"], dir) do
      :ok
    end
  end

  defp create(%{url: url, dir: dir} = clone, ref) do
    create = ["clone", "--depth", "50", "--branch", ref, "--", url, dir]

    with :ok <- create_cache_dir(Path.dirname(dir)),
         {:ok, _full_ref} <- resolve_ref(clone, ref, url, nil),
         {:ok, _} <- git(clone, create, nil) do
      :ok
    end
  end

  defp create_cache_dir(dir) do
    with {:error, reason} <- File.mkdir_p(dir), do: {:error, {:cache_directory, reason}}
  end

  # fetch reads its argument as a refspec, so it gets the full name. Branches come
  # before tags, the order `git clone --branch` uses. A clone checks the ref the same
  # way first, so a missing ref is reported by field on every path.
  defp resolve_ref(clone, ref, remote, cd) do
    candidates = ["refs/heads/" <> ref, "refs/tags/" <> ref]
    ls_remote = ["ls-remote", "--end-of-options", remote | candidates]

    with {:ok, output} <- git(clone, ls_remote, cd),
         {:ok, advertised} <- parse_records(output, "\n", @ls_remote_record, "ls-remote") do
      case Enum.find(candidates, &([&1] in advertised)) do
        nil -> {:error, {:invalid_git_source, :git_ref, "does not name a branch or tag"}}
        full_ref -> {:ok, full_ref}
      end
    end
  end

  # After the notices, every record must have the documented shape and end with its
  # separator; one that does not fails the sync. Empty output lists nothing.
  defp parse_records(output, separator, pattern, command) do
    listing = String.replace(output, @leading_notices, "")

    cond do
      listing == "" ->
        {:ok, []}

      String.ends_with?(listing, separator) ->
        listing |> String.split(separator) |> Enum.drop(-1) |> match_records(pattern, command)

      true ->
        {:error, {:git_output, command}}
    end
  end

  defp match_records(records, pattern, command) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, acc} ->
      case Regex.run(pattern, record, capture: :all_but_first) do
        nil -> {:halt, {:error, {:git_output, command}}}
        captures -> {:cont, {:ok, [captures | acc]}}
      end
    end)
  end

  defp git(clone, args, cd) do
    cmd_opts = [env: @git_env, stderr_to_stdout: true]
    cmd_opts = if cd, do: [{:cd, cd} | cmd_opts], else: cmd_opts

    # Links in the repository are checked out as plain files holding the link text.
    case clone.runner.("git", ["-c", "core.symlinks=false" | args], cmd_opts) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {:git_failed, code, failure_reason(args, code, output, clone)}}
    end
  rescue
    err in ErlangError -> {:error, {:git_unavailable, Exception.message(err)}}
  end

  # A call that failed without a message still reports which call it was.
  defp failure_reason([subcommand | _], code, output, clone) do
    case output |> String.replace_invalid() |> diagnostic() do
      "" ->
        "git #{subcommand} exited with status #{code}"

      message ->
        message
        |> name_repository(clone.url)
        |> name_cache(clone.dir)
        |> redact()
        |> hide_tried_hosts(clone.url)
        |> keep_end()
    end
  end

  # The repository row shows its address, so a long one cannot crowd out the cause.
  defp name_repository(message, nil), do: message

  defp name_repository(message, url) do
    stem = url |> String.trim_trailing("/") |> String.replace_suffix(".git", "")
    String.replace(message, ~r/#{Regex.escape(stem)}(?:\.git)?\/?(?![^\s'"])/, "<repository>")
  end

  # Git prints the clone's path as it was given or with its symbolic links resolved, and
  # names the cache directory alone when that is a mount point.
  defp name_cache(message, repo_dir) do
    {base, name} = {Path.dirname(repo_dir), Path.basename(repo_dir)}

    # The longest comes first, because one of these can be the beginning of another.
    bases =
      [base, Path.expand(base), real_path(base)]
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.map_join("|", &Regex.escape/1)

    path = ~r/(?<![^\s'"(=])(?:#{bases})(?:\/#{Regex.escape(name)})?/
    String.replace(message, path, "<cache>")
  end

  defp real_path(path), do: path |> Path.expand() |> Path.split() |> real_path("/", @max_symlinks)

  defp real_path([], resolved, _links), do: resolved

  defp real_path([part | rest], resolved, links) do
    path = Path.join(resolved, part)

    case File.read_link(path) do
      {:ok, target} when links > 0 ->
        parts = target |> Path.expand(resolved) |> Path.split()
        real_path(parts ++ rest, "/", links - 1)

      _not_a_link ->
        real_path(rest, path, links)
    end
  end

  # A line of git's ends with its cause, so a long message loses its beginning. When that
  # message has several lines, the first ones are shortened or dropped.
  defp keep_end(message) do
    if String.length(message) > @max_reason_length,
      do: "..." <> String.slice(message, -(@max_reason_length - 3)..-1//1),
      else: message
  end

  # The reason is every fatal: and error: line in git's order, or else its last line.
  # Trace and progress lines surround them, and an interrupted transfer prints its cause
  # first, with an unprefixed line before the errors that follow from it.
  defp diagnostic(output) do
    lines =
      output
      |> String.split(["\r\n", "\n", "\r"])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case Enum.filter(lines, &failure_line?/1) do
      [] -> List.last(lines, "")
      failures -> Enum.join(failures, "\n")
    end
  end

  defp failure_line?(line),
    do: String.starts_with?(line, "fatal: ") or String.starts_with?(line, "error: ")

  # An accepted address carries no credentials, but git can print one it was redirected
  # or rewritten to, and a proxy value it refuses. A refused value need not hold an @, so
  # it is replaced whole.
  defp redact(message) do
    # Only a quote before the cause ends a proxy value. If Git truncated the
    # message, redact through the end of the line even if the value contains quotes.
    message
    |> String.replace(
      ~r/((?:Invalid proxy URL|Unsupported proxy syntax in) )'(?:.*'(?=: )|.*)/,
      "\\1'<proxy>'"
    )
    |> String.replace(~r/(credential url cannot be parsed: ).+/, "\\1<credentials>")
    |> String.split("\n")
    |> Enum.map_join("\n", &hide_userinfo/1)
  end

  # A user name or password can hold any character that also ends an address, so nothing
  # inside one shows where it stops. A host cannot hold an @: whatever stands between the
  # first place on the line where an address can begin and the last @ is replaced. That
  # also shortens a mail address or a file name with an @.
  defp hide_userinfo(line) do
    case :binary.matches(line, "@") do
      _marks when byte_size(line) >= @cut_line_bytes ->
        # The @ that ends the credentials can be in the part git left out, so nothing after
        # the start of an address is kept, nor anything past git's own limit.
        if String.contains?(line, ["://", "@"]),
          do: line |> binary_part(0, @cut_line_bytes) |> replace_address(),
          else: line

      [] ->
        line

      marks ->
        {at, 1} = List.last(marks)
        replace_address(binary_part(line, 0, at)) <> binary_part(line, at, byte_size(line) - at)
    end
  end

  defp replace_address(text),
    do: String.replace(text, @address_onward, "\\1<credentials>", global: false)

  # Git and its transfer library disagree on where credentials with a /, ? or # end, so
  # the host a transfer error names can be a part of them. It is kept only when an
  # address shows the same host.
  defp hide_tried_hosts(message, url) do
    shown =
      @printed_host
      |> Regex.scan("#{message}\n#{url}", capture: :all_but_first)
      |> MapSet.new()

    Regex.replace(@tried_host, message, fn tried ->
      if [tried |> String.split([" ", ":"]) |> hd()] in shown, do: tried, else: "<host>"
    end)
  end
end
