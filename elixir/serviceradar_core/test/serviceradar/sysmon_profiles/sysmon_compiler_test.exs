defmodule ServiceRadar.AgentConfig.Compilers.SysmonCompilerTest do
  @moduledoc """
  Tests for the SysmonCompiler module.

  Tests config compilation, validation, and profile resolution.
  In the single-deployment architecture, tests run against the single schema
  determined by PostgreSQL search_path.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SysmonCompiler
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadar.SysmonProfiles.Targeting
  alias ServiceRadar.SysmonProfiles.Validations.ValidateCgroups

  describe "module structure" do
    test "module is loaded and defined" do
      assert Code.ensure_loaded?(SysmonCompiler)
    end

    test "implements Compiler behaviour" do
      behaviours = SysmonCompiler.__info__(:attributes)[:behaviour] || []
      assert ServiceRadar.AgentConfig.Compiler in behaviours
    end

    test "config_type returns :sysmon" do
      assert SysmonCompiler.config_type() == :sysmon
    end

    test "source_resources returns expected modules" do
      resources = SysmonCompiler.source_resources()
      assert SysmonProfile in resources
    end
  end

  describe "disabled_config/0" do
    test "returns valid config structure" do
      config = SysmonCompiler.disabled_config()

      assert config["enabled"] == false
      assert config["sample_interval"] == "10s"
      assert config["collect_cpu"] == false
      assert config["collect_memory"] == false
      assert config["collect_disk"] == false
      assert config["collect_network"] == false
      assert config["collect_processes"] == false
      assert config["process_limit"] == 0
      assert config["collect_cgroups"] == false
      assert config["cgroup_roots"] == []
      assert config["cgroup_include"] == []
      assert config["cgroup_exclude"] == []
      assert config["cgroup_limit"] == 32
      assert config["disk_paths"] == []
      assert config["disk_exclude_paths"] == []
      assert config["thresholds"] == %{}
      assert config["profile_name"] == ""
      assert config["config_source"] == "unassigned"
    end
  end

  describe "validate/1" do
    test "valid config passes validation" do
      config = SysmonCompiler.disabled_config()
      assert :ok = SysmonCompiler.validate(config)
    end

    test "config missing enabled key fails" do
      config = %{"sample_interval" => "10s"}
      assert {:error, "Config missing 'enabled' key"} = SysmonCompiler.validate(config)
    end

    test "config missing sample_interval key fails" do
      config = %{"enabled" => true}
      assert {:error, "Config missing 'sample_interval' key"} = SysmonCompiler.validate(config)
    end
  end

  describe "compile/3" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "returns default config when no profile exists" do
      {:ok, config} = SysmonCompiler.compile("default", "agent-1", [])

      assert config["enabled"] == false
      assert config["sample_interval"] == "10s"
      assert config["config_source"] == "unassigned"
    end

    @tag :integration
    test "preview and application agree on device filters and restrict the host independently" do
      actor = SystemActor.system(:test)
      cohort = "host group " <> Ecto.UUID.generate()

      [native, bundled] =
        for ip <- ["192.0.2.142", "192.0.2.143"] do
          attrs = %{
            uid: "sr:" <> Ecto.UUID.generate(),
            ip: ip,
            tags: %{"Group" => cohort},
            modified_time: DateTime.utc_now()
          }

          Device
          |> Ash.Changeset.for_create(:create, attrs, actor: actor)
          |> Ash.create!(actor: actor)
        end

      group = ~s|in:devices tags.Group:"#{cohort}"|
      target = ~s|uid:"#{native.uid}"|
      assert {:ok, 2} = Targeting.preview(group, actor)
      assert {:ok, 1} = Targeting.preview(group <> " ip:" <> native.ip, actor)
      assert {:ok, 0} = Targeting.preview(target <> " ip:" <> bundled.ip, actor)
      assert {:ok, 1} = Targeting.preview(target, actor)

      save = fn name, priority ->
        attrs = %{name: name, target_query: target, priority: priority}

        SysmonProfile
        |> Ash.Changeset.for_create(:create, attrs, actor: actor)
        |> Ash.create!(actor: actor)
      end

      profile = save.(cohort, 50)
      legacy = save.("Legacy " <> cohort, 100)
      # Simulate a row saved before Host Health rejected time-only selectors.
      assert %{num_rows: 1} =
               Repo.query!(
                 "UPDATE platform.sysmon_profiles SET target_query = $1 WHERE id = $2",
                 ["in:devices time:last_24h", Ecto.UUID.dump!(legacy.id)]
               )

      compile = fn device ->
        {:ok, config} =
          SysmonCompiler.compile("default", "test", actor: actor, device_uid: device.uid)

        config["profile_id"]
      end

      assert compile.(native) == profile.id
      refute compile.(bundled) in [profile.id, legacy.id]
      Device.mark_inactive!(native, actor: actor)
      assert {:ok, 0} = Targeting.preview(target, actor)
      refute compile.(native) == profile.id
    end

    @tag :integration
    test "returns profile config when SRQL profile matches" do
      actor = SystemActor.system(:test)
      device_uid = "sr:" <> Ecto.UUID.generate()

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: "sysmon-agent-01",
            type_id: 3,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SysmonProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Targeted Profile",
            sample_interval: "30s",
            collect_cpu: true,
            collect_memory: true,
            collect_disk: false,
            collect_network: true,
            collect_processes: true,
            process_limit: 50,
            disk_paths: ["/", "/data"],
            disk_exclude_paths: ["/var/lib/docker"],
            thresholds: %{"cpu_warning" => "75"},
            enabled: true,
            target_query: "in:devices hostname:sysmon-agent-01",
            priority: 10
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} =
        SysmonCompiler.compile("default", "agent-1", actor: actor, device_uid: device_uid)

      assert config["enabled"] == true
      assert config["sample_interval"] == "30s"
      assert config["collect_disk"] == false
      assert config["collect_network"] == true
      assert config["collect_processes"] == true
      assert config["process_limit"] == 50
      assert config["disk_paths"] == ["/", "/data"]
      assert config["disk_exclude_paths"] == ["/var/lib/docker"]
      assert config["thresholds"]["cpu_warning"] == "75"
      assert config["profile_id"] == profile.id
      assert config["profile_name"] == "Targeted Profile"
    end
  end

  describe "compile/3 profile resolution failures" do
    # A disabled config returned here would be cached as the device's config.
    test "returns an error, not a disabled config, when the profile read fails" do
      assert {:error, {:profile_resolution_failed, :database_unavailable}} =
               SysmonCompiler.compile("default", "agent-1",
                 actor: SystemActor.system(:test),
                 device_uid: "sr:" <> Ecto.UUID.generate(),
                 profile_resolver: fn _device_uid, _actor -> {:error, :database_unavailable} end
               )
    end
  end

  describe "compile_profile/1" do
    test "converts profile to config format" do
      profile = %SysmonProfile{
        id: "test-uuid",
        name: "Production Monitoring",
        enabled: true,
        sample_interval: "5s",
        collect_cpu: true,
        collect_memory: true,
        collect_disk: true,
        collect_network: true,
        collect_processes: true,
        process_limit: 100,
        collect_cgroups: true,
        cgroup_roots: ["/sys/fs/cgroup/system.slice"],
        cgroup_include: ["/system.slice/*.service"],
        cgroup_exclude: ["/system.slice/skip.service"],
        cgroup_limit: 64,
        disk_paths: ["/", "/var", "/home"],
        disk_exclude_paths: ["/var/lib/docker"],
        thresholds: %{
          "cpu_warning" => "70",
          "cpu_critical" => "90"
        },
        target_query: "in:devices tags.env:prod"
      }

      config = SysmonCompiler.compile_profile(profile)

      assert config["enabled"] == true
      assert config["sample_interval"] == "5s"
      assert config["collect_cpu"] == true
      assert config["collect_memory"] == true
      assert config["collect_disk"] == true
      assert config["collect_network"] == true
      assert config["collect_processes"] == true
      assert config["process_limit"] == 100
      assert config["collect_cgroups"] == true
      assert config["cgroup_roots"] == ["/sys/fs/cgroup/system.slice"]
      assert config["cgroup_include"] == ["/system.slice/*.service"]
      assert config["cgroup_exclude"] == ["/system.slice/skip.service"]
      assert config["cgroup_limit"] == 64
      assert config["disk_paths"] == ["/", "/var", "/home"]
      assert config["disk_exclude_paths"] == ["/var/lib/docker"]
      assert config["thresholds"]["cpu_warning"] == "70"
      assert config["thresholds"]["cpu_critical"] == "90"
      assert config["profile_id"] == "test-uuid"
      assert config["profile_name"] == "Production Monitoring"
      assert config["config_source"] == "remote"
    end

    test "defaults nil process limit to top 25" do
      profile = %SysmonProfile{
        id: "test-uuid",
        name: "Bounded Process Monitoring",
        enabled: true,
        sample_interval: "30s",
        collect_cpu: true,
        collect_memory: true,
        collect_disk: true,
        collect_network: false,
        collect_processes: true,
        process_limit: nil,
        disk_paths: [],
        disk_exclude_paths: [],
        thresholds: %{},
        target_query: "in:devices"
      }

      assert %{"process_limit" => 25, "collect_cgroups" => false, "cgroup_limit" => 32} =
               SysmonCompiler.compile_profile(profile)
    end
  end

  describe "ValidateCgroups" do
    test "accepts valid roots and glob patterns" do
      assert :ok =
               ValidateCgroups.validate_selectors(
                 :cgroup_roots,
                 ["/sys/fs/cgroup", "/sys/fs/cgroup/system.slice"],
                 true
               )

      assert :ok =
               ValidateCgroups.validate_selectors(
                 :cgroup_include,
                 ["/system.slice/*.service", "/user.slice/user-[0-9]*.slice"],
                 false
               )

      assert :ok =
               ValidateCgroups.validate_selectors(
                 :cgroup_exclude,
                 ["/system.slice/example.service"],
                 false
               )
    end

    test "rejects roots outside /sys/fs/cgroup, traversal, and malformed globs" do
      for bad_root <- [
            "/etc/passwd",
            "/sys/fs/cgroup2",
            "/sys/fs/cgroup/../etc",
            "/sys/fs/cgroup/system.slice/",
            "/sys/fs/cgroup//system.slice",
            "system.slice",
            "/sys/fs/cgroup/bad\0null",
            "/sys/fs/cgroup/" <> String.duplicate("a", 512)
          ] do
        assert {:error, _} = ValidateCgroups.validate_selectors(:cgroup_roots, [bad_root], true),
               inspect(bad_root)
      end

      for bad_glob <- [
            "/invalid[",
            "/invalid[]",
            "/invalid[z-a]",
            "/trailing\\",
            "relative/*.service",
            "/system.slice/.."
          ] do
        assert {:error, _} =
                 ValidateCgroups.validate_selectors(:cgroup_include, [bad_glob], false),
               inspect(bad_glob)
      end

      too_many = Enum.map(1..33, &"/sys/fs/cgroup/s#{&1}.slice")
      assert {:error, _} = ValidateCgroups.validate_selectors(:cgroup_roots, too_many, true)
    end

    test "SysmonProfile changeset enforces cgroup_limit and selector rules" do
      invalid_limit =
        Ash.Changeset.for_create(SysmonProfile, :create, %{name: "bad-limit", cgroup_limit: 129})

      refute invalid_limit.valid?

      invalid_root =
        Ash.Changeset.for_create(SysmonProfile, :create, %{
          name: "bad-root",
          collect_cgroups: true,
          cgroup_roots: ["/var/lib/docker"]
        })

      refute invalid_root.valid?

      valid =
        Ash.Changeset.for_create(SysmonProfile, :create, %{
          name: "good-cgroup",
          collect_cgroups: true,
          cgroup_roots: ["/sys/fs/cgroup/system.slice"],
          cgroup_include: ["/system.slice/*.service"],
          cgroup_exclude: ["/system.slice/noisy.service"],
          cgroup_limit: 64
        })

      assert valid.valid?
    end
  end
end
