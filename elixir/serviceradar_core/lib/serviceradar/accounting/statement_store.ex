defmodule ServiceRadar.Accounting.StatementStore do
  @moduledoc """
  Persists and verifies immutable finalized PDF statement artifacts.

  Every read checks the stored bytes' SHA-256 digest against the expected
  `statement_sha256` recorded on the billing period snapshot and fails closed
  on mismatch.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Repo

  @type artifact :: %{
          artifact_ref: String.t(),
          sha256: String.t(),
          byte_size: non_neg_integer(),
          bytes: binary()
        }

  @doc """
  Stores immutable PDF bytes under `artifact_ref` and returns its verified digest.
  """
  @spec put(String.t(), binary(), keyword()) ::
          {:ok, %{artifact_ref: String.t(), sha256: String.t(), byte_size: non_neg_integer()}}
          | {:error, term()}
  def put(artifact_ref, pdf_bytes, opts \\ [])
      when is_binary(artifact_ref) and is_binary(pdf_bytes) do
    sha = StatementPdf.sha256(pdf_bytes)
    size = byte_size(pdf_bytes)
    metadata = Keyword.get(opts, :metadata, %{})

    case Keyword.get(opts, :put_fn) do
      fun when is_function(fun, 3) ->
        with :ok <- fun.(artifact_ref, pdf_bytes, sha) do
          {:ok, %{artifact_ref: artifact_ref, sha256: sha, byte_size: size}}
        end

      nil ->
        now = DateTime.utc_now()

        entry = %{
          artifact_ref: artifact_ref,
          content_type: "application/pdf",
          sha256: sha,
          byte_size: size,
          bytes: pdf_bytes,
          metadata: metadata,
          inserted_at: now
        }

        case Repo.insert_all("statement_artifacts", [entry],
               prefix: "platform",
               on_conflict: :nothing,
               conflict_target: [:artifact_ref]
             ) do
          {count, _} when count >= 0 ->
            verify_or_return(artifact_ref, sha, size)
        end
    end
  end

  @doc """
  Retrieves PDF bytes for `artifact_ref` and verifies SHA-256 equals
  `expected_sha256`.
  """
  @spec fetch_verified(String.t(), String.t(), keyword()) ::
          {:ok, binary()} | {:error, :not_found | :digest_mismatch | term()}
  def fetch_verified(artifact_ref, expected_sha256, opts \\ [])
      when is_binary(artifact_ref) and is_binary(expected_sha256) do
    with {:ok, bytes} <- fetch_raw(artifact_ref, opts) do
      actual_sha = StatementPdf.sha256(bytes)

      if Plug.Crypto.secure_compare(actual_sha, String.downcase(expected_sha256)) do
        {:ok, bytes}
      else
        {:error, :digest_mismatch}
      end
    end
  end

  defp fetch_raw(artifact_ref, opts) do
    case Keyword.get(opts, :get_fn) do
      fun when is_function(fun, 1) ->
        fun.(artifact_ref)

      nil ->
        query =
          from(a in {"statement_artifacts", %{}},
            prefix: "platform",
            where: a.artifact_ref == ^artifact_ref,
            select: a.bytes,
            limit: 1
          )

        case Repo.one(query) do
          bytes when is_binary(bytes) -> {:ok, bytes}
          nil -> {:error, :not_found}
        end
    end
  end

  defp verify_or_return(artifact_ref, expected_sha, size) do
    case fetch_verified(artifact_ref, expected_sha) do
      {:ok, _bytes} -> {:ok, %{artifact_ref: artifact_ref, sha256: expected_sha, byte_size: size}}
      {:error, reason} -> {:error, reason}
    end
  end
end
