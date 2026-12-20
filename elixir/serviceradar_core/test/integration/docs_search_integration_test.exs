defmodule ServiceRadar.DocsSearchIntegrationTest do
  use ServiceRadar.DataCase, async: true

  import ServiceRadar.DocsBundleFixtures

  alias ServiceRadar.Docs
  alias ServiceRadar.Docs.BundleLoader
  alias ServiceRadar.Repo

  @moduletag :integration
  @moduletag :tmp_dir

  # Every test installs its own source (unique name, unique words) inside its sandbox
  # transaction, so rows from other tests are never visible and never ranked.

  setup %{tmp_dir: tmp_dir} do
    source = unique_source()
    base = "https://docs.example.test/#{source}/docs"
    netflow = "#{base}/netflow"
    snmp = "#{base}/snmp"
    glossary = "#{base}/glossary"

    chunks = [
      page(netflow, "NetFlow collection",
        body: "ServiceRadar collects quokkaflow v9 and IPFIX records from routers.",
        summary: "Collect quokkaflow records.",
        placements: [
          %{"path" => ["Data sources", "NetFlow"], "order" => 3},
          %{"path" => ["Guides", "Flows", "NetFlow"], "order" => 9}
        ]
      ),
      section(netflow, "collector-ports", "Collector ports",
        heading_path: ["NetFlow collection", "Collector ports"],
        position: 1,
        body: "The quokkaflow collector listens on UDP port 2055 for exports."
      ),
      section("#{netflow}#collector-ports", "firewall-rules", "Firewall rules",
        heading_path: ["NetFlow collection", "Collector ports", "Firewall rules"],
        position: 2,
        body: "Open UDP 2055 on every firewall between the routers and the quokkaflow collector."
      ),
      section(netflow, "flow-retention", "Flow wombatkeep",
        heading_path: ["NetFlow collection", "Flow wombatkeep"],
        position: 3,
        body: "Records are kept for thirty days by default."
      ),
      page(snmp, "SNMP polling",
        body: "Poll interface counters with SNMP v3.",
        placements: [%{"path" => ["Data sources", "SNMP"], "order" => 1}]
      ),
      page(glossary, "Glossary", body: "Terms used across the product docs.")
    ]

    path = write_bundle!(tmp_dir, source, chunks)
    assert {:ok, ^source, :loaded} = BundleLoader.load(path)

    %{
      source: source,
      chunks: chunks,
      netflow: netflow,
      snmp: snmp,
      glossary: glossary,
      tmp_dir: tmp_dir
    }
  end

  describe "search/2" do
    test "returns ranked hits whose node IDs read back", %{netflow: netflow, source: source} do
      assert {:ok, [first | _] = hits} = Docs.search("quokkaflow collector port")

      assert %{node_id: node_id, source: ^source, url: url, score: score, text: text} = first
      assert node_id == "#{netflow}#collector-ports"
      assert url == node_id
      assert score > 0
      assert text =~ "UDP port 2055"
      assert first.heading_path == ["NetFlow collection", "Collector ports"]
      assert Enum.all?(hits, &(&1.source == source))

      assert {:ok, %{node_id: ^node_id, text: section_text}} = Docs.read_section(node_id)
      assert section_text =~ "UDP port 2055"
    end

    test "searches every installed source", %{tmp_dir: tmp_dir, source: source, netflow: netflow} do
      portal = unique_source("developer-portal")
      sdk = "https://developer.example.test/#{portal}/plugins/flows"

      chunks = [
        page(sdk, "Flow plugins",
          body: "Write a plugin that enriches quokkaflow records before storage."
        )
      ]

      path = write_bundle!(tmp_dir, portal, chunks)
      assert {:ok, ^portal, :loaded} = BundleLoader.load(path)

      assert {:ok, hits} = Docs.search("quokkaflow plugin", limit: 10)
      assert [%{source: ^portal, node_id: ^sdk, url: ^sdk} | _] = hits
      assert Enum.any?(hits, &(&1.source == source and String.starts_with?(&1.node_id, netflow)))
    end

    test "finds a section whose only match is its heading", %{netflow: netflow} do
      assert {:ok, [%{node_id: node_id, title: "Flow wombatkeep"} | _]} =
               Docs.search("wombatkeep")

      assert node_id == "#{netflow}#flow-retention"
    end

    test "returns a page listed twice in the sidebar once per chunk" do
      assert {:ok, hits} = Docs.search("quokkaflow", limit: 10)
      node_ids = Enum.map(hits, & &1.node_id)
      assert node_ids == Enum.uniq(node_ids)
    end

    test "caps ordinary hits at 2,000 characters", %{tmp_dir: tmp_dir} do
      source = unique_source()
      url = "https://docs.example.test/#{source}/docs/long"
      body = String.duplicate("zebrafinch telemetry ", 200)
      path = write_bundle!(tmp_dir, source, [page(url, "Long page", body: body)])
      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      assert {:ok, [%{text: text}]} = Docs.search("zebrafinch")
      assert String.length(text) == 2_000
      assert String.starts_with?(body, text)
    end

    test "rejects over-long queries, empty queries and limits above 10" do
      assert {:error, {:invalid_argument, :query, _}} = Docs.search(String.duplicate("a", 501))
      assert {:error, {:invalid_argument, :query, _}} = Docs.search("   ")
      assert {:error, {:invalid_argument, :limit, _}} = Docs.search("quokkaflow", limit: 11)
      assert {:error, {:invalid_argument, :limit, _}} = Docs.search("quokkaflow", limit: 0)
      assert {:error, {:invalid_argument, :expand, _}} = Docs.search("quokkaflow", expand: :page)
      assert {:error, {:invalid_argument, :expand, _}} = Docs.search("quokkaflow", expand: "none")
      assert {:ok, _hits} = Docs.search(String.duplicate("a", 500))
    end

    test "matches any part of a hyphenated term", %{netflow: netflow} do
      assert {:ok, [%{node_id: node_id} | _]} = Docs.search("wombatkeep-policy")
      assert node_id == "#{netflow}#flow-retention"
    end

    test "returns nothing for a query with no indexed words" do
      assert {:ok, []} = Docs.search("the of and")
    end
  end

  describe "search/2 with expand: :section" do
    test "returns a section once when two hits fall under the same heading", %{netflow: netflow} do
      # The ports section and its firewall subsection both match.
      assert {:ok, ordinary} = Docs.search("UDP 2055", limit: 10)
      ordinary_ids = MapSet.new(ordinary, & &1.node_id)
      assert MapSet.member?(ordinary_ids, "#{netflow}#collector-ports")
      assert MapSet.member?(ordinary_ids, "#{netflow}#firewall-rules")

      assert {:ok, [section]} = Docs.search("UDP 2055", limit: 10, expand: :section)

      assert %{node_id: node_id, url: url, title: "Collector ports", text: text} = section
      assert node_id == "#{netflow}#collector-ports"
      assert url == node_id
      assert text =~ "listens on UDP port 2055"
      assert text =~ "### Firewall rules"
      assert text =~ "Open UDP 2055 on every firewall"
    end

    test "returns a 3,000-character section whole, and caps sections at 4,000", %{
      tmp_dir: tmp_dir
    } do
      source = unique_source()
      url = "https://docs.example.test/#{source}/docs/big"
      first = String.duplicate("a", 1_490)
      second = String.duplicate("b", 1_490)

      chunks = [
        page(url, "Big page"),
        section(url, "setup", "Setup",
          heading_path: ["Big page", "Setup"],
          position: 1,
          body: "pelicanstep " <> first
        ),
        section(url, "setup", "Setup",
          heading_path: ["Big page", "Setup"],
          position: 1,
          segment: 2,
          body: second
        ),
        section(url, "tuning", "Tuning",
          heading_path: ["Big page", "Tuning"],
          position: 2,
          body: "heronstep " <> String.duplicate("cc ", 1_400)
        ),
        section(url, "tuning", "Tuning",
          heading_path: ["Big page", "Tuning"],
          position: 2,
          segment: 2,
          body: String.duplicate("dd ", 300)
        )
      ]

      path = write_bundle!(tmp_dir, source, chunks)
      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      assert {:ok, [%{text: whole}]} = Docs.search("pelicanstep", expand: :section)
      assert whole == "pelicanstep " <> first <> "\n\n" <> second
      assert String.length(whole) > 2_000

      assert {:ok, [%{text: capped}]} = Docs.search("heronstep", expand: :section)
      assert String.length(capped) == 4_000
      assert String.starts_with?(capped, "heronstep ")
    end
  end

  describe "outline/1" do
    test "shows a page under each sidebar placement with the same node ID",
         %{source: source, netflow: netflow, snmp: snmp, glossary: glossary} do
      assert {:ok, %{type: "source", source: ^source, children: children}} = Docs.outline(source)

      assert [
               %{
                 type: "category",
                 label: "Data sources",
                 children: [
                   %{type: "page", node_id: ^snmp, label: "SNMP"},
                   %{type: "page", node_id: ^netflow, label: "NetFlow", has_children: true}
                 ]
               },
               %{
                 type: "category",
                 label: "Guides",
                 children: [
                   %{
                     type: "category",
                     label: "Flows",
                     children: [
                       %{type: "page", node_id: ^netflow, summary: "Collect quokkaflow records."}
                     ]
                   }
                 ]
               },
               %{type: "page", node_id: ^glossary, title: "Glossary", has_children: false}
             ] = children

      refute inspect(children) =~ "UDP port 2055"
    end

    test "returns a page's headings without bodies", %{netflow: netflow} do
      ports = "#{netflow}#collector-ports"
      firewall = "#{netflow}#firewall-rules"
      retention = "#{netflow}#flow-retention"

      assert {:ok,
              %{
                type: "page",
                node_id: ^netflow,
                url: ^netflow,
                children: [
                  %{
                    type: "section",
                    node_id: ^ports,
                    children: [%{node_id: ^firewall, children: []}]
                  },
                  %{type: "section", node_id: ^retention, children: []}
                ]
              } = outline} = Docs.outline(netflow)

      refute inspect(outline) =~ "UDP port 2055"
    end

    test "makes a category's linked doc the category's own page", %{tmp_dir: tmp_dir} do
      source = unique_source()
      overview = "https://docs.example.test/#{source}/docs/data-sources"
      snmp = "https://docs.example.test/#{source}/docs/snmp"

      chunks = [
        page(overview, "Data sources overview",
          summary: "Every way data gets in.",
          placements: [%{"path" => ["Data sources"], "order" => 1}]
        ),
        page(snmp, "SNMP polling",
          placements: [%{"path" => ["Data sources", "SNMP"], "order" => 2}]
        )
      ]

      path = write_bundle!(tmp_dir, source, chunks)
      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      assert {:ok,
              %{
                children: [
                  %{
                    type: "category",
                    label: "Data sources",
                    node_id: ^overview,
                    url: ^overview,
                    summary: "Every way data gets in.",
                    children: [%{type: "page", node_id: ^snmp}]
                  }
                ]
              }} = Docs.outline(source)
    end

    test "reports unknown ids and rejects empty ones" do
      assert {:error, :not_found} = Docs.outline("https://docs.example.test/missing")
      assert {:error, {:invalid_argument, :node_id, _}} = Docs.outline("")
    end
  end

  describe "read_section/1" do
    test "returns a node with its descendants' text and published URL", %{netflow: netflow} do
      node_id = "#{netflow}#collector-ports"

      assert {:ok,
              %{
                node_id: ^node_id,
                url: ^node_id,
                title: "Collector ports",
                text: text,
                truncated: false,
                omitted_node_ids: []
              }} = Docs.read_section(node_id)

      assert text ==
               "The quokkaflow collector listens on UDP port 2055 for exports.\n\n" <>
                 "### Firewall rules\n\n" <>
                 "Open UDP 2055 on every firewall between the routers and the quokkaflow collector."
    end

    test "truncates past 8,000 characters and lists the omitted children", %{tmp_dir: tmp_dir} do
      source = unique_source()
      url = "https://docs.example.test/#{source}/docs/huge"

      chunks = [
        page(url, "Huge page", body: "Intro."),
        section(url, "one", "One",
          heading_path: ["Huge page", "One"],
          position: 1,
          body: String.duplicate("one ", 1_250)
        ),
        section(url, "two", "Two",
          heading_path: ["Huge page", "Two"],
          position: 2,
          body: String.duplicate("two ", 1_250)
        ),
        section(url, "three", "Three",
          heading_path: ["Huge page", "Three"],
          position: 3,
          body: "Short."
        )
      ]

      path = write_bundle!(tmp_dir, source, chunks)
      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      assert {:ok, %{text: text, truncated: true, omitted_node_ids: omitted}} =
               Docs.read_section(url)

      assert String.length(text) == 8_000
      assert text =~ "## One"
      assert omitted == ["#{url}#two", "#{url}#three"]
    end

    test "opens a hit whose published URL is longer than 2,048 characters", %{tmp_dir: tmp_dir} do
      source = unique_source()
      url = "https://docs.example.test/#{source}/docs/" <> String.duplicate("long-", 420)

      path =
        write_bundle!(tmp_dir, source, [page(url, "Long URL", body: "ibisword")],
          file: "long.tar"
        )

      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      assert {:ok, [%{node_id: node_id}]} = Docs.search("ibisword")
      assert {:ok, %{node_id: ^url, text: "ibisword"}} = Docs.read_section(node_id)
      assert {:ok, %{node_id: ^url}} = Docs.outline(node_id)
    end

    test "reports unknown nodes" do
      assert {:error, :not_found} = Docs.read_section("https://docs.example.test/missing#nothing")
    end
  end

  describe "BundleLoader.load/1" do
    test "skips a bundle whose checksum is already stored and updates its version",
         %{source: source, chunks: chunks, tmp_dir: tmp_dir, snmp: snmp} do
      Repo.query!(
        "UPDATE platform.doc_bundles SET loaded_at = '2026-01-02T03:04:05Z' WHERE source = $1",
        [source]
      )

      path = write_bundle!(tmp_dir, source, chunks, version: "1.0.1", file: "again.tar")

      assert {:ok, ^source, :unchanged} = BundleLoader.load(path)

      assert %{version: "1.0.1", chunk_count: 6, loaded_at: loaded_at} =
               Enum.find(Docs.health().bundles, &(&1.source == source))

      assert DateTime.truncate(loaded_at, :second) == ~U[2026-01-02 03:04:05Z]
      assert {:ok, %{node_id: ^snmp}} = Docs.read_section(snmp)
    end

    test "keeps embeddings of unchanged chunks, clears changed ones and deletes removed keys",
         %{source: source, tmp_dir: tmp_dir, netflow: netflow, snmp: snmp} do
      Repo.query!(
        """
        UPDATE platform.doc_chunks
        SET embedding = array_fill(0.5::real, ARRAY[1024])::vector, embedding_model = 'test-model'
        WHERE source = $1
        """,
        [source]
      )

      retention_id = "#{netflow}#flow-retention"

      chunks =
        source
        |> current_chunks()
        |> Enum.reject(&(&1["node_id"] == snmp))
        |> Enum.map(fn
          %{"node_id" => ^retention_id} = chunk ->
            %{chunk | "body" => "Records are kept for ninety days.", "content_hash" => "changed"}

          chunk ->
            chunk
        end)

      path = write_bundle!(tmp_dir, source, chunks, version: "1.1.0", file: "next.tar")
      assert {:ok, ^source, :loaded} = BundleLoader.load(path)

      embedded =
        Map.new(
          Repo.query!(
            "SELECT node_id, embedding IS NOT NULL, embedding_model FROM platform.doc_chunks WHERE source = $1",
            [source]
          ).rows,
          fn [node_id, embedded?, model] -> {node_id, {embedded?, model}} end
        )

      assert embedded["#{netflow}#collector-ports"] == {true, "test-model"}
      assert embedded["#{netflow}#flow-retention"] == {false, nil}
      refute Map.has_key?(embedded, snmp)

      assert {:error, :not_found} = Docs.read_section(snmp)

      assert {:ok, %{text: "Records are kept for ninety days."}} =
               Docs.read_section("#{netflow}#flow-retention")

      assert %{version: "1.1.0", chunk_count: 5} =
               Enum.find(Docs.health().bundles, &(&1.source == source))
    end

    test "an older bundle replaces newer docs", %{
      source: source,
      tmp_dir: tmp_dir,
      glossary: glossary
    } do
      older = source |> current_chunks() |> Enum.reject(&(&1["node_id"] == glossary))
      path = write_bundle!(tmp_dir, source, older, version: "0.9.0", file: "older.tar")

      assert {:ok, ^source, :loaded} = BundleLoader.load(path)
      assert {:error, :not_found} = Docs.read_section(glossary)
      assert %{version: "0.9.0"} = Enum.find(Docs.health().bundles, &(&1.source == source))
    end

    test "a failed load leaves the previous docs searchable and records the error",
         %{source: source, tmp_dir: tmp_dir, netflow: netflow, glossary: glossary} do
      broken =
        source
        |> current_chunks()
        |> Enum.map(fn chunk ->
          chunk = Map.put(chunk, "body", "replacement text")
          if chunk["node_id"] == glossary, do: %{chunk | "position" => 3_000_000_000}, else: chunk
        end)

      path = write_bundle!(tmp_dir, source, broken, version: "2.0.0", file: "broken.tar")

      assert {:error, message} = BundleLoader.load(path)
      assert message =~ source

      assert {:ok, [%{node_id: node_id} | _]} = Docs.search("quokkaflow collector port")
      assert node_id == "#{netflow}#collector-ports"

      assert %{version: "1.0.0", last_error: error} =
               Enum.find(Docs.health().bundles, &(&1.source == source))

      assert is_binary(error) and error != ""
      assert Enum.any?(Docs.health().warnings, &(&1 =~ source))
    end

    test "refuses invalid bundles, keeps the installed docs and records why",
         %{source: source, chunks: chunks, tmp_dir: tmp_dir, netflow: netflow, snmp: snmp} do
      update = fn node_id, fun ->
        Enum.map(chunks, &if(&1["node_id"] == node_id, do: fun.(&1), else: &1))
      end

      ports = "#{netflow}#collector-ports"

      cases = [
        {chunks, %{"sha256" => String.duplicate("0", 64)}, "does not match the manifest sha256"},
        {chunks, %{"chunk_count" => 2}, "chunk_count 2 does not match 6 chunks"},
        {chunks, %{"format" => 2}, "unsupported bundle format 2"},
        {chunks, %{"version" => 3}, "invalid version"},
        {chunks ++ [hd(chunks)], %{}, "chunk keys are not unique"},
        {["not an object" | chunks], %{}, "not a JSON object"},
        {update.(snmp, &Map.delete(&1, "sidebar_placements")), %{}, "invalid sidebar_placements"},
        {update.(snmp, &%{&1 | "sidebar_placements" => [%{"path" => ["SNMP"]}]}), %{},
         "invalid sidebar_placements"},
        {update.(snmp, &Map.delete(&1, "summary")), %{}, "invalid summary"},
        {update.(snmp, &%{&1 | "chunk_key" => "#{snmp}#:first"}), %{}, "invalid chunk_key"},
        {update.(snmp, &%{&1 | "heading_path" => "SNMP"}), %{}, "invalid heading_path"},
        {update.(snmp, &%{&1 | "body" => nil}), %{}, "invalid body"},
        {update.(snmp, &%{&1 | "position" => "0"}), %{}, "invalid position"},
        {update.(ports, &%{&1 | "parent_id" => "#{netflow}#firewall-rules"}), %{},
         "no parent node before it"},
        {update.(ports, &%{&1 | "parent_id" => "#{netflow}#missing"}), %{},
         "no parent node before it"}
      ]

      for {bad_chunks, overrides, expected} <- cases do
        path =
          write_bundle!(tmp_dir, source, bad_chunks,
            manifest_overrides: overrides,
            file: "refused.tar"
          )

        assert {:error, message} = BundleLoader.load(path)
        assert message =~ expected

        assert %{version: "1.0.0", chunk_count: 6, last_error: last_error} =
                 Enum.find(Docs.health().bundles, &(&1.source == source))

        assert last_error =~ expected
        assert {:ok, %{text: "Poll interface counters with SNMP v3."}} = Docs.read_section(snmp)
      end

      path = write_bundle!(tmp_dir, source, chunks, file: "recovered.tar")
      assert {:ok, ^source, :unchanged} = BundleLoader.load(path)
      assert %{last_error: nil} = Enum.find(Docs.health().bundles, &(&1.source == source))
    end
  end

  defp current_chunks(source) do
    %{rows: rows, columns: columns} =
      Repo.query!(
        """
        SELECT chunk_key, url, title, heading_path, body, content_hash, node_id, parent_id,
               position, sidebar_placements, summary
        FROM platform.doc_chunks WHERE source = $1 ORDER BY chunk_key
        """,
        [source]
      )

    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end
end
