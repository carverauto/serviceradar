defmodule ServiceRadar.Automation.Ansible.PlaybookRepositoryGitSourceTest do
  @moduledoc """
  Which Git addresses and refs the repository's create and update actions accept.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Automation.Ansible.PlaybookRepository

  @valid %{
    name: "example-playbooks",
    git_url: "https://git.example.com/playbooks.git",
    git_ref: "main"
  }

  @refused [
    git_ref: "--upload-pack=x",
    git_ref: "refs/../x",
    git_ref: "main x",
    git_ref: String.duplicate("x", 256),
    git_url: ".",
    git_url: "file:///x",
    git_url: "http://x.example",
    git_url: "ssh://git@git.example.com/playbooks.git",
    git_url: "https://user@git.example.com/playbooks.git",
    git_url: "https://git.example.com/playbooks.git?ref=x",
    git_url: "https://git.example.com/playbooks.git#x"
  ]

  @accepted [
    git_ref: "v1.2.3",
    git_ref: "release/2026.1",
    git_ref: "feature/a+b_c",
    git_url: "https://git.example.com:8443/group/playbooks.git",
    git_url: "https://192.0.2.10/playbooks"
  ]

  test "create checks the address and the ref" do
    for {field, value} <- @refused do
      assert {field, value, [field]} == {field, value, error_fields(create(field, value))}
    end

    for {field, value} <- @accepted do
      assert {field, value, []} == {field, value, error_fields(create(field, value))}
    end
  end

  test "update checks the address and the ref" do
    for build <- [&update/1, &atomic_update/1] do
      for {field, value} <- @refused do
        assert {field, value, [field]} == {field, value, error_fields(build.(%{field => value}))}
      end

      for {field, value} <- @accepted do
        assert {field, value, []} == {field, value, error_fields(build.(%{field => value}))}
      end
    end
  end

  test "an update that leaves the address and the ref alone does not check them" do
    stored = %{git_url: "http://x.example", git_ref: "-x"}

    for changeset <- [update(%{name: "renamed"}, stored), atomic_update(%{name: "renamed"})] do
      assert error_fields(changeset) == []
    end
  end

  defp create(field, value) do
    Ash.Changeset.for_create(PlaybookRepository, :create, Map.put(@valid, field, value),
      authorize?: false
    )
  end

  defp update(attrs, stored \\ %{}) do
    PlaybookRepository
    |> struct!(Map.merge(@valid, stored))
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
  end

  # `Ash.update/2` builds this changeset to run the update as one statement.
  defp atomic_update(attrs) do
    Ash.Changeset.fully_atomic_changeset(PlaybookRepository, :update, attrs, assume_casted?: true)
  end

  defp error_fields(%Ash.Changeset{errors: errors}), do: Enum.map(errors, & &1.field)
end
