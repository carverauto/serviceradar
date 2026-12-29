defmodule ServiceRadarCoreElx.ProductionConfigCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      import ServiceRadarCoreElx.ProductionConfigCase, only: [with_env: 2]

      @runtime_config Path.expand("../../config/runtime.exs", __DIR__)
      defp read_prod_config, do: Config.Reader.read!(@runtime_config, env: :prod)
    end
  end

  # The minimum env a prod evaluation requires; AshOban scheduler expansion is
  # skipped because it walks every Ash domain, while the workers under test are
  # scheduled through the explicit cron entries.
  @stub_env %{
    "CLOAK_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
    "DATABASE_URL" => "ecto://user:pass@localhost/serviceradar_config_guard_test",
    "SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED" => "false"
  }

  setup do
    previous = Map.new(@stub_env, fn {name, _value} -> {name, System.get_env(name)} end)
    Enum.each(@stub_env, fn {name, value} -> System.put_env(name, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  def with_env(name, value) do
    previous = System.get_env(name)

    case value do
      nil -> System.delete_env(name)
      _ -> System.put_env(name, value)
    end

    on_exit(fn ->
      case previous do
        nil -> System.delete_env(name)
        _ -> System.put_env(name, previous)
      end
    end)
  end
end
