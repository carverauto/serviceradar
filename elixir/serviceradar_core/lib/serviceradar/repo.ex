defmodule ServiceRadar.Repo do
  @moduledoc """
  ServiceRadar Core database repository.

  Uses AshPostgres for Ash resource persistence. The database connection
  is configured via the :serviceradar_core application config.

  Schema isolation is handled by the database connection's `search_path`,
  set by CNPG scoped credentials. The application code is schema-agnostic.

  ## Inherited Ecto.Repo Functions

  This module inherits all standard Ecto.Repo functions via AshPostgres.Repo,
  including `transact/2` and `all_by/3` from Ecto 3.12+.
  """
  use AshPostgres.Repo,
    otp_app: :serviceradar_core

  def installed_extensions do
    # Extensions available in the database
    ["uuid-ossp", "citext", "ash-functions"]
  end

  def min_pg_version do
    %Version{major: 15, minor: 0, patch: 0}
  end

  @doc """
  Runs `fun` inside an explicit PostgreSQL savepoint when already inside a
  transaction, rolling back and releasing only that savepoint on exception.
  """
  @spec within_savepoint(String.t(), (-> result)) :: result when result: var
  def within_savepoint(name, fun) when is_binary(name) and is_function(fun, 0) do
    if in_transaction?() do
      query!("SAVEPOINT " <> name)

      try do
        result = fun.()
        query!("RELEASE SAVEPOINT " <> name)
        result
      rescue
        error ->
          query!("ROLLBACK TO SAVEPOINT " <> name)
          query!("RELEASE SAVEPOINT " <> name)
          reraise error, __STACKTRACE__
      end
    else
      fun.()
    end
  end
end
