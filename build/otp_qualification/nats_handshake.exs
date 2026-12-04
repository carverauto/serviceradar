defmodule NatsHandshake do
  @stream "QUALIFICATION"
  @subject "qualification.hybrid"

  def run do
    "29" = System.otp_release()
    "1.20.5" = System.version()
    ~c"17.1.2" = :erlang.system_info(:version)

    {:ok, _apps} = Application.ensure_all_started(:ssl)
    {:ok, _apps} = Application.ensure_all_started(:gnat)
    [{_, _, "OpenSSL 3.5.9 " <> _}] = :crypto.info_lib()

    temp = System.fetch_env!("SR_QUALIFICATION_TMP")
    broker = System.fetch_env!("SR_QUALIFICATION_BROKER")
    create_credentials(temp)

    config = Path.join(temp, "broker.conf")

    File.write!(config, """
    listen: "127.0.0.1:-1"
    jetstream { store_dir: "#{temp}/data" }
    tls {
      cert_file: "#{temp}/broker.pem"
      key_file: "#{temp}/broker.key"
      ca_file: "#{temp}/ca.pem"
      verify: true
      min_version: "1.3"
      curve_preferences: ["X25519MLKEM768"]
    }
    """)

    broker_port =
      Port.open({:spawn_executable, broker}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", config, "--ports_file_dir", temp]
      ])

    {:os_pid, os_pid} = Port.info(broker_port, :os_pid)

    try do
      ports_file = Path.join(temp, "nats-server_#{os_pid}.ports")

      port =
        eventually(fn ->
          with {:ok, json} <- File.read(ports_file),
               {:ok, %{"nats" => [uri]}} <- Jason.decode(json) do
            URI.parse(uri).port
          else
            _ -> nil
          end
        end)

      exercise_client(temp, port)
    after
      System.cmd(broker, ["--signal", "quit=#{os_pid}"], stderr_to_stdout: true)
    end
  end

  defp exercise_client(temp, port) do
    name = :otp_qualification_gnat

    tls_options = [
      verify: :verify_peer,
      server_name_indication: ~c"broker.example.test",
      cacertfile: Path.join(temp, "ca.pem"),
      certfile: Path.join(temp, "client.pem"),
      keyfile: Path.join(temp, "client.key")
    ]

    settings = %{host: "127.0.0.1", port: port, tls: true, ssl_opts: tls_options}

    {:ok, supervisor} =
      Gnat.ConnectionSupervisor.start_link(%{
        name: name,
        backoff_period: 50,
        connection_settings: [settings]
      })

    try do
      first = eventually(fn -> Process.whereis(name) end)
      check_hybrid(first)
      GenServer.stop(first, :shutdown)

      second = eventually(fn -> Process.whereis(name) end)
      false = first == second
      check_hybrid(second)

      %{"config" => %{"name" => @stream}} =
        request(second, "$JS.API.STREAM.CREATE.#{@stream}", %{
          name: @stream,
          subjects: [@subject],
          storage: "memory"
        })

      %{"stream" => @stream, "seq" => 1} = request(second, @subject, %{check: "hybrid"})

      %{"message" => %{"subject" => @subject, "data" => data}} =
        request(second, "$JS.API.STREAM.MSG.GET.#{@stream}", %{seq: 1})

      %{"check" => "hybrid"} = data |> Base.decode64!() |> Jason.decode!()

      IO.puts("Packaged Gnat negotiated X25519MLKEM768 on connect and reconnect and passed the JetStream round trip")
    after
      GenServer.stop(supervisor)
    end
  end

  defp check_hybrid(conn) do
    %{socket: socket} = :sys.get_state(conn)
    {:ok, info} = :ssl.connection_information(socket, [:protocol, :selected_group])
    :"tlsv1.3" = info[:protocol]
    :x25519mlkem768 = info[:selected_group]
  end

  defp request(conn, subject, body) do
    {:ok, %{body: response}} = Gnat.request(conn, subject, Jason.encode!(body))
    Jason.decode!(response)
  end

  defp eventually(fun, remaining \\ 100)
  defp eventually(_fun, 0), do: raise("the broker or Gnat connection did not become ready")

  defp eventually(fun, remaining) do
    case fun.() do
      nil ->
        Process.sleep(50)
        eventually(fun, remaining - 1)

      value ->
        value
    end
  end

  defp create_credentials(dir) do
    openssl!(
      dir,
      ~w[req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -subj /CN=qualification-ca -days 1 -addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.pem]
    )

    for {name, usage} <- [{"broker", "serverAuth"}, {"client", "clientAuth"}] do
      openssl!(
        dir,
        ~w[req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -subj /CN=#{name}.example.test -keyout #{name}.key -out #{name}.csr]
      )

      File.write!(
        Path.join(dir, "#{name}.ext"),
        "extendedKeyUsage=#{usage}\nsubjectAltName=DNS:#{name}.example.test\n"
      )

      openssl!(
        dir,
        ~w[x509 -req -in #{name}.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile #{name}.ext -out #{name}.pem]
      )
    end
  end

  defp openssl!(dir, args) do
    case System.cmd("openssl", args, cd: dir, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> raise "OpenSSL exited with #{status}: #{output}"
    end
  end
end

NatsHandshake.run()
