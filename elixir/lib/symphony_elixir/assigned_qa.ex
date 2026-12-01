defmodule SymphonyElixir.AssignedQA do
  @moduledoc """
  Operator-triggered planning for QA of an externally owned candidate.

  Provider output is advisory. Preparing a QA run does not execute a scenario
  or grant tracker, repository, deployment, or desktop write access.
  """

  alias SymphonyElixir.{AgentEnrollment, AgentRouter, HeadlessAgent}
  alias SymphonyElixir.AgentRouter.Request

  @roles [
    {:diff, :codex, :review, "Compare requirements to the exact diff. Identify critical behavior and evidence gaps."},
    {:plan, :gemini, :test, "Map all criteria and the original demo to concrete cases. Add relevant boundaries and fixture prerequisites."},
    {:audit, :claude, :review, "Independently challenge the planned coverage and identify stale evidence, missing cases and unsafe fixtures."}
  ]

  @doc "Routes all three read-only roles before admitting the interactive QA handoff."
  @spec preflight(map()) :: {:ok, [map()]} | {:error, term()}
  def preflight(context) do
    with {:ok, enrollment} <- AgentEnrollment.load(context.enrollment),
         slots = Map.new(enrollment.profiles, &{{&1.provider, &1.account_key}, %{running: 0, limit: 1}}),
         {:ok, current, availability} <- AgentEnrollment.observe(context.enrollment, context.workspace, slots),
         true <- current.revision == enrollment.revision do
      decisions = Enum.map(@roles, &decide(&1, context, current, availability))

      if Enum.all?(decisions, &match?({:ok, _decision}, &1)),
        do: {:ok, Enum.map(decisions, &elem(&1, 1))},
        else: {:error, {:qa_profiles_unavailable, Enum.map(decisions, &decision_status/1)}}
    else
      _unconfirmed -> {:error, :qa_enrollment_unconfirmed}
    end
  end

  @doc "Produces a read-only planning packet for an authenticated interactive executor."
  @spec prepare(map()) :: {:ok, map()} | {:error, term()}
  def prepare(context) do
    with {:ok, decisions} <- preflight(context),
         {:ok, analyses} <- analyze(context, decisions) do
      {:ok,
       %{
         status: "awaiting_recording",
         source_revision: context.source_revision,
         source: Map.take(context.source, ~w(ticket candidate deployed_build environment original_demo demo_observations criteria)),
         analyses: analyses,
         evidence: []
       }}
    end
  end

  defp decide({phase, provider, capability, instructions}, context, enrollment, availability) do
    request = %Request{
      run_id: context.source_revision,
      phase: phase,
      policy_version: enrollment.revision,
      requirements_revision: context.source_revision,
      workspace_id: context.workspace,
      scope: Map.put(context.scope, :access, :read),
      profile_bindings: Map.take(enrollment.bindings, [provider]),
      required_capabilities: [capability]
    }

    case AgentRouter.route(request, enrollment.profiles, availability) do
      {:ok, decision} ->
        {:ok, %{phase: phase, target: decision.target, instructions: instructions, enrollment_revision: enrollment.revision}}

      {_state, decision} ->
        reasons = Enum.map(decision.alternatives, & &1.reason)
        {:error, %{phase: phase, provider: provider, reason: decision.reason, details: Enum.uniq(reasons)}}
    end
  end

  defp decision_status({:ok, decision}), do: %{phase: decision.phase, provider: decision.target.provider, reason: :available}
  defp decision_status({:error, decision}), do: decision

  defp analyze(context, decisions) do
    Enum.reduce_while(decisions, {:ok, []}, fn decision, {:ok, reports} ->
      payload = %{target: decision.target, instructions: decision.instructions, source: context.source, handoffs: Enum.reverse(reports)}

      case invoke(context, decision, payload) do
        {:ok, %{"summary" => summary}} when is_binary(summary) and byte_size(summary) in 1..24_576 ->
          {:cont, {:ok, [%{phase: decision.phase, provider: decision.target.provider, summary: summary} | reports]}}

        _unconfirmed ->
          {:halt, {:error, {:qa_analysis_unconfirmed, decision.phase}}}
      end
    end)
    |> case do
      {:ok, reports} -> {:ok, Enum.reverse(reports)}
      error -> error
    end
  end

  defp invoke(context, decision, payload) do
    with {:ok, current} <- preflight(context),
         true <- decision in current,
         {:ok, output} <-
           HeadlessAgent.isolated(:project_runner, [context.runner, "--assigned-qa", context.workspace], context.workspace, Jason.encode!(payload), 510_000) do
      Jason.decode(output)
    end
  end
end
