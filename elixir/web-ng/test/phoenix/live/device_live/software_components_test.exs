defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareListComponents
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwarePackageComponents
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareVulnerabilityComponents

  @moduletag :db_free

  test "separates affected package fields in markup and plain text under each vulnerability" do
    software = %{
      counts: %{updates: %{packages: 0, exploited: 0}},
      vulnerability_counts: %{total: 1, exploited: 0, exploited_without_fix: 0},
      details: nil,
      lists: %{
        updates: %{rows: [], total: 0, page: 1},
        vulnerabilities: %{
          page: 1,
          total: 1,
          rows: [
            %{
              id: "CVE-2099-0100",
              severity: "high",
              score: 7.5,
              exploited: false,
              list: :updates,
              title: "Example vulnerability",
              url: nil,
              packages: [
                %{
                  name: "curl",
                  installed_version: "7.88.1-10",
                  fixed_version: "7.88.1-11",
                  list: :updates,
                  unconfirmed: false
                },
                %{
                  name: "libcurl3-gnutls",
                  installed_version: "7.88.1-10",
                  fixed_version: nil,
                  list: :possible,
                  unconfirmed: true
                }
              ]
            }
          ]
        }
      }
    }

    rows =
      (&SoftwareVulnerabilityComponents.vulnerable_packages/1)
      |> render_component(
        software: software,
        timezone: "Etc/UTC"
      )
      |> live_view_render_html()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#software-vulnerabilities-CVE-2099-0100 > ul > li")

    assert Enum.map(rows, fn row ->
             {
               child_text(row, ~s([data-testid="package-name"])),
               child_text(row, ~s([data-testid="package-version"])),
               child_text(row, ~s([data-testid="package-fix"]))
             }
           end) == [
             {"curl", "7.88.1-10", "Fixed in 7.88.1-11."},
             {"libcurl3-gnutls", "7.88.1-10", "No fix yet. Not certain. The latest check could not confirm this."}
           ]

    assert Enum.map(rows, &normalize_text/1) == [
             "curl — 7.88.1-10 — Fixed in 7.88.1-11.",
             "libcurl3-gnutls — 7.88.1-10 — No fix yet. Not certain. The latest check could not confirm this."
           ]
  end

  test "separates columns and status notes in update rows, installed package rows, and expanded vulnerability lists" do
    update_software = %{
      counts: %{updates: %{packages: 1, exploited: 1}},
      vulnerability_counts: %{total: 0, exploited: 0, exploited_without_fix: 0},
      details: nil,
      lists: %{
        updates: %{
          page: 1,
          total: 1,
          rows: [
            %{
              package_ref: "pkg-1",
              name: "quartz",
              installed_version: "2.0-1",
              fixed_versions: ["2.0-10"],
              severity: "medium",
              exploited: true,
              count: 2,
              without_fix: 0
            }
          ]
        },
        vulnerabilities: %{rows: [], total: 0, page: 1}
      }
    }

    update_doc =
      (&SoftwareVulnerabilityComponents.vulnerable_packages/1)
      |> render_component(
        software: update_software,
        timezone: "Etc/UTC"
      )
      |> live_view_render_html()
      |> LazyHTML.from_fragment()

    assert update_doc
           |> LazyHTML.query("#software-updates > ul > li > button > span > span:first-child")
           |> Enum.map(&normalize_text/1) == ["quartz"]

    assert update_doc
           |> LazyHTML.query("#software-updates-pkg-1 > button")
           |> normalize_text() ==
             "quartz — 2.0-1 → update to 2.0-10 — Medium — Actively exploited — 2 vulnerabilities"

    package_software = %{
      package_count: 2,
      sources: [{"dpkg", 2}],
      has_results: true,
      details: nil,
      lists: %{
        packages: %{
          page: 1,
          total: 2,
          rows: [
            %{
              id: "row-1",
              endpoint_package_ref: "pkg-1",
              name: "quartz",
              version: "2.0-1",
              package_manager: "dpkg",
              vulnerable: %{list: :updates, severity: "high"},
              checked: true,
              architecture: nil,
              supplier: nil,
              license: nil,
              purl_canonical: nil,
              agent_id: nil,
              inserted_at: nil
            },
            %{
              id: "row-2",
              endpoint_package_ref: "pkg-2",
              name: "meadow",
              version: "1.0-1",
              package_manager: "dpkg",
              vulnerable: nil,
              checked: false,
              architecture: nil,
              supplier: nil,
              license: nil,
              purl_canonical: nil,
              agent_id: nil,
              inserted_at: nil
            }
          ]
        }
      }
    }

    package_doc =
      (&SoftwarePackageComponents.package_list/1)
      |> render_component(
        software: package_software,
        filter: %{name: nil, source: nil, vulnerable: false},
        timezone: "Etc/UTC"
      )
      |> live_view_render_html()
      |> LazyHTML.from_fragment()

    assert package_doc
           |> LazyHTML.query("#software-packages > ul > li > button > span > span:first-child")
           |> Enum.map(&normalize_text/1) == ["quartz", "meadow"]

    assert package_doc
           |> LazyHTML.query("#software-packages > ul > li > button")
           |> Enum.map(&normalize_text/1) == [
             "quartz — 2.0-1 — dpkg — High — Update available",
             "meadow — 1.0-1 — dpkg — Not checked"
           ]

    details = %{
      page: 1,
      total: 1,
      rows: [
        %{
          id: "CVE-2099-0200",
          severity: "high",
          score: nil,
          exploited: false,
          list: :no_fix,
          title: "Unconfirmed issue",
          url: nil,
          fixed_version: nil,
          unconfirmed: true
        }
      ]
    }

    fix_note =
      (&SoftwareListComponents.vulnerability_list/1)
      |> render_component(details: details)
      |> live_view_render_html()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#software-vulnerability-CVE-2099-0200 > p:last-child")

    assert normalize_text(fix_note) == "No fix available yet. The latest check could not confirm this."
  end

  test "names the catalogs and data sources of a vulnerability, its EPSS and packages of unknown origin" do
    vulnerability = %{
      id: "CVE-2099-0300",
      severity: "high",
      score: 8.1,
      exploited: true,
      exploited_sources: [%{"source" => "vulncheck-kev", "added_on" => "2099-01-01"}],
      sources: ["vulncheck-cpe", "example-os"],
      epss_score: 0.12345,
      list: :updates,
      title: "Example exploited vulnerability",
      url: nil
    }

    details = %{
      page: 1,
      total: 1,
      rows: [Map.merge(vulnerability, %{fixed_version: "1.1", unconfirmed: false, origin_unknown: true})]
    }

    package_html =
      (&SoftwareListComponents.vulnerability_list/1)
      |> render_component(details: details)
      |> live_view_render_html()

    software = %{
      counts: %{updates: %{packages: 0, exploited: 0}},
      vulnerability_counts: %{total: 1, exploited: 1, exploited_without_fix: 0},
      details: nil,
      lists: %{
        updates: %{rows: [], total: 0, page: 1},
        vulnerabilities: %{
          page: 1,
          total: 1,
          rows: [
            Map.put(vulnerability, :packages, [
              %{
                name: "quartz",
                installed_version: "1.0",
                fixed_version: "1.1",
                list: :updates,
                unconfirmed: false,
                origin_unknown: true
              }
            ])
          ]
        }
      }
    }

    device_html =
      (&SoftwareVulnerabilityComponents.vulnerable_packages/1)
      |> render_component(software: software, timezone: "Etc/UTC")
      |> live_view_render_html()

    for html <- [package_html, device_html] do
      assert html =~ ~s(data-source="vulncheck-kev")
      assert html =~ "added 2099-01-01"
      assert html =~ ~s(data-source="vulncheck-cpe")
      refute html =~ ~s(data-source="example-os")
      assert html =~ "/images/vendors/vulncheck.svg"
      assert html =~ "EPSS 12.3%"
      assert html =~ "Origin unknown"
    end
  end

  test "links a vulnerability ID only to a web address with a host" do
    urls = %{
      "CVE-2099-0401" => "https://advisories.example.com/CVE-2099-0401",
      "CVE-2099-0402" => "http://advisories.example.com/CVE-2099-0402",
      "CVE-2099-0403" => "javascript:void(0)",
      "CVE-2099-0404" => "https:///CVE-2099-0404",
      "CVE-2099-0405" => "https://bad host.example.com/CVE-2099-0405",
      "CVE-2099-0406" => nil
    }

    rows =
      for {id, url} <- urls do
        %{
          id: id,
          severity: "high",
          score: nil,
          exploited: false,
          list: :no_fix,
          title: "Example vulnerability",
          url: url,
          fixed_version: nil,
          unconfirmed: false
        }
      end

    document =
      (&SoftwareListComponents.vulnerability_list/1)
      |> render_component(details: %{page: 1, total: length(rows), rows: rows})
      |> LazyHTML.from_fragment()

    links =
      Map.new(urls, fn {id, _url} ->
        row = LazyHTML.query(document, "#software-vulnerability-#{id}")
        assert normalize_text(row) =~ id
        {id, row |> LazyHTML.query("a") |> LazyHTML.attribute("href")}
      end)

    assert links == %{
             "CVE-2099-0401" => ["https://advisories.example.com/CVE-2099-0401"],
             "CVE-2099-0402" => ["http://advisories.example.com/CVE-2099-0402"],
             "CVE-2099-0403" => [],
             "CVE-2099-0404" => [],
             "CVE-2099-0405" => [],
             "CVE-2099-0406" => []
           }
  end

  # Matches Phoenix.LiveViewTest.render/1, which serializes the DOM with
  # skip_whitespace_nodes: true.
  defp live_view_render_html(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.to_html(skip_whitespace_nodes: true)
  end

  defp child_text(node, selector), do: node |> LazyHTML.query(selector) |> normalize_text()

  defp normalize_text(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()
end
