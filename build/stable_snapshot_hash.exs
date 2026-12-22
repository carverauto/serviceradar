# Replace the hash in generated AshPostgres resource snapshots with one that depends only on
# the snapshot itself.
#
# AshPostgres hashes `inspect(snapshot)`. The order in which `inspect` prints map keys depends on
# the order in which the VM created the atoms, so the same schema gets another hash when unrelated
# modules load in another order. AshPostgres writes the hash but never reads it.
#
# The hash here is the SHA-256 of the file without its hash value.
#
# Usage: elixir stable_snapshot_hash.exs <snapshot.json>...
pattern = ~r/^  "hash": "[0-9A-F]{64}"/m

for file <- System.argv() do
  source = File.read!(file)

  case Regex.scan(pattern, source) do
    [[_one]] -> :ok
    matches -> raise "#{file}: expected one top-level hash, found #{length(matches)}"
  end

  content = Regex.replace(pattern, source, ~s(  "hash": ""))
  hash = :sha256 |> :crypto.hash(content) |> Base.encode16()
  File.write!(file, String.replace(content, ~s(\n  "hash": ""), ~s(\n  "hash": "#{hash}")))
end
