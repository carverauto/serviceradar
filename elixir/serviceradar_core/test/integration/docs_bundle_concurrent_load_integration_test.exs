defmodule ServiceRadar.DocsBundleConcurrentLoadIntegrationTest do
  # Replicas starting together each load the same bundle on their own connection, so
  # this needs committed, multi-connection work. run/1 also tries to create the BM25
  # indexes, which is DDL.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.DocsBundleFixtures

  alias ServiceRadar.Docs.BundleLoader
  alias ServiceRadar.Repo

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  setup do
    source = unique_source("concurrent-docs")
    on_exit(fn -> cleanup(source) end)
    %{source: source}
  end

  test "one replica loads a new bundle and the others skip it", %{
    source: source,
    tmp_dir: tmp_dir
  } do
    url = "https://docs.example.test/#{source}/docs/page"

    chunks =
      [page(url, "Page", body: "Intro.")] ++
        for n <- 1..40 do
          section(url, "s#{n}", "Section #{n}",
            heading_path: ["Page", "Section #{n}"],
            position: n,
            body: "Body #{n}."
          )
        end

    path = write_bundle!(tmp_dir, source, chunks)

    outcomes =
      1..4
      |> Enum.map(fn _replica -> Task.async(fn -> BundleLoader.load(path) end) end)
      |> Task.await_many(60_000)

    assert Enum.sort(outcomes) == [
             {:ok, source, :loaded},
             {:ok, source, :unchanged},
             {:ok, source, :unchanged},
             {:ok, source, :unchanged}
           ]

    assert %{rows: [[41]]} =
             Repo.query!("SELECT count(*) FROM platform.doc_chunks WHERE source = $1", [source])

    assert %{rows: [[41, nil]]} =
             Repo.query!(
               "SELECT chunk_count, last_error FROM platform.doc_bundles WHERE source = $1",
               [source]
             )
  end

  describe "BundleLoader.run/1" do
    test "loads every bundle in the directory and reports health", %{tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "bundles")
      File.mkdir_p!(dir)
      good = unique_source()
      on_exit(fn -> cleanup(good) end)

      write_bundle!(dir, good, [
        page("https://docs.example.test/#{good}/docs/a", "A", body: "ospreyword")
      ])

      File.write!(Path.join(dir, "broken.tar"), "not a tar")
      File.write!(Path.join(dir, "README"), "ignored")

      test_pid = self()

      record = fn check, healthy?, metadata, opts ->
        send(test_pid, {:health, check, healthy?, metadata, opts})
      end

      report = BundleLoader.run(dir: dir, record_health: record)

      assert %{loaded: [^good], unchanged: [], failed: [%{bundle: "broken.tar"}]} = report

      assert_received {:health, "docs-search", false,
                       %{"loaded" => [^good], "warnings" => warnings}, opts}

      assert Enum.any?(warnings, &(&1 =~ "broken.tar"))
      assert opts[:refresh_metadata]
      assert {:ok, hits} = ServiceRadar.Docs.search("ospreyword")
      assert Enum.any?(hits, &(&1.source == good))
    end

    test "reports an empty bundle directory as unhealthy", %{tmp_dir: tmp_dir} do
      test_pid = self()

      record = fn check, healthy?, metadata, opts ->
        send(test_pid, {:health, check, healthy?, metadata, opts})
      end

      assert %{loaded: [], failed: []} =
               BundleLoader.run(dir: Path.join(tmp_dir, "none"), record_health: record)

      assert_received {:health, "docs-search", false, %{"warnings" => warnings}, _opts}
      assert Enum.any?(warnings, &(&1 =~ "no docs bundles found"))
    end
  end

  defp cleanup(source) do
    Repo.query!("DELETE FROM platform.doc_chunks WHERE source = $1", [source])
    Repo.query!("DELETE FROM platform.doc_bundles WHERE source = $1", [source])
  end
end
