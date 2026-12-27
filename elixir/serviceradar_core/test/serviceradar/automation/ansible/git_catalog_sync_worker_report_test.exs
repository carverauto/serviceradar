defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerReportTest do
  @moduledoc """
  What a catalog sync reports about the paths it did not import and the git calls that
  failed.
  """

  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.GitCatalogFixtures

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, base: Path.join(tmp, "catalog")}
  end

  test "a link to a directory is reported, with the rows stored from paths under it", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "playbooks"))
    File.write!(Path.join(source, "playbooks/deploy.yml"), "- name: Deploy play\n")
    File.ln_s!("site.yml", Path.join(source, "first.yml"))
    File.ln_s!("playbooks", Path.join(source, "linked"))
    commit!(source)

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: git_from(source),
        stored: [
          "linked/deploy.yml",
          "linked/roles/web.yml",
          "linked-before/old.yml",
          "playbooks/deploy.yml"
        ],
        lookup_ref: lookup
      )

    assert result == :ok
    assert_received {:stored_rows_read, ^lookup}

    below = ["linked/deploy.yml", "linked/roles/web.yml"]

    assert Enum.sort(Map.keys(rows)) ==
             ["first.yml" | below] ++ ["playbooks/deploy.yml", "site.yml"]

    assert %{name: "Deploy play", parse_status: :ok} = rows["playbooks/deploy.yml"]
    assert %{name: "first", parse_status: :error} = rows["first.yml"]
    assert %{name: "deploy", parse_status: :error} = rows["linked/deploy.yml"]
    assert %{name: "web", parse_status: :error} = rows["linked/roles/web.yml"]
    assert rows["linked/deploy.yml"].parse_diagnostics == rows["first.yml"].parse_diagnostics

    assert %{"first.yml" => "skipped: " <> reason} = recorded.parse_diagnostics
    assert reason =~ "symbolic link"

    assert recorded.parse_diagnostics ==
             Map.new(["first.yml", "linked" | below], &{&1, "skipped: #{reason}"})

    for path <- ["first.yml", "linked" | below],
        do: assert(recorded.last_sync_summary =~ "#{path}: #{reason}")

    assert recorded.last_sync_summary =~ "synced 2 of 3 playbooks"
  end

  test "a failed clone or fetch records git's failure lines without credentials", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    commit!(source)
    test_pid = self()

    # Trace and progress lines ahead of the cause fill more than the 200-character bound.
    trace =
      for n <- 1..4,
          do: "12:00:0#{n}.000000 run-command.c:654       trace: run_command: git-remote-https\n"

    fatal =
      "fatal: unable to access " <>
        "'https://deploy:example-token@git.example.com/playbooks.git/': " <>
        "Could not resolve host: git.example.com"

    failing = fn command, output ->
      real = git_from(source)

      fn "git", args, opts ->
        send(test_pid, {:git_call, Enum.at(args, 2), opts[:stderr_to_stdout]})
        if command in args, do: {output, 128}, else: real.("git", args, opts)
      end
    end

    clone_output = Enum.join(trace) <> "Cloning into 'repo-1'...\n" <> fatal <> "\n"

    fetch_output =
      "warning: redirecting to https://deploy:example-token@git.example.com/moved.git/\n" <>
        "remote: Counting objects:  50% (1/2)\rremote: Counting objects: 100% (2/2)\n" <>
        fatal <> "\n"

    expected =
      "fatal: unable to access '<credentials>@git.example.com/playbooks.git/': " <>
        "Could not resolve host: git.example.com"

    clone_failed = sync_catalog(base, git_runner: failing.("clone", clone_output))
    clone_calls = git_calls([])
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))
    fetch_failed = sync_catalog(base, git_runner: failing.("fetch", fetch_output))
    fetch_calls = git_calls([])

    assert Enum.map(clone_calls, &elem(&1, 0)) == ["ls-remote", "clone"]
    assert Enum.map(fetch_calls, &elem(&1, 0)) == ["remote", "ls-remote", "fetch"]

    for {result, rows, recorded} <- [clone_failed, fetch_failed] do
      assert {:error, {:git_failed, 128, ^expected}} = result
      assert recorded.last_sync_status == :error
      assert recorded.last_sync_summary == "git sync failed: " <> expected
      assert recorded.parse_diagnostics == %{"git_error" => expected}
      assert rows == %{}
    end

    # Standard error that is not captured goes to the core process's own.
    assert Enum.uniq(for({_command, flag} <- clone_calls ++ fetch_calls, do: flag)) == [true]
  end

  test "a failure message keeps its cause whatever the length of an address", %{base: base} do
    url = "https://git.example.com/" <> String.duplicate("team-playbooks/", 20) <> "site.git"
    mirror = "https://mirror.example.com/" <> String.duplicate("cache/", 50) <> "site.git/"
    assert String.length(url) > 300

    clone_failing = fn output ->
      fn "git", args, _opts ->
        cond do
          "ls-remote" in args -> {"#{String.duplicate("0", 40)}\trefs/heads/main\n", 0}
          "clone" in args -> {output, 128}
        end
      end
    end

    resolve = "Could not resolve host: git.example.com"
    certificate = "SSL certificate problem: unable to get local issuer certificate"
    not_resolved = "Cloning into 'repo-1'...\nfatal: unable to access '#{url}/': #{resolve}\n"
    untrusted = "fatal: unable to access '#{mirror}': #{certificate}\n"

    {result, _rows, _recorded} =
      sync_catalog(base, git_url: url, git_runner: clone_failing.(not_resolved))

    assert {:error, {:git_failed, 128, reason}} = result
    assert reason == "fatal: unable to access '<repository>': " <> resolve

    {result, _rows, recorded} =
      sync_catalog(base, git_url: url, git_runner: clone_failing.(untrusted))

    assert {:error, {:git_failed, 128, reason}} = result
    assert String.length(reason) == 200
    assert String.starts_with?(reason, "...")
    assert String.ends_with?(reason, certificate)
    assert recorded.parse_diagnostics == %{"git_error" => reason}
  end

  test "an interrupted transfer records its cause with the errors that follow", %{base: base} do
    output =
      "Cloning into 'repo-1'...\n" <>
        "error: RPC failed; curl 18 transfer closed with 2701383 bytes remaining to read\n" <>
        "error: 27633 bytes of body are still expected\n" <>
        "fetch-pack: unexpected disconnect while reading sideband packet\n" <>
        "fatal: early EOF\n" <>
        "fatal: fetch-pack: invalid index-pack output\n"

    assert failure_reason(base, output) ==
             "error: RPC failed; curl 18 transfer closed with 2701383 bytes remaining to read" <>
               "\nerror: 27633 bytes of body are still expected" <>
               "\nfatal: early EOF" <>
               "\nfatal: fetch-pack: invalid index-pack output"
  end

  test "credentials in an address or a refused proxy value are replaced", %{base: base} do
    socks_only = "only SOCKS proxies support paths"
    local_only = "host must be localhost if a path is present"
    port = "Port number was not a decimal number between 0 and 65535"
    access = "fatal: unable to access 'https://git.example.com/playbooks.git/'"
    mirror = "fatal: unable to access 'https://mirror.example.invalid/x.git/'"
    bad_port = "URL rejected: Port number was not a decimal number between 0 and 65535"
    malformed = "URL rejected: Malformed input to a URL function"
    refused = "Couldn't connect to server"
    tls_name = "SSL: no alternative certificate subject name matches target host name"
    tls_closed = "OpenSSL SSL_connect: SSL_ERROR_SYSCALL in connection to"

    # The proxy messages are what git prints when HTTPS_PROXY holds the value in them. The
    # 'unable to access' messages are what it prints when its configuration rewrites the
    # repository's address to one with credentials: it removes those up to the first @, but
    # only when that @ comes before any slash. The TLS and other messages are made up.
    for {output, expected} <- [
          {"fatal: Invalid proxy URL 'svc:Secret#1@proxy.example.invalid:3128': #{socks_only}",
           "fatal: Invalid proxy URL '<proxy>': #{socks_only}"},
          {"fatal: Invalid proxy URL 'socks5h://svc:Sec/ret1@proxy.example.invalid': #{local_only}",
           "fatal: Invalid proxy URL '<proxy>': #{local_only}"},
          {"#{access}: Unsupported proxy syntax in 'svc:Secret': #{port}",
           "fatal: unable to access '<repository>': Unsupported proxy syntax in '<proxy>': #{port}"},
          {"#{access}: Unsupported proxy syntax in 'svc:Sec'ret': #{port}",
           "fatal: unable to access '<repository>': Unsupported proxy syntax in '<proxy>': #{port}"},
          {"fatal: credential url cannot be parsed: ://svc:Secret",
           "fatal: credential url cannot be parsed: <credentials>"},
          {"fatal: no route through svc:Secret@proxy.example.invalid",
           "fatal: no route through <credentials>@proxy.example.invalid"},
          {"fatal: unable to access 'https://deploy:Sec/r@et1@example.invalid/x.git/': #{bad_port}",
           "fatal: unable to access '<credentials>@example.invalid/x.git/': #{bad_port}"},
          {"fatal: unable to access 'https://deploy:S\u00A0ec/r1@example.invalid/x.git/': #{bad_port}",
           "fatal: unable to access '<credentials>@example.invalid/x.git/': #{bad_port}"},
          {"fatal: unable to access 'https://deploy:S ec/r1@example.invalid/x.git/': #{malformed}",
           "fatal: unable to access '<credentials>@example.invalid/x.git/': #{malformed}"},
          {"fatal: unable to access 'https://deploy:S'e': /%40#?@example.invalid/x.git/': #{malformed}",
           "fatal: unable to access '<credentials>@example.invalid/x.git/': #{malformed}"},
          {"fatal: https://deploy:S ec/ret1@example.invalid/x.git/info/refs not valid",
           "fatal: <credentials>@example.invalid/x.git/info/refs not valid"},
          {"#{mirror}: Could not resolve host: deploy",
           "#{mirror}: Could not resolve host: <host>"},
          {"#{mirror}: Could not resolve host: mirror.example.invalid",
           "#{mirror}: Could not resolve host: mirror.example.invalid"},
          {"#{mirror}: Failed to connect to 3fff:100::7 port 443 after 0 ms: #{refused}",
           "#{mirror}: Failed to connect to <host> after 0 ms: #{refused}"},
          {"fatal: unable to access 'https://deploy:Secret@[3fff:100::7]/x.git/': " <>
             "Failed to connect to 3fff:100::7 port 443 after 0 ms: #{refused}",
           "fatal: unable to access '<credentials>@[3fff:100::7]/x.git/': " <>
             "Failed to connect to 3fff:100::7 port 443 after 0 ms: #{refused}"},
          {"#{mirror}: #{tls_name} 'deploy'", "#{mirror}: #{tls_name} '<host>'"},
          {"#{mirror}: #{tls_closed} deploy:12", "#{mirror}: #{tls_closed} <host>"},
          {"fatal: unable to access 'https://deploy:12/3@example.invalid/x.git/': " <>
             "Failed to connect to deploy port 12 after 0 ms: #{refused}",
           "fatal: unable to access '<credentials>@example.invalid/x.git/': " <>
             "Failed to connect to <host> after 0 ms: #{refused}"},
          {"#{access}: Failed to connect to git.example.com port 443 after 0 ms: #{refused}",
           "fatal: unable to access '<repository>': " <>
             "Failed to connect to git.example.com port 443 after 0 ms: #{refused}"},
          {"fatal: Invalid proxy type 'socks9': expected one of 'socks5', 'http'",
           "fatal: Invalid proxy type 'socks9': expected one of 'socks5', 'http'"}
        ] do
      assert failure_reason(base, output) == expected
    end
  end

  test "a refused proxy is named unless git's address for the repository has credentials", %{
    base: base
  } do
    refused = "Failed to connect to 192.0.2.7 port 3128 after 0 ms: Couldn't connect to server"
    plain = "https://git.example.com/playbooks.git"
    at_in_path = "https://git.example.com/team@one/playbooks.git"

    # Git prints the same address when its configuration adds credentials to it.
    for {url, address, expected} <- [
          {plain, "https://git.example.com/",
           "fatal: unable to access '<repository>': " <> refused},
          {at_in_path, "https://git.example.com/",
           "fatal: unable to access '<repository>': " <> refused},
          {plain, "https://192.0.2.7:3128?x@git.example.com/",
           "fatal: unable to access '<repository>': " <>
             "Failed to connect to <host> after 0 ms: Couldn't connect to server"}
        ] do
      output = "fatal: unable to access '#{url}/': " <> refused
      rewrite = ["-c", "url.#{address}.insteadOf=https://git.example.com/"]

      runner = fn "git", args, opts ->
        if "--get-url" in args, do: run_git(rewrite ++ args, opts), else: {output, 128}
      end

      assert failure_reason(base, output, git_url: url, git_runner: runner) == expected
    end
  end

  test "a host is named when the address git uses for the repository shows it", %{base: base} do
    # Git's configuration moves the repository to a mirror, and the transfer error names a
    # host without an address. The mirror keeps the end of the repository's address, whose
    # path can hold an @.
    origin = "https://git.example.com/"
    plain = "https://git.example.com/playbooks.git"
    at_in_path = "https://git.example.com/team@one/playbooks.git"
    open_mirror = "https://mirror.example.invalid/"
    mirror = "https://deploy:Sec/ret@mirror.example.invalid/"
    resolve = "error: RPC failed; curl 6 Could not resolve host:"
    connect = "error: RPC failed; curl 7 Failed to connect to"
    refused = "after 0 ms: Couldn't connect to server"

    for {from, to, url, output, expected} <- [
          {origin, mirror, plain, "#{resolve} mirror.example.invalid",
           "#{resolve} mirror.example.invalid"},
          {origin, mirror, plain, "#{resolve} deploy", "#{resolve} <host>"},
          {origin, open_mirror, at_in_path, "#{resolve} mirror.example.invalid",
           "#{resolve} mirror.example.invalid"},
          {origin, open_mirror, at_in_path, "#{connect} 192.0.2.7 port 3128 #{refused}",
           "#{connect} 192.0.2.7 port 3128 #{refused}"},
          {origin, mirror, at_in_path, "#{resolve} mirror.example.invalid",
           "#{resolve} mirror.example.invalid"},
          {origin, mirror, at_in_path, "#{resolve} deploy", "#{resolve} <host>"},
          # The shared end @one/playbooks.git begins inside a word, so the @ is not path.
          {"#{origin}team", "#{open_mirror}x", at_in_path,
           "#{connect} 192.0.2.7 port 3128 #{refused}", "#{connect} <host> #{refused}"}
        ] do
      rewrite = ["-c", "url.#{to}.insteadOf=#{from}"]

      runner = fn "git", args, opts ->
        if "--get-url" in args, do: run_git(rewrite ++ args, opts), else: {output, 128}
      end

      assert failure_reason(base, output, git_url: url, git_runner: runner) == expected
    end
  end

  test "a relative cache directory is replaced only as a whole path" do
    # ExUnit keeps the temporary directories of this module under tmp in the working
    # directory, so tmp exists and nothing is created.
    assert File.dir?("tmp")
    refused = "Failed to connect to tmp-proxy.example.invalid port 3128 after 0 ms"

    for {output, expected} <- [
          {"fatal: unable to access 'https://git.example.com/playbooks.git/': #{refused}\n" <>
             "error: could not write to tmpfs",
           "fatal: unable to access '<repository>': #{refused}\n" <>
             "error: could not write to tmpfs"},
          {"fatal: could not read 'tmp/notes.txt': No such file or directory",
           "fatal: could not read '<cache>/notes.txt': No such file or directory"},
          {"fatal: could not read '#{Path.expand("tmp")}/notes.txt': No such file or directory",
           "fatal: could not read '<cache>/notes.txt': No such file or directory"}
        ] do
      runner = fn "git", args, opts ->
        if "--get-url" in args, do: run_git(args, opts), else: {output, 128}
      end

      assert failure_reason("tmp", output, git_runner: runner) == expected
    end
  end

  test "credentials longer than the recorded text are replaced before it is cut", %{base: base} do
    # The last 200 characters of each message begin inside the token.
    token = String.duplicate("example-token-", 25)
    unresolved = "Could not resolve host: git.example.com"
    socks_only = "only SOCKS proxies support paths"

    address = "https://deploy:#{token}@git.example.com/moved.git/"

    assert failure_reason(base, "fatal: unable to access '#{address}': #{unresolved}") ==
             "fatal: unable to access '<credentials>@git.example.com/moved.git/': #{unresolved}"

    assert failure_reason(base, "fatal: Invalid proxy URL 'svc:#{token}#1': #{socks_only}") ==
             "fatal: Invalid proxy URL '<proxy>': #{socks_only}"

    # Git can truncate the diagnostic before the closing quote, after an embedded apostrophe.
    assert failure_reason(base, "fatal: Unsupported proxy syntax in 'svc:ex'ample#{token}") ==
             "fatal: Unsupported proxy syntax in '<proxy>'"

  end

  test "on a line git cut, each value is hidden from its start to the end of the line", %{
    base: base
  } do
    # Git prints at most 4095 bytes of a line and leaves out the rest, which can be the
    # part that ends a value. Each cut value below holds text that looks like its end.
    to_limit = &binary_part(&1 <> String.duplicate(&2, 4095), 0, 4095)
    unresolved = "Could not resolve host: git.example.com"
    port = "Port number was not a decimal number between 0 and 65535"
    access = "fatal: unable to access 'https://git.example.com/playbooks.git/'"
    repository = "fatal: unable to access '<repository>'"
    deploy = "fatal: unable to access 'https://deploy:"
    hidden = "fatal: unable to access '<credentials>"
    proxy = "fatal: Invalid proxy URL"
    refused = "Unsupported proxy syntax in 'svc:Se': ret"
    named = "#{repository}: Unsupported proxy syntax in '<proxy>'"
    # libcurl can cut its own diagnostic inside the value before Git adds the prefix.
    cut_proxy = String.pad_trailing(refused, 255)
    parsed = "fatal: credential url cannot be parsed:"

    # A line a few bytes under the limit was printed whole.
    whole = deploy <> String.duplicate("k", 3986) <> "@git.example.com/x.git/': #{unresolved}"
    assert byte_size(whole) == 4091

    # The repository's address in a line is replaced, which makes the line shorter.
    url = "https://git.example.com/" <> String.duplicate("team/", 80) <> "site.git"
    moved = "fatal: '#{url}' moved to 'https://deploy:"

    rows = [
      {to_limit.(deploy <> "Se': x@y/ret", "k"), hidden, []},
      {to_limit.(deploy, "k/"), hidden, []},
      {to_limit.(deploy <> "Sec/ret", " "), hidden, []},
      {to_limit.(moved, "k"), "fatal: '<credentials>", [git_url: url]},
      {whole, "#{hidden}@git.example.com/x.git/': #{unresolved}", []},
      {to_limit.("#{proxy} 'https://svc:Se': ret", "k"), "#{proxy} '<proxy>'", []},
      {"#{proxy} 'https://svc:Se': ret': #{port}", "#{proxy} '<proxy>': #{port}", []},
      {to_limit.("#{access}: #{refused}", "k"), named, []},
      {"#{access}: #{cut_proxy}", named, []},
      {"#{access}: #{refused}': #{port}", "#{named}: #{port}", []},
      {to_limit.("#{parsed} https://svc:Se': x@y/ret", "k"), "#{parsed} <credentials>", []},
      {"#{parsed} https://svc:Se': x@y/ret", "#{parsed} <credentials>", []}
    ]

    for {output, expected, opts} <- rows do
      assert failure_reason(base, output, opts) == expected
    end
  end

  test "the repository's address is named when its path holds an @", %{base: base} do
    url = "https://git.example.com/team@one/playbooks.git"
    output = "fatal: unable to access '#{url}/': Could not resolve host: git.example.com"

    assert failure_reason(base, output, git_url: url) ==
             "fatal: unable to access '<repository>': Could not resolve host: git.example.com"
  end

  test "a cache directory that cannot be created is recorded without its path", %{tmp_dir: tmp} do
    occupied = Path.join(tmp, "occupied")
    File.write!(occupied, "")

    {result, rows, recorded} = sync_catalog(Path.join(occupied, "catalog"))

    reason = "the playbook cache directory could not be created: not a directory"
    assert result == {:error, {:cache_directory, :enotdir}}
    assert rows == %{}
    assert recorded.last_sync_status == :error
    assert recorded.last_sync_summary == "git sync failed: " <> reason
    assert recorded.parse_diagnostics == %{"git_error" => reason}
  end

  test "a failure git reports about the cache directory is recorded without its path", %{
    tmp_dir: tmp
  } do
    base = Path.join(tmp, "play@books")
    File.mkdir_p!(Path.join(tmp, "volume"))
    File.ln_s!("volume", base)

    for {output, expected} <- [
          {"fatal: could not create work tree dir '#{base}/repo-1': Permission denied",
           "fatal: could not create work tree dir '<cache>': Permission denied"},
          {"fatal: not a git repository (or any parent up to mount point #{base})",
           "fatal: not a git repository (or any parent up to mount point <cache>)"}
        ] do
      assert failure_reason(base, output) == expected
    end

    # Git runs inside the clone and prints the path with the links in it resolved: the
    # cache directory's, the clone's own, or a link's followed by .. that leaves its target.
    source = new_source!(tmp)
    commit!(source)

    linked_caches = [
      parent: fn dir ->
        File.mkdir_p!(Path.join(dir, "volume"))
        File.ln_s!(Path.join(dir, "volume"), Path.join(dir, "play@books"))
        Path.join(dir, "play@books")
      end,
      clone: &Path.join(&1, "play@books"),
      dotdot: fn dir ->
        File.mkdir_p!(Path.join([dir, "tree", "deep", "target"]))
        File.ln_s!(Path.join([dir, "tree", "deep", "target"]), Path.join(dir, "current"))
        Path.join([dir, "current", "..", "play@books"])
      end
    ]

    for {linked, cache_dir} <- linked_caches do
      dir = Path.join(tmp, "#{linked}")
      base = cache_dir.(dir)

      assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))

      if linked == :clone do
        moved = Path.join(dir, "elsewhere")
        File.rename!(Path.join(base, "repo-1"), moved)
        File.ln_s!(moved, Path.join(base, "repo-1"))
      end

      File.write!(Path.join([base, "repo-1", ".git", "index.lock"]), "")

      {result, _rows, recorded} = sync_catalog(base, git_runner: git_from(source))

      reason = "fatal: Unable to create '<cache>/.git/index.lock': File exists."
      assert result == {:error, {:git_failed, 128, reason}}
      assert recorded.last_sync_summary == "git sync failed: " <> reason
      assert recorded.parse_diagnostics == %{"git_error" => reason}
    end
  end

  test "a failed read of the stored playbooks fails the sync before any row is offered", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.ln_s!("site.yml", Path.join(source, "linked.yml"))
    commit!(source)

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: git_from(source),
        stored_result: {:error, %RuntimeError{message: "connection\nclosed"}}
      )

    reason = "the repository's stored playbooks could not be read: connection closed"
    assert {:error, {:stored_playbooks, _reason}} = result
    assert rows == %{}
    assert recorded.last_sync_status == :error
    assert recorded.last_sync_summary == "git sync failed: " <> reason
    assert recorded.parse_diagnostics == %{"git_error" => reason}
  end

  test "a stored playbook that became a link the walk cannot reach becomes an error row", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "plays"))
    File.ln_s!("../site.yml", Path.join(source, "plays/site.yml"))
    commit!(source)
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))

    plays = Path.join([base, "repo-1", "plays"])
    File.rm_rf!(plays)
    File.write!(plays, "")

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: &index_on_disk/3,
        stored: ["plays/site.yml"],
        lookup_ref: lookup
      )

    assert result == :ok
    assert_received {:stored_rows_read, ^lookup}
    assert Enum.sort(Map.keys(rows)) == ["plays/site.yml", "site.yml"]
    reason = "a symbolic link in the repository"

    assert %{
             name: "site",
             parse_status: :error,
             parse_diagnostics: %{"skipped" => ^reason},
             tags: [],
             metadata: %{}
           } = rows["plays/site.yml"]

    assert recorded.parse_diagnostics == %{"plays/site.yml" => "skipped: " <> reason}

    assert recorded.last_sync_summary ==
             "synced 1 of 1 playbooks; skipped plays/site.yml: " <> reason
  end

  test "a tracked playbook under a directory the walk cannot list is reported", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "plays"))
    File.write!(Path.join(source, "plays/site.yml"), "- name: Nested play\n")
    commit!(source)
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))

    # Permissions do not stop a root test runner from listing a directory, so the
    # directory is replaced by a file while the index still lists the path under it.
    plays = Path.join([base, "repo-1", "plays"])
    File.rm_rf!(plays)
    File.write!(plays, "")

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: &index_on_disk/3,
        stored: ["plays/site.yml"],
        lookup_ref: lookup
      )

    assert result == :ok
    refute_received {:stored_rows_read, ^lookup}
    assert Map.keys(rows) == ["site.yml"]

    assert recorded.parse_diagnostics == %{
             "plays/site.yml" => "skipped: the file could not be read"
           }

    assert recorded.last_sync_summary ==
             "synced 1 of 1 playbooks; skipped plays/site.yml: the file could not be read"
  end

  test "a playbook refused for a blank tag is named with the inner reason", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.write!(Path.join(source, "blank.yml"), "- name: Blank tag\n  tags: \"\"\n")
    commit!(source)

    blank_tag =
      Ash.Error.Invalid.exception(
        errors: [Ash.Error.Changes.InvalidAttribute.exception(field: :tags, message: "is blank")]
      )

    upsert = fn args -> if "" in args.tags, do: {:error, blank_tag}, else: {:ok, args} end

    {result, _rows, recorded} = sync_catalog(base, git_runner: git_from(source), upsert: upsert)

    assert result == :ok
    assert %{"blank.yml" => "upsert failed: " <> reason} = recorded.parse_diagnostics
    assert reason =~ "tags"
    assert reason =~ "is blank"
    refute reason =~ "\n"
    assert recorded.last_sync_summary =~ "synced 1 of 2 playbooks"
    assert recorded.last_sync_summary =~ "not recorded blank.yml: upsert failed: #{reason}"
  end

  test "a file whose row cannot be stored is named with the reason", %{tmp_dir: tmp, base: base} do
    source = new_source!(tmp)
    File.write!(Path.join(source, "refused.yml"), "- name: Refused play\n")
    commit!(source)

    upsert = fn
      %{path: "refused.yml"} -> {:error, %RuntimeError{message: "connection\nclosed"}}
      args -> {:ok, args}
    end

    {result, _rows, recorded} = sync_catalog(base, git_runner: git_from(source), upsert: upsert)

    assert result == :ok
    assert recorded.parse_diagnostics == %{"refused.yml" => "upsert failed: connection closed"}
    assert recorded.last_sync_summary =~ "synced 1 of 2 playbooks"

    assert recorded.last_sync_summary =~
             "not recorded refused.yml: upsert failed: connection closed"
  end

  test "a file that is gone when it is imported is named with the read error", %{base: base} do
    repo_dir = Path.join(base, "repo-1")
    init_repository!(repo_dir)
    File.write!(Path.join(repo_dir, "other.yml"), "- name: Other play\n")

    # The walk's order is not fixed: whichever file is imported first removes the other.
    other = %{"site.yml" => "other.yml", "other.yml" => "site.yml"}

    remove_other = fn args ->
      File.rm!(Path.join(repo_dir, other[args.path]))
      {:ok, args}
    end

    {result, rows, recorded} = sync_catalog(base, upsert: remove_other)

    assert result == :ok
    assert [imported] = Map.keys(rows)
    gone = other[imported]
    assert recorded.parse_diagnostics == %{gone => "read failed: :enoent"}

    assert recorded.last_sync_summary ==
             "synced 1 of 2 playbooks; not recorded #{gone}: read failed: :enoent"
  end

  test "a playbook whose name is not valid UTF-8 is reported under a printable name", %{
    base: base
  } do
    # The names exist only in the index: some file systems refuse to create them.
    repo_dir = Path.join(base, "repo-1")
    init_repository!(repo_dir)
    git!(repo_dir, ["add", "site.yml"])
    blob = repo_dir |> git!(["hash-object", "-w", "site.yml"]) |> String.trim()

    for path <- [
          <<"caf", 0xE9, ".yml">>,
          <<"d", 0xE9, "p/site.yaml">>,
          <<"caf", 0xE9, ".txt">>,
          <<".hidden/caf", 0xE9, ".yml">>
        ],
        do: git!(repo_dir, ["update-index", "--add", "--cacheinfo", "100644,#{blob}," <> path])

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base, git_runner: &index_on_disk/3, lookup_ref: lookup)

    assert result == :ok
    refute_received {:stored_rows_read, ^lookup}
    assert Map.keys(rows) == ["site.yml"]

    names = [~S("caf\xE9.yml"), ~S("d\xE9p/site.yaml")]
    reason = "the file name is not valid UTF-8"
    assert recorded.parse_diagnostics == Map.new(names, &{&1, "skipped: #{reason}"})
    for name <- names, do: assert(recorded.last_sync_summary =~ "#{name}: #{reason}")
  end

  # What a sync records when git fails with `output`.
  defp failure_reason(base, output, opts \\ []) do
    failing = fn "git", _args, _opts -> {output, 128} end
    {result, _rows, recorded} = sync_catalog(base, Keyword.put_new(opts, :git_runner, failing))

    assert {:error, {:git_failed, 128, reason}} = result
    assert recorded.last_sync_summary == "git sync failed: " <> reason
    assert recorded.parse_diagnostics == %{"git_error" => reason}
    reason
  end

  # The clone on disk as it is, with the paths git really lists in its index.
  defp index_on_disk("git", args, opts) do
    if "ls-files" in args,
      do: run_git(args, opts),
      else: on_disk_git("git", args, opts)
  end

  defp git_calls(calls) do
    receive do
      {:git_call, command, flag} -> git_calls([{command, flag} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end
end
