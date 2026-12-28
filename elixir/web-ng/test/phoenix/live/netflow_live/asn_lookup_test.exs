defmodule ServiceRadarWebNGWeb.NetflowLive.AsnLookupTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.AsnLookup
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
end
