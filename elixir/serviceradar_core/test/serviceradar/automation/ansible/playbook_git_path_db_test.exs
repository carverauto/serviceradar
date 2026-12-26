defmodule ServiceRadar.Automation.Ansible.PlaybookGitPathDbTest do
  @moduledoc """
  A git playbook row is identified by its repository and its exact repository-relative path.
  """
  use ServiceRadar.DataCase, async: true

  alias Ash.Seed
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.Playbook
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "paths that differ only in surrounding whitespace are separate rows" do
    repo =
      Seed.seed!(PlaybookRepository, %{
        name: "path-test-#{System.unique_integer([:positive])}",
        git_url: "https://git.example.com/playbooks.git",
        git_ref: "main"
      })

    upsert!(repo, "site.yml", "Site play")
    upsert!(repo, " site.yml", "Spaced play")

    assert rows_by_path(repo) == %{"site.yml" => "Site play", " site.yml" => "Spaced play"}

    upsert!(repo, " site.yml", "Spaced play, updated")

    assert rows_by_path(repo) == %{
             "site.yml" => "Site play",
             " site.yml" => "Spaced play, updated"
           }

    upsert!(repo, "site.yml", "Site play, updated")

    assert rows_by_path(repo) == %{
             "site.yml" => "Site play, updated",
             " site.yml" => "Spaced play, updated"
           }
  end

  defp upsert!(repo, path, name) do
    assert {:ok, _row} =
             Playbook.upsert_git(
               %{repository_id: repo.id, path: path, name: name, parse_status: :ok},
               actor: actor()
             )
  end

  defp rows_by_path(repo) do
    assert {:ok, rows} = Playbook.list_by_repository(repo.id, actor: actor())
    Map.new(rows, &{&1.path, &1.name})
  end

  defp actor, do: SystemActor.system(:test_playbook_git_path)
end
