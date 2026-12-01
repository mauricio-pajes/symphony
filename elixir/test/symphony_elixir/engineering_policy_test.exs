defmodule SymphonyElixir.EngineeringPolicyTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentRouter.Request
  alias SymphonyElixir.{EngineeringPolicy, InternalDispatch, InternalWorkflow}

  @repo "example/store"
  @catalog %{
    "version" => "1",
    "repositories" => %{
      @repo => [
        %{"id" => "scope", "guidance" => "Map each change to a criterion.", "paths" => [], "checks" => ["diff"]},
        %{"id" => "quotes", "guidance" => "Exercise both quote paths.", "paths" => ["src/quotes"], "checks" => ["quote-tests"]},
        %{"id" => "ownership", "guidance" => "Review which service owns pricing.", "paths" => [], "checks" => []}
      ],
      "example/console" => [
        %{"id" => "navigation", "guidance" => "Exercise navigation.", "paths" => [], "checks" => ["navigation-tests"]}
      ]
    }
  }
  @criteria %{"quote" => "criterion:1"}
  @checks %{"diff" => %{status: :pass, ref: "check:1"}, "quote-tests" => %{status: :pass, ref: "check:2"}}
  @outcome %{version: 1, status: :succeeded}

  setup do
    assert {:ok, policy} = EngineeringPolicy.select(@catalog, @repo)
    {@repo, policy_revision} = EngineeringPolicy.identity(policy)

    assert {:ok, run} =
             InternalWorkflow.new(%{
               run_id: "run-1",
               issue_id: "issue-1",
               project_id: "project-1",
               requirements_revision: "req-1",
               policy_revision: policy_revision,
               engineering_policy: policy,
               independent_review: true
             })

    {:ok, run, attempt} =
      run
      |> advance({:planning, "req-1", "plan-1", ["quote"]})
      |> advance({:implementation, "req-1", %{ref: "patch-1", revision: "work-1"}})
      |> InternalWorkflow.start("boot-1")

    binding = InternalWorkflow.engineering_binding(run)
    receipt = %{binding: binding, changed_paths: ["src/quotes/new.ex"], checks: @checks, waivers: %{}}
    %{run: run, attempt: attempt, receipt: receipt}
  end

  test "known exact repository keys select separate policies and policy edits change the revision" do
    assert {:error, :unknown_repository} = EngineeringPolicy.select(@catalog, "other/store")

    catalog = put_in(@catalog["repositories"][@repo], Enum.reverse(get_in(@catalog, ["repositories", @repo])))
    assert {:ok, before} = EngineeringPolicy.select(@catalog, @repo)
    assert {:ok, after_edit} = EngineeringPolicy.select(catalog, @repo)
    assert {:ok, console} = EngineeringPolicy.select(@catalog, "example/console")
    refute EngineeringPolicy.identity(before) == EngineeringPolicy.identity(after_edit)
    refute EngineeringPolicy.identity(before) == EngineeringPolicy.identity(console)
  end

  test "rejects an empty policy, duplicate rules, an invalid path and executable fields" do
    [rule | _] = @catalog["repositories"][@repo]
    assert {:error, :invalid_engineering_policy} = EngineeringPolicy.select(%{"version" => "v1"}, @repo)

    for rules <- [[], [rule, rule], [Map.put(rule, "paths", ["src/../quotes"])], [Map.put(rule, "command", "false")]] do
      assert {:error, :invalid_engineering_policy} = EngineeringPolicy.select(put_in(@catalog["repositories"][@repo], rules), @repo)
    end
  end

  test "rejects a different dispatch repository before acquiring a worker", %{run: run} do
    ready = %{run | status: :ready, active_attempt: nil}
    assert InternalWorkflow.engineering_binding(ready) == nil

    request = %Request{
      run_id: run.run_id,
      phase: :validation,
      policy_version: run.policy_revision,
      requirements_revision: run.requirements_revision,
      workspace_id: "unallocated",
      scope: %{repositories: ["example/console"]},
      profile_bindings: %{}
    }

    assert {:error, :engineering_repository_mismatch} =
             InternalDispatch.prepare(nil, nil, ready, "boot-1", "unallocated", %{request: request})
  end

  test "rejects an unchecked policy or a policy with a different pinned revision", %{run: run} do
    attrs = Map.from_struct(run)
    assert {:error, :invalid_workflow} = InternalWorkflow.new(%{attrs | engineering_policy: @catalog})
    assert {:error, :invalid_workflow} = InternalWorkflow.new(%{attrs | policy_revision: "different-policy"})
  end

  @tag :tmp_dir
  test "loads an operator JSON catalog and rejects oversized or invalid documents", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "policy.json")
    File.write!(path, Jason.encode!(@catalog))
    assert {:ok, policy} = EngineeringPolicy.load(path, @repo)
    assert {@repo, _revision} = EngineeringPolicy.identity(policy)

    for data <- ["[", String.duplicate(" ", 131_073)] do
      File.write!(path, data)
      assert {:error, :invalid_engineering_policy} = EngineeringPolicy.load(path, @repo)
    end
  end

  test "passes verified gates and carries the actual results and advice into review", context do
    assert {:ok, next, :dispatch} = settle(context, context.receipt)
    assert next.phase == :review
    assert %{open_criteria: [], engineering_report: %{rules: rules}} = InternalWorkflow.handoff(next)
    assert [%{status: :pass}, %{status: :pass}, %{status: :advisory}] = rules

    correction = advance(next, {:review, "req-1", "work-1", {:changes_requested, "finding-1"}}, :changes_requested)
    assert %{engineering_report: nil, open_criteria: ["quote"]} = InternalWorkflow.handoff(correction)
  end

  test "blocks a native failure or a missing scoped check", context do
    receipt = context.receipt
    failed_check = %{status: :fail, ref: "check:3"}
    failed = put_in(receipt.checks["quote-tests"], failed_check)
    missing = update_in(receipt.checks, &Map.delete(&1, "quote-tests"))

    for {receipt, status} <- [{failed, :fail}, {missing, :unknown}] do
      assert {:ok, next, {:park, :engineering_checks_blocked}} = settle(context, receipt)
      assert next.phase == :validation
      assert %{open_criteria: ["quote"], engineering_report: report} = InternalWorkflow.handoff(next)
      assert %{rules: [_, %{status: ^status}, _]} = report
    end
  end

  test "applies path scoping to whole path components and still enforces shared rules", context do
    receipt = %{context.receipt | changed_paths: ["src/quotes_archive/documentation.md"], checks: Map.take(@checks, ["diff"])}
    policy = context.run.engineering_policy
    assert {:ok, ["diff", "quote-tests"]} = EngineeringPolicy.required_checks(policy, context.receipt.changed_paths)
    assert {:ok, ["diff"]} = EngineeringPolicy.required_checks(policy, receipt.changed_paths)
    assert {:error, :invalid_changed_paths} = EngineeringPolicy.required_checks(policy, ["/unexpected"])
    assert {:ok, next, :dispatch} = settle(context, receipt)
    assert %{rules: [%{status: :pass}, %{status: :not_applicable}, %{status: :advisory}]} = next.engineering_report

    assert {:ok, _run, {:park, :engineering_checks_blocked}} = settle(context, %{receipt | checks: %{}})
    assert {:ok, next, :dispatch} = settle(context, %{receipt | changed_paths: []})
    assert %{rules: [%{status: :pass}, %{status: :not_applicable}, %{status: :advisory}]} = next.engineering_report
  end

  test "preserves evidence for an owner waiver scoped to the same validation", context do
    receipt = context.receipt
    failed = put_in(receipt.checks["quote-tests"], %{status: :fail, ref: "failure-1"})
    receipt = %{failed | waivers: %{"quotes" => "decision-1"}}

    assert {:ok, next, :dispatch} = settle(context, receipt)

    assert %{rules: [_, %{status: :waived, waiver: "decision-1", checks: %{"quote-tests" => %{status: :fail}}}, _]} =
             next.engineering_report

    assert {:ok, _, {:park, :unverified_phase}} = settle(context, put_in(receipt.binding.artifact_revision, "work-2"))
  end

  test "rejects stale, incomplete, or foreign validation receipts", context do
    receipt = context.receipt

    for field <- Map.keys(receipt.binding) do
      assert {:ok, _, {:park, :unverified_phase}} = settle(context, put_in(receipt.binding[field], "stale"))
    end

    for paths <- [nil, ["../escape"], ["/absolute"], ["path//double"]] do
      assert {:ok, _, {:park, :unverified_phase}} = settle(context, %{context.receipt | changed_paths: paths})
    end

    for checks <- [nil, %{"diff" => :pass}, %{"diff" => %{status: :pass, ref: ""}}] do
      assert {:ok, _, {:park, :unverified_phase}} = settle(context, %{receipt | checks: checks})
    end

    assert {:ok, _, {:park, :unverified_phase}} =
             InternalWorkflow.record(context.run, context.attempt.id, @outcome, {:validation, "req-1", "work-1", @criteria})

    assert {:ok, _, {:park, :unverified_phase}} =
             InternalWorkflow.record(context.run, context.attempt.id, @outcome, {:validation, "req-1", "work-1", %{}, context.receipt})
  end

  test "a new validation attempt keeps earlier results out of the handoff and rejects replays", context do
    receipt = %{context.receipt | checks: %{}}
    assert {:ok, parked, {:park, :engineering_checks_blocked}} = settle(context, receipt)
    assert parked.engineering_report
    assert {:ok, ready} = InternalWorkflow.resume(parked, %{requirements_revision: "req-1", workspace_revision: "work-1"})
    assert {:ok, running, attempt} = InternalWorkflow.start(ready, "boot-1")
    assert attempt.handoff.engineering_report == nil
    assert {:ok, _, {:park, :unverified_phase}} = settle(%{context | run: running, attempt: attempt}, context.receipt)
  end

  defp settle(context, receipt) do
    InternalWorkflow.record(context.run, context.attempt.id, @outcome, {:validation, "req-1", "work-1", @criteria, receipt})
  end

  defp advance(run, verification, status \\ :succeeded) do
    {:ok, running, attempt} = InternalWorkflow.start(run, "boot-1")
    {:ok, next, :dispatch} = InternalWorkflow.record(running, attempt.id, %{version: 1, status: status}, verification)
    next
  end
end
