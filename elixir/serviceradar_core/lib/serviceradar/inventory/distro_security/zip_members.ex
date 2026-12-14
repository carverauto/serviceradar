defmodule ServiceRadar.Inventory.DistroSecurity.ZipMembers do
  @moduledoc """
  Reads the members of a large zip file one after another.

  `:zip.foldl/3` does the same, but needs about 3 ms per member: an hour of CPU
  time a month for each distribution, where inflating the data takes less than
  a second per run. The listing of the archive still comes from `:zip`.
  """

  require Record

  Record.defrecordp(:zip_file, Record.extract(:zip_file, from_lib: "stdlib/include/zip.hrl"))

  @local_header_bytes 30
  @stored 0
  @deflated 8
  @raw_deflate_window_bits -15

  @doc """
  Calls `fun` with the name and content of every member, and the accumulator.

  A member that is larger than `max_bytes`, or that cannot be read completely,
  stops the run with an error.
  """
  @spec reduce(Path.t(), pos_integer(), acc, (String.t(), binary(), acc -> acc)) ::
          {:ok, acc} | {:error, term()}
        when acc: term()
  def reduce(path, max_bytes, acc, fun) do
    with {:ok, [_comment | members]} <- :zip.list_dir(String.to_charlist(path)),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        Enum.reduce_while(members, {:ok, acc}, fn member, {:ok, acc} ->
          name = member |> zip_file(:name) |> List.to_string()

          case read(file, member, max_bytes) do
            {:ok, content} -> {:cont, {:ok, fun.(name, content, acc)}}
            {:error, reason} -> {:halt, {:error, {:member, name, reason}}}
          end
        end)
      after
        :file.close(file)
      end
    end
  end

  defp read(file, member, max_bytes) do
    size = member |> zip_file(:info) |> elem(1)
    offset = zip_file(member, :offset)
    compressed_size = zip_file(member, :comp_size)

    with :ok <- if(size <= max_bytes, do: :ok, else: {:error, {:too_large, size}}),
         {:ok,
          <<"PK", 3, 4, _::32, method::16-little, _::128, name::16-little, extra::16-little>>} <-
           :file.pread(file, offset, @local_header_bytes),
         {:ok, data} <-
           :file.pread(file, offset + @local_header_bytes + name + extra, compressed_size),
         {:ok, content} when byte_size(content) == size <- inflate(method, data) do
      {:ok, content}
    else
      {:error, reason} -> {:error, reason}
      _damaged -> {:error, :damaged}
    end
  end

  defp inflate(@stored, data), do: {:ok, data}

  defp inflate(@deflated, data) do
    stream = :zlib.open()

    try do
      :ok = :zlib.inflateInit(stream, @raw_deflate_window_bits)
      content = stream |> :zlib.inflate(data) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(stream)
      {:ok, content}
    rescue
      ErlangError -> {:error, :damaged}
    after
      :zlib.close(stream)
    end
  end

  defp inflate(method, _data), do: {:error, {:unsupported_compression, method}}
end
