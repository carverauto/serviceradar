defmodule ServiceRadarWebNG.TempArchive do
  @moduledoc false

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @retry_attempts 5

  @typep entry :: {String.t(), iodata() | nil} | {String.t(), iodata() | nil, non_neg_integer()}

  @spec create_tar_gz(String.t(), [entry()]) :: {:ok, binary()} | {:error, term()}
  @sobelow_skip ["Traversal.FileModule"]
  def create_tar_gz(prefix, files) when is_binary(prefix) and is_list(files) do
    with_secure_temp_path(prefix, fn tmp_path ->
      with {:ok, tar} <- :erl_tar.open(String.to_charlist(tmp_path), [:write, :compressed]) do
        result =
          try do
            write_entries(tar, files)
          after
            :ok = :erl_tar.close(tar)
          end

        with :ok <- result, do: File.read(tmp_path)
      end
    end)
  rescue
    error -> {:error, {:tar_creation_failed, error}}
  end

  defp write_entries(_tar, []), do: :ok

  defp write_entries(tar, [{name, contents} | rest]) do
    write_entries(tar, [{name, contents, 0o644} | rest])
  end

  defp write_entries(tar, [{name, contents, mode} | rest]) do
    data = IO.iodata_to_binary(contents || "")

    with :ok <- :erl_tar.add(tar, data, String.to_charlist(name), mode: mode) do
      write_entries(tar, rest)
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp with_secure_temp_path(prefix, fun) when is_function(fun, 1) do
    base_dir = Path.join(System.tmp_dir!(), "serviceradar")
    File.mkdir_p!(base_dir)
    do_with_secure_temp_path(base_dir, prefix, fun, @retry_attempts)
  end

  defp do_with_secure_temp_path(_base_dir, _prefix, _fun, 0) do
    {:error, :tempfile_allocation_failed}
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp do_with_secure_temp_path(base_dir, prefix, fun, attempts_left) do
    random =
      16
      |> :crypto.strong_rand_bytes()
      |> Base.url_encode64(padding: false)

    temp_dir = Path.join(base_dir, "#{prefix}-#{random}")

    case File.mkdir(temp_dir) do
      :ok ->
        tmp_path = Path.join(temp_dir, "archive.tar.gz")

        try do
          :ok = File.chmod(temp_dir, 0o700)
          fun.(tmp_path)
        after
          _ = File.rm_rf(temp_dir)
        end

      {:error, :eexist} ->
        do_with_secure_temp_path(base_dir, prefix, fun, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
