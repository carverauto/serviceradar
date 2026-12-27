defmodule ServiceRadar.NetworkDiscovery.MapperMikrotikControllerTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.MapperCompiler
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.Repo

  @tag :integration
  setup do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  @tag :integration
  test "normalizes host-only controller URL to RouterOS REST endpoint" do
    actor = SystemActor.system(:mapper_mikrotik_controller_test)
    {:ok, job} = create_job(actor)

    {:ok, controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(:create, %{
        mapper_job_id: job.id,
        name: "chr-demo",
        base_url: "https://192.168.88.1",
        username: "admin",
        password: "secret"
      })
      |> Ash.create(actor: actor)

    assert controller.base_url == "https://192.168.88.1/rest"
  end

  @tag :integration
  test "rejects non-rest paths for controller URL" do
    actor = SystemActor.system(:mapper_mikrotik_controller_test)
    {:ok, job} = create_job(actor)

    {:error, %Ash.Error.Invalid{errors: errors}} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(:create, %{
        mapper_job_id: job.id,
        name: "chr-demo",
        base_url: "https://192.168.88.1/api",
        username: "admin",
        password: "secret"
      })
      |> Ash.create(actor: actor)

    assert Enum.any?(errors, fn error ->
             error.field == :base_url and
               String.contains?(error.message, "/rest")
           end)
  end

  # A RouterOS password may begin or end with whitespace; storing anything else
  # fails the login. The UniFi API key shares this secret field definition.
  @tag :integration
  test "stores the username and password byte-for-byte" do
    actor = SystemActor.system(:mapper_mikrotik_controller_test)
    {:ok, job} = create_job(actor)
    username = " example-admin "
    password = "\texample secret pw  "

    {:ok, controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(:create, %{
        mapper_job_id: job.id,
        base_url: "https://192.0.2.10",
        username: username,
        password: password
      })
      |> Ash.create(actor: actor)

    reloaded = Ash.get!(MapperMikrotikController, controller.id, actor: actor)
    assert reloaded.username == username
    assert reloaded.password == password
  end

  # Bindings from before the reference was checked are still in the database.
  @tag :integration
  test "delivers a MikroTik credential and never another kind of credential" do
    actor = SystemActor.system(:mapper_mikrotik_controller_test)
    partition = "example-#{Ash.UUID.generate()}"

    for {name, provider, kind} <- [
          {"MikroTik", "mikrotik", :username_password},
          {"Other", "example-api", :api_token}
        ] do
      {:ok, job} = create_job(actor, %{partition: partition, discovery_mode: :api})

      secret =
        Ash.create!(
          NetworkCredentialSecret,
          %{
            name: "#{name} #{partition}",
            provider: provider,
            credential_kind: kind,
            secret_payload: "example-#{provider}-payload"
          },
          action: :create,
          actor: actor
        )

      controller =
        Ash.create!(
          MapperMikrotikController,
          %{
            mapper_job_id: job.id,
            name: name,
            base_url: "https://192.0.2.10",
            username: "example"
          },
          action: :create,
          actor: actor
        )

      Repo.query!(
        "UPDATE platform.mapper_mikrotik_controllers SET credential_secret_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(secret.id), Ecto.UUID.dump!(controller.id)]
      )
    end

    assert {:ok, config} = MapperCompiler.compile(partition, nil, actor: actor)

    assert Map.new(config["mikrotik_apis"], &{&1["name"], &1["password"]}) == %{
             "MikroTik" => "example-mikrotik-payload",
             "Other" => ""
           }
  end

  defp create_job(actor, attrs \\ %{}) do
    MapperJob
    |> Ash.Changeset.for_create(
      :create,
      Map.put(attrs, :name, "job-#{Ash.UUID.generate()}"),
      actor: actor
    )
    |> Ash.create(actor: actor)
  end
end
