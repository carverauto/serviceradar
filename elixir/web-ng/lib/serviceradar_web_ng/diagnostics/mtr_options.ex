defmodule ServiceRadarWebNG.Diagnostics.MtrOptions do
  @moduledoc """
  Protocols and execution profiles an MTR trace accepts.
  """

  @protocol_icmp "icmp"
  @protocol_udp "udp"
  @protocol_tcp "tcp"
  @execution_profile_fast "fast"
  @execution_profile_balanced "balanced"
  @execution_profile_deep "deep"

  def protocol_icmp, do: @protocol_icmp
  def protocol_udp, do: @protocol_udp
  def protocol_tcp, do: @protocol_tcp
  def protocols, do: [@protocol_icmp, @protocol_udp, @protocol_tcp]
  def execution_profile_fast, do: @execution_profile_fast
  def execution_profile_balanced, do: @execution_profile_balanced
  def execution_profile_deep, do: @execution_profile_deep
  def execution_profiles, do: [@execution_profile_fast, @execution_profile_balanced, @execution_profile_deep]
end
