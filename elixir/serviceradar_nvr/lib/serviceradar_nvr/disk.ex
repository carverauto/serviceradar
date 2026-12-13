defmodule ServiceRadarNVR.Disk do
  @moduledoc false

  alias ServiceRadarNVR.DispositionJournal
  alias ServiceRadarNVR.Publication
  alias ServiceRadarRecording.Storage

  # An interrupted receipt write may leave its temporary file; both are charged.
  @block_files ~w(init.mp4 media.m4s journal publication.json publication-ack.json archive-receipt.json archive-receipt.json.tmp)
  @root_files [".storage-id", DispositionJournal.filename()]

  # Inspect metadata only. Incomplete and sealed blocks are equally charged;
  # this is neither journal recovery nor permission to remove anything.
  def inventory(storage) do
    with {:ok, blocks} <- block_names(storage),
         {:ok, bytes, pending} <- sum_blocks(storage.root, blocks),
         :ok <- Storage.verify(storage) do
      {:ok,
       %{
         used_bytes: bytes,
         publication_reserved_bytes: pending,
         blocks: length(blocks),
         block_ids: blocks
       }}
    end
  end

  @doc false
  # Root entry names that must be block directories; refuses an unfinished
  # bootstrap. The names are not validated here.
  def block_names(storage) do
    with :ok <- Storage.verify(storage),
         {:ok, entries} <- File.ls(storage.root),
         true <-
           Enum.all?([".bootstrap-preparation.json", ".bootstrap-acknowledgement.json"], &(&1 not in entries)) ||
             {:error, :nvr_history_bootstrap_incomplete} do
      {:ok, entries -- @root_files}
    end
  end

  @doc false
  # Charged bytes and missing publication allowances of one block directory;
  # `{:error, :enoent}` when it does not exist.
  def block_usage(root, key) do
    case File.lstat(Path.join(root, key)) do
      {:error, :enoent} -> {:error, :enoent}
      _ -> block_bytes(root, key)
    end
  end

  # Prefer the static serviceradar-statfs helper shipped in distroless runtime images,
  # falling back to GNU coreutils timeout+stat in local development environments.
  # Uses available (non-root) blocks and the fundamental block size, never rounded df percentages.
  def available_bytes(root) do
    result =
      case System.find_executable("serviceradar-statfs") do
        nil ->
          System.cmd("/usr/bin/timeout", ["-k", "1s", "2s", "/usr/bin/stat", "-f", "--format=%a %S", "--", root],
            env: [{"LC_ALL", "C"}],
            stderr_to_stdout: true
          )

        statfs_bin ->
          System.cmd(statfs_bin, ["-timeout", "2s", "--", root], stderr_to_stdout: true)
      end

    case result do
      {output, 0} -> parse_available(output)
      _ -> {:error, :nvr_disk_probe_failed}
    end
  rescue
    ErlangError -> {:error, :nvr_disk_probe_failed}
  end

  defp parse_available(output) do
    with [blocks, size] <- String.split(output),
         {blocks, ""} when blocks >= 0 <- Integer.parse(blocks),
         {size, ""} when size > 0 <- Integer.parse(size) do
      {:ok, blocks * size}
    else
      _ -> {:error, :nvr_disk_probe_failed}
    end
  end

  defp block_bytes(root, key) do
    path = Path.join(root, key)

    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, key),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(path),
         {:ok, files} <- File.ls(path),
         true <- Enum.all?(files, &(&1 in @block_files)),
         {:ok, bytes} <- sum(files, &file_bytes(Path.join(path, &1))) do
      {:ok, bytes, Publication.pending_bytes(files)}
    else
      _ -> {:error, :nvr_inventory_unavailable}
    end
  end

  defp sum_blocks(root, blocks) do
    Enum.reduce_while(blocks, {:ok, 0, 0}, fn block, {:ok, bytes, pending} ->
      case block_bytes(root, block) do
        {:ok, block_bytes, block_pending} -> {:cont, {:ok, bytes + block_bytes, pending + block_pending}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp file_bytes(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, links: 1, size: bytes}} -> {:ok, bytes}
      _ -> {:error, :nvr_inventory_unavailable}
    end
  end

  defp sum(entries, measure) do
    Enum.reduce_while(entries, {:ok, 0}, fn entry, {:ok, total} ->
      case measure.(entry) do
        {:ok, bytes} -> {:cont, {:ok, total + bytes}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
