defmodule ServiceRadar.Inventory.DistroSecurity.ZipMembers do
  @moduledoc """
  Reads the members of a large zip file one after another.

  `:zip.foldl/3` does the same, but needs about 3 ms per member: an hour of CPU
  time a month for each distribution, where inflating the data takes less than
  a second per run. The listing of the archive still comes from `:zip`.
  """

  import Bitwise, only: [&&&: 2]

  require Record

  Record.defrecordp(:zip_file, Record.extract(:zip_file, from_lib: "stdlib/include/zip.hrl"))

  @local_header_bytes 30
  @stored 0
  @deflated 8
  @raw_deflate_window_bits -15
  # Flag bit 3: the checksum is written after the data, not before it.
  @data_descriptor 0b1000

  @doc """
  Calls `fun` with the name and content of every member, and the accumulator.

  A member that is larger than `max_bytes`, that cannot be read completely, or
  whose content does not have the stated size and checksum stops the run with an
  error.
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

    largest = max(size, compressed_size)

    with :ok <- if(largest <= max_bytes, do: :ok, else: {:error, {:too_large, largest}}),
         {:ok,
          <<"PK", 3, 4, _::16, flags::16-little, method::16-little, _::32, crc::32-little, _::64,
            name::16-little, extra::16-little>>} <-
           :file.pread(file, offset, @local_header_bytes),
         data_offset = offset + @local_header_bytes + name + extra,
         {:ok, data} <- :file.pread(file, data_offset, compressed_size),
         {:ok, crc} <- checksum(flags, crc, file, data_offset + compressed_size),
         {:ok, content} when byte_size(content) == size <- inflate(method, data, size),
         ^crc <- :erlang.crc32(content) do
      {:ok, content}
    else
      {:error, reason} -> {:error, reason}
      _damaged -> {:error, :damaged}
    end
  end

  defp checksum(flags, crc, _file, _offset) when (flags &&& @data_descriptor) == 0,
    do: {:ok, crc}

  defp checksum(_flags, _crc, file, offset) do
    case :file.pread(file, offset, 8) do
      {:ok, <<"PK", 7, 8, crc::32-little>>} -> {:ok, crc}
      {:ok, <<crc::32-little, _::32>>} -> {:ok, crc}
      _cut_off -> {:error, :damaged}
    end
  end

  defp inflate(@stored, data, _size), do: {:ok, data}

  defp inflate(@deflated, data, size) do
    stream = :zlib.open()

    try do
      :ok = :zlib.inflateInit(stream, @raw_deflate_window_bits)

      with {:ok, content} <- inflate_up_to(size, stream, data, []) do
        :ok = :zlib.inflateEnd(stream)
        {:ok, content}
      end
    rescue
      ErlangError -> {:error, :damaged}
    after
      :zlib.close(stream)
    end
  end

  defp inflate(method, _data, _size), do: {:error, {:unsupported_compression, method}}

  # The stated size is not proof: a few kilobytes can inflate to gigabytes.
  defp inflate_up_to(left, stream, data, inflated) do
    {state, output} = :zlib.safeInflate(stream, data)
    left = left - IO.iodata_length(output)

    case state do
      _any when left < 0 -> {:error, :damaged}
      :continue -> inflate_up_to(left, stream, [], [inflated | output])
      :finished -> {:ok, IO.iodata_to_binary([inflated | output])}
    end
  end
end
