defmodule ServiceRadarWebNG.CollectorEnrollmentListener do
  @moduledoc """
  Starts the internal HTTPS listener for workload-attested collector enrollment
  and mTLS certificate renewal.

  Unlike the public HTTP endpoint behind Envoy Gateway, this listener terminates
  TLS directly with optional client certificates (`verify: :verify_peer`,
  `fail_if_no_peer_cert: false`):

  - `POST /api/collectors/enroll/attested` authenticates via Kubernetes
    `TokenReview` JWT or bootstrap token and does not require a client cert.
  - `POST /api/collectors/renew` requires a CA-verified peer client certificate
    delivered via `Plug.Conn.get_peer_data/1`.
  """

  alias ServiceRadarWebNGWeb.CollectorEnrollmentRouter

  @default_port 4004

  def child_spec(opts) do
    config = load!(opts)

    Supervisor.child_spec(
      {Bandit,
       plug: CollectorEnrollmentRouter,
       scheme: :https,
       ip: {0, 0, 0, 0},
       port: config.port,
       certfile: config.cert_file,
       keyfile: config.key_file,
       thousand_island_options: [
         transport_options: [
           cacertfile: config.ca_file,
           verify: :verify_peer,
           fail_if_no_peer_cert: false,
           versions: [:"tlsv1.3", :"tlsv1.2"]
         ]
       ]},
      id: __MODULE__
    )
  end

  defp load!(opts) do
    cert_file = Keyword.get(opts, :cert_file)
    key_file = Keyword.get(opts, :key_file)
    ca_file = Keyword.get(opts, :ca_file)
    port = Keyword.get(opts, :port, @default_port)

    with true <- absolute_path?(cert_file),
         true <- absolute_path?(key_file),
         true <- absolute_path?(ca_file),
         true <- valid_port?(port) do
      %{cert_file: cert_file, key_file: key_file, ca_file: ca_file, port: port}
    else
      _ -> raise ArgumentError, "invalid collector enrollment listener configuration"
    end
  end

  defp absolute_path?(value) when is_binary(value) do
    byte_size(value) in 1..4096 and
      String.valid?(value) and
      not String.contains?(value, [<<0>>, "\r", "\n"]) and
      Path.type(value) == :absolute
  end

  defp absolute_path?(_), do: false

  defp valid_port?(port) when is_integer(port), do: port >= 0 and port <= 65_535
  defp valid_port?(_), do: false
end
