defmodule SymphonyElixir.InternalProjectTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{EngineeringPolicy, InternalAdmission, InternalPilot, InternalProject}
  alias SymphonyElixir.Tracker.Issue

  setup do
    root = Path.join(System.tmp_dir!(), "project-profile-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    paths = Map.new(~w(runner enrollment policy native_registry context_file demo_executor instruction probe), &{&1, Path.join(root, &1)})

    Enum.each(paths, fn {_name, path} ->
      File.write!(path, "#!/bin/sh\nexit 1\n")
      File.chmod!(path, 0o700)
    end)

    enrollment = %{
      version: 1,
      probe: paths["probe"],
      bindings: %{codex: "codex-main"},
      profiles: [
        %{
          id: "codex-main",
          provider: "codex",
          account_key: String.duplicate("a", 64),
          scopes: [%{project: "example", repositories: ["example/service"], data_class: "synthetic", workspace_policy: "isolated", access: "read"}],
          options: [%{model: "default", effort: nil, capabilities: ["research"]}]
        }
      ]
    }

    File.write!(paths["enrollment"], Jason.encode!(enrollment))
    File.chmod!(paths["enrollment"], 0o600)
    File.write!(paths["policy"], Jason.encode!(%{version: "1", repositories: %{"example/service" => [%{id: "scope", guidance: "Exercise the contract", paths: [], checks: ["native"]}]}}))

    profile =
      Map.take(paths, ~w(runner enrollment policy native_registry context_file demo_executor))
      |> Map.merge(%{
        "version" => 1,
        "repository" => "example/service",
        "data_class" => "synthetic",
        "jira_url" => "https://jira.example.test/browse/EX-1",
        "criteria" => %{"safe" => "Preserve the contract"},
        "instruction_paths" => [paths["instruction"]],
        "demo_config" => %{"origin" => "https://api-client.example.test"},
        "pinned_files" => Map.new(paths, fn {_name, path} -> {path, digest(File.read!(path))} end)
      })

    file = Path.join(root, "profile.json")
    write(file, profile)
    pilot = %{config: {%{"project_profile" => file}, nil, nil, nil, nil}}
    %{profile_file: file, profile: profile, paths: paths, pilot: pilot}
  end

  test "binds requirements and policy to the exact operator profile and referenced files", %{pilot: pilot, paths: paths} do
    assert {:ok, profile} = InternalProject.profile(pilot)
    assert {:ok, policy} = InternalProject.policy(pilot)
    assert {"example/service", _revision} = EngineeringPolicy.identity(policy)
    assert policy.version == profile["revision"]
    File.write!(paths["context_file"], "A different contract")
    assert {:error, :project_profile_unconfirmed} = InternalProject.profile(pilot)
    assert {:error, :project_profile_unconfirmed} = InternalProject.policy(pilot)
  end

  test "rejects incomplete pins, malformed criteria, unsafe origins and shared profile files", context do
    %{profile: profile, profile_file: file, pilot: pilot, paths: paths} = context

    for changed <- [
          Map.put(profile, "version", 2),
          Map.put(profile, "criteria", %{}),
          Map.put(profile, "criteria", %{"bad id" => "Text"}),
          Map.put(profile, "instruction_paths", []),
          Map.put(profile, "demo_config", nil),
          Map.put(profile, "demo_config", %{"origin" => "http://example.test"}),
          Map.put(profile, "demo_config", %{"origin" => "https://example.test/path"}),
          put_in(profile, ["pinned_files"], Map.delete(profile["pinned_files"], paths["enrollment"]))
        ] do
      write(file, changed)
      assert {:error, :project_profile_unconfirmed} = InternalProject.profile(pilot)
    end

    write(file, profile)
    File.chmod!(file, 0o644)
    assert {:error, :project_profile_unconfirmed} = InternalProject.profile(pilot)
    File.chmod!(file, 0o600)
    File.rename!(file, file <> ".original")
    File.ln_s!(file <> ".original", file)
    assert {:error, :project_profile_unconfirmed} = InternalProject.profile(pilot)
  end

  test "only admits the exact enrolled Jira link on the first description line", %{pilot: pilot, profile: profile} do
    url = profile["jira_url"]

    for first <- [url, "<#{url}>", "[#{url}](#{url})", "[#{url}](<#{url}>)"] do
      assert InternalProject.eligible?(pilot, %{issue: %Issue{description: first <> "\n\nNotes"}})
    end

    for body <- [nil, "Other\n#{url}", url <> "-extra", "https://other.test/browse/EX-1"] do
      refute InternalProject.eligible?(pilot, %{issue: %Issue{description: body}})
    end
  end

  test "transient provider preparation keeps the ready checkpoint recoverable with bounded retries" do
    config = %{agent: %{internal_pilot: %{}, operator: nil}, tracker: %{}, workspace: %{}, worker: %{}}
    pinned = {config.agent.internal_pilot, config.tracker, config.workspace, config.worker, nil}
    issue = %Issue{id: "example", identifier: "EX-1"}
    pilot = %InternalPilot{mode: :project, config: pinned, scope: %{issue_id: issue.id}, item: %{issue: issue}, run: %{phase: :planning}}

    next =
      Enum.reduce(1..3, pilot, fn count, state ->
        ref = make_ref()
        state = %{state | task: %Task{ref: ref, owner: self(), pid: self(), mfa: {Kernel, :self, 0}}}
        result = {:proposal, :planning, {:error, :project_adapter_unavailable}}
        changed = InternalPilot.worker_result(state, ref, result, config)
        assert changed.task == nil
        assert changed.provider_retries.planning == count
        assert changed.journal == nil

        if count < 3 do
          assert {%{}, %{}} = InternalPilot.rows(changed)
          assert %{"example" => %{attempt: ^count, error: "project adapter unavailable"}} = InternalPilot.retry_rows(changed)
        else
          assert InternalPilot.retry_rows(changed) == %{}
        end

        changed
      end)

    assert next.reason == :project_recovery_required
    assert {:error, :project_stops_at_human_review} = InternalPilot.operator(next, "example", "qa", %{})
  end

  test "shutting down without a lease preserves the admitted project checkpoint", %{profile_file: file} do
    root = Path.dirname(file)
    workspaces = Path.join(root, "workspaces")
    state = Path.join(root, "state")
    File.mkdir!(workspaces)
    File.mkdir!(state)
    File.chmod!(state, 0o700)

    assert {:ok, journal} = InternalAdmission.initialize(state, workspaces, "boot-a")
    scope = {"example", "issue"}
    assert :ok = InternalAdmission.admit(journal, scope, "run", "workspace", "checkpoint")
    pilot = %InternalPilot{mode: :project, journal: journal, scope: %{issue_id: "issue", tracker: %{project_slug: "example"}}}

    assert %{reason: :pilot_daemon_stopped} = InternalPilot.stop(pilot, :pilot_daemon_stopped)
    assert {:ok, next_boot} = InternalAdmission.open(state, workspaces, "boot-b")
    assert {:ok, %{status: :ready, lease: nil, checkpoint: "checkpoint"}} = InternalAdmission.lookup(next_boot, scope)
  end

  defp write(file, value) do
    File.write!(file, Jason.encode!(value))
    File.chmod!(file, 0o600)
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
