defmodule SymphonyElixir.OperatorAccessTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.OperatorAccess

  @key String.duplicate("a", 64)
  @id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @loopback {127, 0, 0, 1}

  @tag :tmp_dir
  test "accepts the private key and fails after its permissions or value change", %{tmp_dir: directory} do
    File.chmod!(directory, 0o700)
    path = Path.join(directory, "operator.key")
    File.write!(path, @key <> "\n")
    File.chmod!(path, 0o600)
    profile = %{"token_file" => path}

    assert {:ok, @key} = OperatorAccess.token(path)
    assert {:error, :invalid_operator_key} = OperatorAccess.token(nil)
    assert {:error, :invalid_operator_key} = OperatorAccess.token("relative.key")
    assert OperatorAccess.proof([]) == nil
    proof = OperatorAccess.proof(["Bearer " <> @key])
    assert OperatorAccess.authorized?(profile, @loopback, proof)
    refute OperatorAccess.authorized?(profile, {10, 0, 0, 1}, proof)

    File.write!(path, String.duplicate("b", 64))
    refute OperatorAccess.authorized?(profile, @loopback, proof)
    File.chmod!(path, 0o644)
    refute OperatorAccess.authorized?(profile, @loopback, proof)
    assert {:error, :invalid_operator_key} = OperatorAccess.token(path)
  end

  @tag :tmp_dir
  test "pins the operator profile to a loopback server and a trusted tracker", %{tmp_dir: directory} do
    File.chmod!(directory, 0o700)
    path = Path.join(directory, "operator.key")
    File.write!(path, @key)
    File.chmod!(path, 0o600)

    keys = ~w(viewer_id workspace_id team_id project_id state_id)
    profile = Map.merge(Map.new(keys, &{&1, @id}), %{"token_file" => path, "jira_project_id" => "123"})

    real = %{
      agent: %{operator: profile, jira_intake: %{"project_key" => "WORK"}, internal_pilot: nil},
      tracker: %{kind: "linear", endpoint: "https://api.linear.app/graphql", project_slug: "example"},
      server: %{host: "127.0.0.1"}
    }

    assert :ok = OperatorAccess.validate(put_in(real.agent.internal_pilot, %{"implementation" => "project"}))

    assert {:error, :invalid_operator_profile} =
             real
             |> put_in([:agent, :internal_pilot], %{"implementation" => "project"})
             |> put_in([:agent, :jira_intake], %{"project_key" => ""})
             |> OperatorAccess.validate()

    assert :ok = OperatorAccess.validate(real)
    assert :ok = OperatorAccess.validate(put_in(real.agent.operator, nil))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(put_in(real.agent.operator, false))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(put_in(real.agent.operator["project_id"], "bad"))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(put_in(real.server.host, "0.0.0.0"))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(put_in(real.tracker.endpoint, "https://other.example/graphql"))

    fixture = put_in(real.agent.internal_pilot, %{"implementation" => "recoverable_fixture"})
    assert OperatorAccess.fixture?(fixture.agent.internal_pilot)
    assert :ok = OperatorAccess.validate(put_in(fixture.tracker.endpoint, "http://127.0.0.1:5432/graphql"))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(put_in(fixture.tracker.endpoint, nil))
    assert {:error, :invalid_operator_profile} = OperatorAccess.validate(fixture)
  end
end
