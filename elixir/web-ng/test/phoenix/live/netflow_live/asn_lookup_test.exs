defmodule ServiceRadarWebNGWeb.NetflowLive.AsnLookupTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.AsnLookup
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.View.BgpSection
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.View.FlowModal.SecurityPanel

  @moduletag :db_free

  test "falls back from ARIN 404 to RIPE Stat Whois with RIR badge and separate country" do
    http_client = fn url, _opts ->
      cond do
        String.contains?(url, "whois.arin.net") ->
          {:ok, %Req.Response{status: 404, body: ""}}

        String.contains?(url, "stat.ripe.net") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "data" => %{
                 "authorities" => ["apnic"],
                 "records" => [
                   [
                     %{"key" => "aut-num", "value" => "AS64496", "details_link" => "https://stat.ripe.net/AS64496"},
                     %{"key" => "as-name", "value" => "EXAMPLE-AP-NET"},
                     %{"key" => "org-name", "value" => "Example Telecom Pty"},
                     %{"key" => "org", "value" => "ORG-EX1-AP"},
                     %{"key" => "country", "value" => "AU"},
                     %{"key" => "descr", "value" => "Synthetic APNIC ASN"},
                     %{"key" => "created", "value" => "2021-02-01T00:00:00Z"},
                     %{"key" => "last-modified", "value" => "2026-01-10T00:00:00Z"},
                     %{"key" => "source", "value" => "APNIC"}
                   ]
                 ]
               }
             }
           }}
      end
    end

    assert {:ok, data} = AsnLookup.fetch_asn_registry_data(64_496, :arin, http_client: http_client)
    assert data.source == "RIPE Stat Whois (APNIC)"
    assert data.handle == "AS64496"
    assert data.name == "EXAMPLE-AP-NET"
    assert data.org_name == "Example Telecom Pty"
    assert data.org_handle == "ORG-EX1-AP"
    assert data.country == "AU"
    assert data.comment == "Synthetic APNIC ASN"
    assert data.ref == "https://stat.ripe.net/AS64496"
  end

  test "falls back to RDAP when ARIN returns 404 and RIPE records are empty" do
    http_client = fn url, _opts ->
      cond do
        String.contains?(url, "whois.arin.net") ->
          {:ok, %Req.Response{status: 404, body: ""}}

        String.contains?(url, "stat.ripe.net") ->
          {:ok, %Req.Response{status: 200, body: %{"data" => %{"records" => []}}}}

        String.contains?(url, "rdap.org/autnum/64497") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "handle" => "AS64497",
               "name" => "EXAMPLE-RIPE-AS",
               "startAutnum" => 64_497,
               "endAutnum" => 64_497,
               "country" => "DE",
               "port43" => "whois.ripe.net",
               "events" => [
                 %{"eventAction" => "registration", "eventDate" => "2019-05-01T00:00:00Z"},
                 %{"eventAction" => "last changed", "eventDate" => "2025-11-12T08:00:00Z"}
               ],
               "remarks" => [
                 %{"description" => ["Example European carrier", "Synthetic test fixture"]}
               ],
               "entities" => [
                 %{
                   "handle" => "ORG-EX2-RIPE",
                   "roles" => ["registrant"],
                   "vcardArray" => ["vcard", [["fn", %{}, "text", "Example Carrier GmbH"]]]
                 }
               ],
               "links" => [
                 %{"rel" => "self", "href" => "https://rdap.db.ripe.net/autnum/64497"}
               ]
             }
           }}
      end
    end

    assert {:ok, data} = AsnLookup.fetch_asn_registry_data(64_497, :auto, http_client: http_client)
    assert data.source == "RDAP (RIPE)"
    assert data.handle == "AS64497"
    assert data.name == "EXAMPLE-RIPE-AS"
    assert data.range == "AS64497"
    assert data.country == "DE"
    assert data.org_name == "Example Carrier GmbH"
    assert data.org_handle == "ORG-EX2-RIPE"
    assert data.registration_date == "2019-05-01T00:00:00Z"
    assert data.update_date == "2025-11-12T08:00:00Z"
    assert data.comment == "Example European carrier | Synthetic test fixture"
    assert data.rdap_ref == "https://rdap.db.ripe.net/autnum/64497"
  end

  test "returns unified not-found copy when all registries return 404" do
    http_client = fn _url, _opts -> {:ok, %Req.Response{status: 404, body: ""}} end

    assert {:error, reason} = AsnLookup.fetch_asn_registry_data(64_498, :auto, http_client: http_client)
    assert AsnLookup.asn_error_text(reason) == "ASN not found in ARIN, RIPE, or RDAP registries."
  end

  test "honors :ripe hint ordering and normalizes RIR hints" do
    parent = self()

    http_client = fn url, _opts ->
      send(parent, {:requested, url})

      if String.contains?(url, "stat.ripe.net") do
        {:ok,
         %Req.Response{
           status: 200,
           body: %{
             "data" => %{
               "records" => [
                 [
                   %{"key" => "as-name", "value" => "EXAMPLE-LACNIC"},
                   %{"key" => "country", "value" => "BR"},
                   %{"key" => "source", "value" => "LACNIC"}
                 ]
               ]
             }
           }
         }}
      else
        {:ok, %Req.Response{status: 404, body: ""}}
      end
    end

    assert AsnLookup.normalize_rir_hint("apnic") == :ripe
    assert AsnLookup.normalize_rir_hint("rdap") == :rdap
    assert {:ok, data} = AsnLookup.fetch_asn_registry_data(64_499, :ripe, http_client: http_client)
    assert data.source == "RIPE Stat Whois (LACNIC)"
    assert data.country == "BR"
    assert_received {:requested, first_url}
    assert String.contains?(first_url, "stat.ripe.net")
  end

  test "SecurityPanel renders global ASN WHOIS / RDAP card with country and RIR badge" do
    html =
      render_component(&SecurityPanel.arin_lookup_card/1,
        arin_lookup: %{
          asn: 64_500,
          data: %{
            source: "RDAP (AFRINIC)",
            handle: "AS64500",
            name: "EXAMPLE-ZA",
            org_name: "Example Network Ltd",
            org_handle: "ORG-ZA-1",
            country: "ZA",
            range: "AS64500",
            registration_date: "2022-04-10",
            update_date: "2026-02-01",
            comment: "Synthetic peering note",
            rdap_ref: "https://rdap.example.test/autnum/64500",
            ref: "https://whois.example.test/autnum/64500"
          }
        }
      )

    assert html =~ "ASN WHOIS / RDAP lookup"
    assert html =~ "ARIN, RIPE, APNIC, LACNIC, AFRINIC"
    assert html =~ "RDAP (AFRINIC)"
    assert html =~ "country: ZA"
    assert html =~ "https://rdap.example.test/autnum/64500"
    refute html =~ "ARIN ASN lookup"
  end

  test "parse_asn accepts integers, numeric strings, and AS-prefixed strings" do
    assert AsnLookup.parse_asn(64_501) == 64_501
    assert AsnLookup.parse_asn("64501") == 64_501
    assert AsnLookup.parse_asn("AS64501") == 64_501
    assert AsnLookup.parse_asn("  as64501 ") == 64_501
    assert AsnLookup.parse_asn(0) == nil
    assert AsnLookup.parse_asn(-5) == nil
    assert AsnLookup.parse_asn("AS0") == nil
    assert AsnLookup.parse_asn("invalid") == nil
    assert AsnLookup.parse_asn(nil) == nil
  end

  test "SecurityPanel renders clickable GeoIP / ASN buttons for IpGeoEnrichmentCache fields without ipinfo" do
    doc =
      (&SecurityPanel.render/1)
      |> render_component(
        context: %{
          src_geo: %{country_iso2: "US", country_name: "United States", asn: 64_502, as_org: "Example US Net"},
          dst_geo: %{country_iso2: "JP", country_name: "Japan", asn: 64_503, as_org: "Example JP Net"},
          src_ipinfo: nil,
          dst_ipinfo: nil
        },
        arin_lookup: %{asn: 64_503, loading: true, data: nil, error: nil}
      )
      |> LazyHTML.from_fragment()

    asn_buttons = LazyHTML.query(doc, "button[type='button'][phx-click='netflow_lookup_asn']")
    assert LazyHTML.attribute(asn_buttons, "phx-value-asn") == ["64502", "64503"]
    assert LazyHTML.attribute(asn_buttons, "phx-value-rir-hint") == ["arin", "ripe"]
    assert Enum.count(LazyHTML.query(doc, "button[phx-value-asn='64503'].text-sr-brand[aria-pressed='true']")) == 1
    assert LazyHTML.text(doc) =~ "Example US Net"
    assert LazyHTML.text(doc) =~ "Example JP Net"
    assert LazyHTML.text(doc) =~ "Loading WHOIS / RDAP details for AS64503..."
  end

  test "BgpSection renders clickable AS path hop buttons wired to netflow_lookup_asn" do
    doc =
      (&BgpSection.render/1)
      |> render_component(
        flow: %{"as_path" => [64_512, 64_513, 64_514]},
        arin_lookup: %{asn: 64_513}
      )
      |> LazyHTML.from_fragment()

    asn_buttons = LazyHTML.query(doc, "button[type='button'][phx-click='netflow_lookup_asn']")
    assert LazyHTML.attribute(asn_buttons, "phx-value-asn") == ["64512", "64513", "64514"]
    assert Enum.count(LazyHTML.query(doc, "button[phx-value-asn='64513'][aria-pressed='true']")) == 1
  end
end
