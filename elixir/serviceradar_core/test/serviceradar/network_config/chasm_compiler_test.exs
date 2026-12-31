defmodule ServiceRadar.NetworkConfig.ChasmCompilerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.ChasmCompiler

  test "compiles parameterized command script to C_SEQUENCE FSM with secret split" do
    template = """
    interface $iface
     description $desc
     neighbor 192.0.2.2 password $bgp_key
    """

    vars = [
      %{"name" => "iface", "type" => "string", "required" => true},
      %{"name" => "desc", "type" => "string", "required" => true},
      %{"name" => "bgp_key", "type" => "string", "required" => true, "secret" => true}
    ]

    assert {:ok, compiled} =
             ChasmCompiler.compile_script(
               template,
               vars,
               "cisco_ios",
               %{
                 "iface" => "GigabitEthernet0/1",
                 "desc" => "Transit",
                 "bgp_key" => "synth-secret-key"
               },
               name: "set-uplink"
             )

    assert compiled.variables == %{"iface" => "GigabitEthernet0/1", "desc" => "Transit"}
    assert compiled.secret_variables == %{"bgp_key" => "synth-secret-key"}

    decoded = Jason.decode!(compiled.fsm_json)
    assert [%{"mode" => "C_SEQUENCE", "case" => cases}] = decoded["state"]
    assert Enum.any?(cases, &String.contains?(&1["send"] || "", "{{{V.iface.Value}}}"))
    assert Enum.any?(cases, &String.contains?(&1["send"] || "", "{{{V.bgp_key.Value}}}"))

    # Secret variable values are never embedded verbatim into compiled FSM JSON.
    refute String.contains?(compiled.fsm_json, "synth-secret-key")

    assert Enum.any?(
             decoded["parameters"]["variable"],
             &(&1["name"] == "bgp_key" and &1["secret"] == true and &1["value"] == "")
           )
  end

  test "rejects missing required variable and invalid CIDR/IPv4 types" do
    vars = [
      %{"name" => "peer_ip", "type" => "ipv4", "required" => true},
      %{"name" => "prefix", "type" => "cidr", "required" => true}
    ]

    assert {:error, errs} =
             ChasmCompiler.validate_and_split_variables(vars, %{
               "peer_ip" => "not-an-ip",
               "prefix" => "192.0.2.0/99"
             })

    assert length(errs) == 2
  end

  test "compiles diagnostic read-only show command with vendor paging disabled" do
    assert {:ok, compiled} =
             ChasmCompiler.compile_diagnostic(
               "show bgp summary",
               [],
               "juniper_junos",
               %{},
               name: "junos-bgp-summary"
             )

    decoded = Jason.decode!(compiled.fsm_json)
    [%{"mode" => "C_SEQUENCE", "case" => cases}] = decoded["state"]
    assert Enum.any?(cases, &(&1["send"] == "set cli screen-length 0\n"))
    assert Enum.any?(cases, &(&1["send"] == "show bgp summary\n"))
  end
end
