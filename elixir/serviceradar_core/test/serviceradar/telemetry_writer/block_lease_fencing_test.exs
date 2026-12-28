defmodule ServiceRadar.TelemetryWriter.BlockLeaseFencingTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager

  describe "LeaseManager and BlockLease" do
    test "enforces conditional KV ownership across replicas, monotonic tokens, and rejects nil lease" do
      assert {:error, :no_active_lease} =
               BlockLease.verify(
                 %{family: :trivy_report, block: 1, fencing_token: 1, holder_id: "core-a"},
                 current_lease: nil
               )

      lease = %{family: :trivy_report, block: 1, fencing_token: 7, holder_id: "core-a"}
      assert {:ok, ^lease} = BlockLease.verify(lease, current_lease: lease)

      assert {:error, {:stale_fencing_token, _}} =
               BlockLease.verify(%{lease | fencing_token: 8}, current_lease: lease)

      assert {:error, {:lease_holder_mismatch, _}} =
               BlockLease.verify(lease, current_lease: Map.delete(lease, :holder_id))

      kv = start_conditional_kv()
      kv_opts = kv_callbacks(kv)

      a =
        start_supervised!({LeaseManager, [name: :lease_a, table: :lease_tbl_a] ++ kv_opts},
          id: :lease_a
        )

      b =
        start_supervised!({LeaseManager, [name: :lease_b, table: :lease_tbl_b] ++ kv_opts},
          id: :lease_b
        )

      offline =
        start_supervised!(
          {LeaseManager,
           name: :lease_offline, table: :lease_tbl_off, connect_fun: fn -> {:error, :down} end},
          id: :lease_offline
        )

      assert {:error, :kv_unavailable} =
               LeaseManager.acquire(:trivy_report, 7, server: offline, holder_id: "core-x")

      assert {:ok, %{fencing_token: t1, revision: r1}} =
               LeaseManager.acquire(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:error, {:lease_held, %{holder_id: "core-a", fencing_token: ^t1}}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert {:ok, %{revision: ^r1}} =
               LeaseManager.acquire(:trivy_report, 7, server: a, holder_id: "core-a")

      assert :ok = LeaseManager.release(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:ok, %{fencing_token: t2, revision: r2}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert t2 > t1 and r2 > r1
      assert LeaseManager.verify_current(:trivy_report, 7, server: a).holder_id == "core-b"
    end
  end

  defp start_conditional_kv do
    start_supervised!({Agent, fn -> %{seq: 0, entries: %{}} end}, id: make_ref())
  end

  defp kv_callbacks(kv) do
    [
      kv_get: fn bucket, key ->
        Agent.get(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            nil -> {:ok, :not_found}
            {:deleted, seq} -> {:ok, {:deleted, seq}}
            {:ok, seq, entry} -> {:ok, {:ok, seq, entry}}
          end
        end)
      end,
      kv_put_cas: fn bucket, key, payload, expected ->
        Agent.get_and_update(kv, fn st ->
          current_seq =
            case Map.get(st.entries, {bucket, key}) do
              nil -> 0
              {:deleted, seq} -> seq
              {:ok, seq, _} -> seq
            end

          if current_seq == expected do
            next_seq = st.seq + 1
            entry = {:ok, next_seq, Jason.decode!(payload)}

            {{:ok, next_seq},
             %{seq: next_seq, entries: Map.put(st.entries, {bucket, key}, entry)}}
          else
            {{:error, :conflict}, st}
          end
        end)
      end,
      kv_delete_cas: fn bucket, key, expected ->
        Agent.get_and_update(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            {:ok, ^expected, _} ->
              next_seq = st.seq + 1
              entries = Map.put(st.entries, {bucket, key}, {:deleted, next_seq})
              {{:ok, next_seq}, %{seq: next_seq, entries: entries}}

            _ ->
              {{:error, :conflict}, st}
          end
        end)
      end
    ]
  end
end
