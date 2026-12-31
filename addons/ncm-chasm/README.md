# NCM Chasm Native Add-on

Pure-Go `agent-sidecar` native add-on (`serviceradar-ncm-chasm`, `run_as: serviceradar`)
embedding `github.com/google/chasm/go` with zero Python dependencies.

- Receives addressed commands (`<= 64 KiB`) via `record-return:v1` (`addons.returns.ncm.v1`).
- Executes interactive SSH Chasm FSMs for backups, diagnostics, parameterized CLI
  Command Scripts (`mode: "C_SEQUENCE"`), and literal rollbacks.
- Relays verbatim configuration outputs and redacted execution traces in bounded chunks
  (`<= 256 KiB` per frame) via `record-relay:v1` (`addons.records.ncm.v1`).
- Keeps collector credentials off disk; redacts collector login credentials and `secret: true`
  runtime variables from Chasm histories and traces.
