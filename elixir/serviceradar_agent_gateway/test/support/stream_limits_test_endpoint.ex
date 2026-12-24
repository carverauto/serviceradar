defmodule ServiceRadarAgentGateway.TestSupport.StreamLimitsTestEndpoint do
  @moduledoc false

  use GRPC.Endpoint

  run(ServiceRadarAgentGateway.TestSupport.StreamLimitsTestServer)
end

defmodule ServiceRadarAgentGateway.TestSupport.StreamLimitsTestServer do
  @moduledoc false

  use GRPC.Server, service: Monitoring.AgentGatewayService.Service

  # Answers every control message, so a client can count what arrived.
  def control_stream(request_stream, stream) do
    Enum.each(request_stream, fn %Monitoring.ControlStreamRequest{} ->
      GRPC.Server.send_reply(stream, %Monitoring.ControlStreamResponse{})
    end)
  end

  def hello(%Monitoring.AgentHelloRequest{}, _stream), do: %Monitoring.AgentHelloResponse{accepted: true}
end
