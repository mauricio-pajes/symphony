defmodule SymphonyElixir.AssignedQATest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{AssignedQACLI, AssignedQARecording, Workflow}

  @providers ~w(codex gemini claude)
  @key String.duplicate("a", 64)

  setup do
    root = Path.join(System.tmp_dir!(), "assigned-qa-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspaces/qa")
    File.mkdir_p!(workspace)
    Enum.each([root, workspace], &File.chmod!(&1, 0o700))
    on_exit(fn -> File.rm_rf!(root) end)
    on_exit(fn -> Workflow.clear_workflow_file_path() end)

    workflow = Path.join(root, "WORKFLOW.md")
    File.write!(workflow, "---\ntracker:\n  kind: memory\nworkspace:\n  root: ./workspaces\n---\nAssigned QA fixture.\n")

    scope = %{project: "project", repositories: ["sample"], data_class: "synthetic"}
    probe = Path.join(root, "identity")
    runner = Path.join(root, "runner")
    enrollment = Path.join(root, "enrollment.json")
    request_file = Path.join(root, "request.json")
    profile_scope = Map.merge(scope, %{workspace_policy: "isolated", access: "read"})

    profiles =
      Enum.map(@providers, fn provider ->
        %{
          id: provider,
          provider: provider,
          account_key: @key,
          scopes: [profile_scope],
          options: [%{model: "fixture", effort: nil, capabilities: ["test", "review"]}]
        }
      end)

    create_probe(probe, @key)
    executable(runner, ~s(printf '%s\n' '{"type":"project","result":{"summary":"Coverage note"}}'))
    write_private(enrollment, %{version: 1, probe: probe, profiles: profiles, bindings: Map.new(@providers, &{&1, &1})})

    request = %{
      workspace: workspace,
      runner: runner,
      enrollment: enrollment,
      scope: scope,
      source: %{
        ticket: "https://jira.example.test/browse/QA-1",
        candidate: "test-head",
        deployed_build: "test-build",
        deployment_evidence: "Successful synthetic deployment",
        environment: "sandbox",
        original_demo: "https://tracker.example.test/videos/qa1",
        demo_observations: "The author uses the actual client.",
        diff: "Change expected total",
        criteria: ["Tests the entered amount"]
      }
    }

    write_private(request_file, request)
    %{request: request, request_file: request_file, workflow: workflow, probe: probe, workspace: workspace}
  end

  test "plans through three distinct profiles and awaits recorded execution", qa do
    assert {:ok, %{roles: [%{provider: :codex}, %{provider: :gemini}, %{provider: :claude}]}} =
             AssignedQACLI.run(["check", qa.workflow, qa.request_file])

    bound_request = Path.join(qa.workspace, "request.json")
    write_private(bound_request, qa.request)

    assert {:ok, %{"status" => "awaiting_recording", "source_revision" => revision, "evidence" => [], "analyses" => analyses}} =
             AssignedQACLI.prepare_issue(qa.workspace, qa.request.source.ticket)

    assert File.regular?(Path.join(qa.workspace, "assigned-qa-plan.json"))
    assert Enum.map(analyses, & &1["phase"]) == ["diff", "plan", "audit"]
    assert {:error, :qa_plan_already_exists} = AssignedQACLI.run(["prepare", qa.workflow, qa.request_file])
    assert {:ok, %{"source_revision" => ^revision}} = AssignedQACLI.prepare_issue(qa.workspace, qa.request.source.ticket)
    assert {:error, :qa_source_unbound} = AssignedQACLI.prepare_issue(qa.workspace, "https://jira.example.test/browse/QA-2")

    write_private(bound_request, put_in(qa.request, [:source, :deployed_build], "new-build"))
    assert {:error, :qa_plan_conflict} = AssignedQACLI.prepare_issue(qa.workspace, qa.request.source.ticket)
  end

  test "blocks a changed provider identity and refuses to launch analysis", qa do
    create_probe(qa.probe, String.duplicate("b", 64))

    assert {:error,
            {:qa_profiles_unavailable,
             [
               %{provider: :codex, details: [:identity_mismatch]},
               %{provider: :gemini, reason: :available},
               %{provider: :claude, reason: :available}
             ]}} = AssignedQACLI.run(["prepare", qa.workflow, qa.request_file])

    write_private(Path.join(qa.workspace, "request.json"), qa.request)
    assert {:error, {:qa_profiles_unavailable, _roles}} = AssignedQACLI.prepare_issue(qa.workspace, qa.request.source.ticket)

    refute File.exists?(Path.join(qa.workspace, "assigned-qa-plan.json"))
  end

  test "requires private inputs, an allowed environment and an enrolled profile", qa do
    assert {:error, "Usage:" <> _} = AssignedQACLI.run([])
    File.chmod!(qa.request_file, 0o644)
    assert {:error, :invalid_private_qa_request} = AssignedQACLI.run(["check", qa.workflow, qa.request_file])
    File.chmod!(qa.request_file, 0o600)
    write_private(qa.request_file, put_in(qa.request, [:source, :environment], "production"))
    assert {:error, :invalid_qa_context} = AssignedQACLI.run(["check", qa.workflow, qa.request_file])

    for field <- [:workspace, :runner, :scope, :source] do
      write_private(qa.request_file, Map.put(qa.request, field, nil))
      assert {:error, :invalid_qa_context} = AssignedQACLI.run(["check", qa.workflow, qa.request_file])
    end

    write_private(qa.request_file, %{qa.request | enrollment: qa.request_file})
    assert {:error, :qa_enrollment_unconfirmed} = AssignedQACLI.run(["check", qa.workflow, qa.request_file])
  end

  test "rejects an inconclusive analysis", qa do
    executable(qa.request.runner, ~s(printf '%s\n' '{"type":"project","result":{"summary":""}}'))
    assert {:error, {:qa_analysis_unconfirmed, :diff}} = AssignedQACLI.run(["prepare", qa.workflow, qa.request_file])
  end

  test "a credential failure leaves the recording unreserved until access is restored", qa do
    :ok = Workflow.set_workflow_file_path(qa.workflow)
    preflight = Path.join(Path.dirname(qa.workflow), "recording-preflight")

    executable(preflight, ~S"""
    if [ -f "$1/access-ready" ]; then status=ready; else status=credential_rejected; fi
    printf '{"type":"project","result":{"status":"%s"}}\n' "$status"
    """)

    executable(qa.request.runner, ~S(touch "$1/recorder-started"))
    profile = Map.put(pin(qa.request.runner), "preflight", pin(preflight))
    plan = %{"source_revision" => "bound-revision", "source" => %{"deployed_build" => "test-build", "criteria" => ["An observed case"]}}

    assert {:error, {:qa_recording_preflight, "credential_rejected"}} = AssignedQARecording.execute(profile, qa.workspace, plan)
    refute AssignedQARecording.reserved?(qa.workspace)
    refute File.exists?(Path.join(qa.workspace, "recorder-started"))

    File.touch!(Path.join(qa.workspace, "access-ready"))
    assert {:error, :qa_recording_unconfirmed} = AssignedQARecording.execute(profile, qa.workspace, plan)
    assert AssignedQARecording.reserved?(qa.workspace)
    assert File.exists?(Path.join(qa.workspace, "recorder-started"))

    File.rm!(Path.join(qa.workspace, "access-ready"))
    File.rm!(Path.join(qa.workspace, "recorder-started"))
    assert {:error, :qa_recording_unconfirmed} = AssignedQARecording.execute(profile, qa.workspace, plan)
    refute File.exists?(Path.join(qa.workspace, "recorder-started"))
  end

  test "requires the preflight digest and never relays unrecognized output", qa do
    :ok = Workflow.set_workflow_file_path(qa.workflow)
    preflight = Path.join(Path.dirname(qa.workflow), "recording-preflight")
    executable(preflight, ~s(printf '%s\n' '{"type":"project","result":{"status":"unexpected diagnostic"}}'))
    profile = Map.put(pin(qa.request.runner), "preflight", pin(preflight))

    assert AssignedQARecording.valid_profile?(pin(qa.request.runner))
    assert {:error, :qa_recording_preflight_unconfirmed} = AssignedQARecording.execute(profile, qa.workspace, %{})
    refute AssignedQARecording.reserved?(qa.workspace)

    File.write!(preflight, "# changed", [:append])
    refute AssignedQARecording.valid_profile?(profile)
    assert {:error, :qa_recording_unconfirmed} = AssignedQARecording.execute(profile, qa.workspace, %{})
    refute AssignedQARecording.reserved?(qa.workspace)
  end

  defp pin(path), do: %{"path" => path, "sha256" => Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)}

  defp create_probe(path, key) do
    executable(path, """
    now=$(date +%s)
    key=#{@key}
    if [ "$1" = codex ]; then key=#{key}; fi
    printf '{"type":"profile_identity","result":{"version":1,"provider":"%s","account_key":"%s","observed_at_ms":%s,"expires_at_ms":%s}}\n' "$1" "$key" "$((now * 1000))" "$((now * 1000 + 60000))"
    """)
  end

  defp executable(path, script) do
    File.write!(path, "#!/bin/sh\n" <> script <> "\n")
    File.chmod!(path, 0o700)
  end

  defp write_private(path, data) do
    File.write!(path, Jason.encode!(data))
    File.chmod!(path, 0o600)
  end
end
