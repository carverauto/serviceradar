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

  @doc """
  Clones the repository into `repo_dir`, or fetches and resets the clone already there.
  """
  @spec update(PlaybookRepository.t(), Path.t(), runner()) :: :ok | {:error, term()}
  def update(%PlaybookRepository{git_url: url, git_ref: ref}, repo_dir, runner) do
    with :ok <- check_source(:git_url, url),
         :ok <- check_source(:git_ref, ref) do
      if File.dir?(Path.join(repo_dir, ".git")),
        do: fetch(url, ref, repo_dir, runner),
        else: clone(url, ref, repo_dir, runner)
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
    ls_files = ["ls-files", "--stage", "-z"]

    with {:ok, output} <- git(runner, ls_files, repo_dir, nil),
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

  defp fetch(url, ref, repo_dir, runner) do
    set_url = ["remote", "set-url", "--end-of-options", "origin", url]

    with {:ok, _} <- git(runner, set_url, repo_dir, url),
         {:ok, full_ref} <- resolve_ref(runner, ref, "origin", repo_dir, url),
         fetch = ["fetch", "--depth", "50", "--prune", "--end-of-options", "origin", full_ref],
         {:ok, _} <- git(runner, fetch, repo_dir, url),
         {:ok, _} <- git(runner, ["reset", "--hard", "FETCH_HEAD"], repo_dir, url) do
      :ok
    end
  end

  defp clone(url, ref, repo_dir, runner) do
    clone = ["clone", "--depth", "50", "--branch", ref, "--", url, repo_dir]

    with :ok <- create_cache_dir(Path.dirname(repo_dir)),
         {:ok, _full_ref} <- resolve_ref(runner, ref, url, nil, url),
         {:ok, _} <- git(runner, clone, nil, url) do
      :ok
    end
  end

  defp create_cache_dir(dir) do
    with {:error, reason} <- File.mkdir_p(dir), do: {:error, {:cache_directory, reason}}
  end

  # fetch reads its argument as a refspec, so it gets the full name. Branches come
  # before tags, the order `git clone --branch` uses. A clone checks the ref the same
  # way first, so a missing ref is reported by field on every path.
  defp resolve_ref(runner, ref, remote, cd, url) do
    candidates = ["refs/heads/" <> ref, "refs/tags/" <> ref]
    ls_remote = ["ls-remote", "--end-of-options", remote | candidates]

    with {:ok, output} <- git(runner, ls_remote, cd, url),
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

  defp git(runner, args, cd, url) do
    cmd_opts = [env: @git_env, stderr_to_stdout: true]
    cmd_opts = if cd, do: [{:cd, cd} | cmd_opts], else: cmd_opts

    # Links in the repository are checked out as plain files holding the link text.
    case runner.("git", ["-c", "core.symlinks=false" | args], cmd_opts) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {:git_failed, code, failure_reason(args, code, output, url)}}
    end
  rescue
    err in ErlangError -> {:error, {:git_unavailable, Exception.message(err)}}
  end

  # A call that failed without a message still reports which call it was.
  defp failure_reason([subcommand | _], code, output, url) do
    case output |> String.replace_invalid() |> diagnostic() do
      "" -> "git #{subcommand} exited with status #{code}"
      message -> message |> redact() |> name_repository(url) |> keep_end()
    end
  end

  # The repository row shows its address, so a long one cannot crowd out the cause.
  defp name_repository(message, nil), do: message

  defp name_repository(message, url) do
    stem = url |> String.trim_trailing("/") |> String.replace_suffix(".git", "")
    String.replace(message, ~r/#{Regex.escape(stem)}(?:\.git)?\/?(?![^\s'"])/, "<repository>")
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
  # it is replaced whole. In every other word the text up to the last @ is replaced, with
  # or without a scheme; that also shortens a mail address or a file name with an @.
  defp redact(message) do
    # Only a quote before the cause ends a proxy value. If Git truncated the
    # message, redact through the end of the line even if the value contains quotes.
    message
    |> String.replace(
      ~r/((?:Invalid proxy URL|Unsupported proxy syntax in) )'(?:.*'(?=: )|.*)/,
      "\\1'<proxy>'"
    )
    |> String.replace(~r/(credential url cannot be parsed: ).+/, "\\1<credentials>")
    |> String.replace(~r/(?<!\S)(['"]*+)\S*@/u, "\\1<credentials>@")
  end
end
