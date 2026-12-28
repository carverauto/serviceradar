defmodule ServiceRadar.BootConfig.Env do
  @moduledoc false

  def integer(name, default), do: parse_integer(System.get_env(name)) || default

  def parse_integer(nil), do: nil

  def parse_integer(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  def boolean(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.downcase(value) in ["1", "true", "yes", "on"]
    end
  end

  def secret(name, file_name) do
    case System.get_env(name) do
      nil -> read_file(System.get_env(file_name))
      "" -> nil
      value -> value
    end
  end

  defp read_file(path) when path in [nil, ""], do: nil
  defp read_file(path), do: path |> File.read!() |> String.trim()
end
