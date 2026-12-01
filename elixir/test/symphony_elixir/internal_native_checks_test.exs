defmodule SymphonyElixir.InternalNativeChecksTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{EngineeringPolicy, InternalNativeChecks}

  @repo "example/store"
  @base String.duplicate("1", 40)
  @head String.duplicate("2", 40)
  @registry %{
    "repository" => @repo,
    "image" => "sha256:" <> String.duplicate("a", 64),
    "scratch" => false,
    "candidate" => %{commits: %{base: @base, head: @head}},
    "checks" => %{
      "baseline" => [["/bin/sh", "-ec", "test -r fixture"]],
      "contract" => [["/bin/sh", "-ec", "test -r fixture"], ["/bin/printf", "%s", "a'b c"]]
    }
  }

  setup do
    rules = [
      %{"id" => "baseline", "guidance" => "Check the patch.", "paths" => [], "checks" => ["baseline"]},
      %{"id" => "contract", "guidance" => "Check the new behavior.", "paths" => ["src"], "checks" => ["contract"]}
    ]

    {:ok, policy} = EngineeringPolicy.select(%{"version" => "1", "repositories" => %{@repo => rules}}, @repo)
    %{policy: policy}
  end

  test "selects and deduplicates applicable commands and emits receipts from the active attempt", %{policy: policy} do
    assert {:ok, plan} = InternalNativeChecks.prepare(policy, ["src/service"], @registry)
    assert plan.checks == ["baseline", "contract"]
    assert ["/bin/sh", "-ec", script] = plan.command.argv
    assert length(:binary.matches(script, "test -r fixture")) == 1
    assert script =~ ~S('a'"'"'b c')
    assert script =~ ~s("status":"succeeded")
    assert {:ok, docs} = InternalNativeChecks.prepare(policy, ["docs/example"], @registry)
    assert docs.checks == ["baseline"]

    binding = %{attempt_id: {"run", "boot", 3}}
    receipt = InternalNativeChecks.receipt(plan, binding)
    assert %{binding: ^binding, changed_paths: ["src/service"], checks: checks, waivers: %{}} = receipt
    assert %{"contract" => %{status: :pass, ref: "native:run:boot:3:contract"}} = checks
  end

  test "pins and verifies a scratch checkout before native commands run", %{policy: policy} do
    registry = %{@registry | "scratch" => true}
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], Map.delete(registry, "candidate"))
    invalid = put_in(registry["candidate"].commits.base, "HEAD~1")
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], invalid)

    assert {:ok, plan} = InternalNativeChecks.prepare(policy, [], registry)
    assert plan.command.validation_scratch
    assert ["/bin/sh", "-ec", script] = plan.command.argv
    assert script =~ "SYMPHONY_NATIVE_HEAD=#{@head}"
    assert script =~ "git status --porcelain --untracked-files=all"
  end

  test "pins the exact content digest for the non-Git fixture", %{policy: policy} do
    revision = String.duplicate("a", 64)
    artifact = %{ref: "fixture.txt", revision: revision}
    registry = Map.merge(@registry, %{"verification" => "file-sha256", "candidate" => %{artifact: artifact}})
    assert {:ok, plan} = InternalNativeChecks.prepare(policy, [], registry)
    assert ["/bin/sh", "-ec", script] = plan.command.argv
    assert script =~ "sha256sum"
    assert script =~ revision
    invalid = put_in(registry["candidate"].artifact.ref, "../unbound")
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], invalid)

    candidate = %{artifact: artifact, commits: %{head: String.duplicate("b", 64)}}
    registry = Map.merge(registry, %{"verification" => "candidate-file-sha256", "candidate" => candidate})
    assert {:ok, %{command: %{argv: ["/bin/sh", "-ec", script]}}} = InternalNativeChecks.prepare(policy, [], registry)
    assert script =~ candidate.commits.head
    refute script =~ revision
    invalid = put_in(registry["candidate"].commits.head, "unverified")
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], invalid)
  end

  test "fails closed for unknown, missing or malformed native commands", %{policy: policy} do
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], %{})
    assert {:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], %{@registry | "repository" => "foreign/repo"})

    for command <- [nil, [], ["git"], [["relative"]], [["/bin/echo", <<0>>]]] do
      refute_valid(policy, put_in(@registry["checks"]["baseline"], command))
    end

    refute_valid(policy, %{@registry | "checks" => %{}})
  end

  defp refute_valid(policy, registry), do: assert({:error, :invalid_native_checks} = InternalNativeChecks.prepare(policy, [], registry))
end
