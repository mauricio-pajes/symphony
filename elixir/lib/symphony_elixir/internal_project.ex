defmodule SymphonyElixir.InternalProject do
  @moduledoc """
  Operator-owned effects for a selected real repository.

  InternalPilot remains the sole scheduler and journal owner. This adapter
  supplies observations, authenticated snapshot work and drained evidence;
  it never advances the reducer or changes tracker state.
  """

  import Bitwise
  alias SymphonyElixir.AgentEnrollment
  alias SymphonyElixir.AgentRouter
  alias SymphonyElixir.AgentRouter.Request
  alias SymphonyElixir.AgentRouting
  alias SymphonyElixir.EngineeringPolicy
  alias SymphonyElixir.HeadlessAgent
  alias SymphonyElixir.InternalPilotEvidence
  alias SymphonyElixir.InternalProjectProgress
  alias SymphonyElixir.InternalReviewVideo
  alias SymphonyElixir.InternalWorkflow
  alias SymphonyElixir.Jira.Client, as: Jira
  alias SymphonyElixir.Linear.InternalPilot, as: Linear
  alias SymphonyElixir.OperatorIntake

  @providers %{
    understanding: :gemini,
    investigation: :gemini,
    planning: :gemini,
    implementation: :codex,
    validation: :codex,
    review: :claude,
    demo: :gemini
  }
  @capabilities %{
    understanding: :research,
    investigation: :research,
    planning: :research,
    implementation: :implement,
    validation: :test,
    review: :review,
    demo: :test
  }

  @spec validate(map()) :: :ok | {:error, :invalid_project_config}
  def validate(config) do
    settings = config.agent.internal_pilot
    pilot = %{config: {settings, config.tracker, config.workspace, config.worker, config.agent.operator}}

    with true <- config.tracker.kind == "linear" and config.tracker.endpoint == "https://api.linear.app/graphql",
         true <- config.worker.ssh_hosts == [] and config.server.host == "127.0.0.1",
         true <- is_map(config.agent.operator) and Path.type(config.workspace.root) == :absolute,
         true <- is_binary(config.tracker.project_slug) and config.tracker.project_slug != "",
         true <- Enum.all?(["Todo", "In Progress"], &(&1 in config.tracker.active_states)),
         true <- "Human Review" not in (config.tracker.active_states ++ config.tracker.terminal_states),
         true <- settings["jira_intake"] == config.agent.jira_intake and is_map(settings["jira_intake"]),
         true <- Enum.all?(~w(issue_id in_progress_state_id human_review_state_id), &SymphonyElixir.OperatorAccess.uuid?(settings[&1])),
         true <- settings["in_progress_state_id"] != settings["human_review_state_id"],
         true <- Enum.all?(~w(publication_runner review_runner readiness_runner), &is_nil(settings[&1])),
         true <- Enum.all?(~w(state_directory docker_socket project_profile), &(is_binary(settings[&1]) and Path.type(settings[&1]) == :absolute)),
         true <- is_binary(settings["image"]) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, settings["image"]),
         {:ok, profile} <- profile(pilot),
         {:ok, _enrollment} <- AgentEnrollment.load(profile["enrollment"]),
         {:ok, _policy} <- policy(pilot),
         :ok <- SymphonyElixir.OperatorAccess.validate(config) do
      :ok
    else
      _invalid -> {:error, :invalid_project_config}
    end
  end

  @spec profile(map()) :: {:ok, map()} | {:error, :project_profile_unconfirmed}
  def profile(pilot) do
    settings = elem(pilot.config, 0)

    with path when is_binary(path) <- settings["project_profile"],
         {:ok, %{type: :directory, mode: parent, uid: uid}} <- File.lstat(Path.dirname(path)),
         {:ok, %{type: :regular, links: 1, mode: mode, uid: ^uid, size: size}} <- File.lstat(path),
         true <- band(parent, 0o077) == 0 and band(mode, 0o077) == 0 and size < 131_072,
         {:ok, bytes} <- File.read(path),
         {:ok, profile} <- Jason.decode(bytes),
         :ok <- validate_profile(profile) do
      {:ok, Map.put(profile, "revision", digest(bytes))}
    else
      _invalid -> {:error, :project_profile_unconfirmed}
    end
  end

  defp validate_profile(%{"version" => 1, "repository" => repo, "data_class" => data_class} = profile) do
    paths = Enum.map(~w(runner enrollment policy native_registry context_file demo_executor), &profile[&1])
    criteria = profile["criteria"]
    instructions = profile["instruction_paths"]

    with true <- Enum.all?([repo, data_class], &(is_binary(&1) and byte_size(&1) in 1..128)),
         true <- Enum.all?(paths, &(is_binary(&1) and Path.type(&1) == :absolute)),
         true <- is_binary(profile["jira_url"]) and String.starts_with?(profile["jira_url"], "https://"),
         true <- is_list(instructions) and instructions != [] and length(instructions) <= 32,
         true <- Enum.all?(instructions, &(is_binary(&1) and Path.type(&1) == :absolute)),
         true <- is_map(criteria) and map_size(criteria) in 1..32,
         true <- Enum.all?(criteria, &valid_criterion?/1),
         {:ok, %{type: :regular, mode: mode}} <- File.lstat(profile["runner"]),
         true <- band(mode, 0o111) != 0 and band(mode, 0o022) == 0,
         {:ok, enrollment} <- AgentEnrollment.load(profile["enrollment"]),
         true <- is_map(profile["pinned_files"]),
         true <- Enum.all?(paths ++ instructions ++ [enrollment.probe], &Map.has_key?(profile["pinned_files"], &1)),
         true <- valid_demo_origin?(profile["demo_config"]) do
      pinned_files(profile["pinned_files"])
    else
      _invalid -> :error
    end
  end

  defp validate_profile(_profile), do: :error

  defp valid_demo_origin?(%{"origin" => origin}) when is_binary(origin) do
    case URI.parse(origin) do
      %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: path} ->
        is_binary(host) and path in [nil, "/"]

      _invalid ->
        false
    end
  end

  defp valid_demo_origin?(_invalid), do: false

  defp valid_criterion?({id, text}) do
    Regex.match?(~r/\A[a-z0-9-]{1,64}\z/, id) and is_binary(text) and byte_size(text) in 1..512
  end

  @spec policy(map()) :: {:ok, EngineeringPolicy.t()} | {:error, term()}
  def policy(pilot) do
    with {:ok, profile} <- profile(pilot),
         {:ok, bytes} <- File.read(profile["policy"]),
         {:ok, document} <- Jason.decode(bytes) do
      document = Map.put(document, "version", profile["revision"])
      EngineeringPolicy.select(document, profile["repository"])
    end
  end

  @spec requirements(map(), map()) :: {:ok, map()} | {:error, :operator_source_unconfirmed}
  def requirements(pilot, item) do
    {settings, tracker, _workspace, _worker, operator} = pilot.config
    config = %{agent: %{operator: operator, internal_pilot: settings, jira_intake: settings["jira_intake"]}}

    with {:ok, profile} <- profile(pilot),
         true <- item.team_id == operator["team_id"] and tracker.kind == "linear",
         {:ok, record} <- OperatorIntake.registered_source(config, item.issue.id, profile["jira_url"]),
         {:ok, %{context: context, description: description}} <- Jira.fetch_linked_issue(profile["jira_url"], settings["jira_intake"]) do
      revision = digest(Jason.encode!([record["source"], context, record["context"], profile["revision"]]))
      source_revision = digest(Jason.encode!([item.issue.id, item.team_id, item.issue.title, revision]))

      {:ok,
       %{
         revision: revision,
         source_revision: source_revision,
         source: record["source"],
         context: context,
         description: description,
         owner_context: record["context"]
       }}
    else
      _unconfirmed -> {:error, :operator_source_unconfirmed}
    end
  end

  @spec seed(map()) :: :ok | {:error, term()}
  def seed(pilot) do
    with {:ok, %{"status" => "ready"}} <- invoke(pilot, :seed, %{}), do: :ok
  end

  @spec observe(map()) :: {:ok, InternalWorkflow.artifact() | nil} | {:error, term()}
  def observe(pilot) do
    with {:ok, result} <- invoke(pilot, :observe, %{}), do: artifact(result)
  end

  @spec capture(map(), String.t()) :: :ok | {:error, term()}
  def capture(pilot, logs) do
    with {:ok, %{"recorded" => true}} <- invoke(pilot, :capture_validation, %{logs: logs, run: run_input(pilot)}), do: :ok
  end

  @spec stage(map()) :: {:ok, map()} | {:error, term()}
  def stage(pilot) do
    phase = pilot.run.phase
    provider = @providers[phase]

    with {:ok, profile} <- profile(pilot),
         {:ok, packet} <- requirements(pilot, pilot.item),
         true <- packet.revision == pilot.run.requirements_revision,
         {:ok, enrollment} <- AgentEnrollment.load(profile["enrollment"]),
         slots = Map.new(enrollment.profiles, &{{&1.provider, &1.account_key}, %{running: 0, limit: 1}}),
         {:ok, enrollment, availability} <- AgentEnrollment.observe(profile["enrollment"], pilot.workspace, slots),
         request = request(pilot, profile, provider, enrollment.bindings),
         {:ok, decision} <- AgentRouter.route(request, enrollment.profiles, availability),
         {:ok, classifier} <- classifier(pilot, packet, request, enrollment, availability),
         {:ok, handoff} <- handoff(pilot),
         input = %{phase: phase, target: decision.target, classifier: classifier, packet: packet, handoff: handoff, run: run_input(pilot)},
         {:ok, data} <- invoke(pilot, :stage, input),
         true <- is_map(data),
         {:ok, current, refreshed} <- AgentEnrollment.observe(profile["enrollment"], pilot.workspace, slots),
         true <- current.revision == enrollment.revision do
      {:ok, %{data: data, decision: decision, request: request, profiles: current.profiles, availability: refreshed}}
    else
      false -> {:error, :project_source_changed}
      {:wait, _decision} -> {:error, :project_provider_waiting}
      {:blocked, _decision} -> {:error, :project_provider_unavailable}
      {:error, _reason} = error -> error
      _invalid -> {:error, :project_phase_unconfirmed}
    end
  end

  defp classifier(%{run: %{phase: :understanding}} = pilot, packet, request, enrollment, availability) do
    if AgentRouting.scope_unclear?(pilot.item.issue, packet.description) do
      scoped = %{request | profile_bindings: Map.take(enrollment.bindings, [:codex])}

      with {:ok, decision} <- AgentRouter.route(scoped, enrollment.profiles, availability), do: {:ok, decision.target}
    else
      {:ok, nil}
    end
  end

  defp classifier(_pilot, _packet, _request, _enrollment, _availability), do: {:ok, nil}

  @spec routing(map()) :: map()
  def routing(%{proposal: step} = pilot) do
    # Only deterministic local work remains; preserve the actual last identity
    # observation rather than inventing a new authenticated profile.
    request = step.request
    command = step.data["command"]
    routing = %{request: request, profiles: step.profiles, availability: step.availability, command_for: fn _ -> command(command, pilot.image) end}

    if pilot.run.phase == :validation do
      Map.put(routing, :native_validation, %{registry: step.data["native_registry"], changed_paths: step.data["changed_paths"]})
    else
      routing
    end
  end

  @spec verify(map()) :: InternalWorkflow.verification() | nil
  def verify(pilot) do
    with {:ok, profile} <- profile(pilot),
         {:ok, packet} <- requirements(pilot, pilot.item),
         true <- packet.revision == pilot.run.requirements_revision do
      verify_phase(pilot, profile)
    else
      _changed -> nil
    end
  end

  defp verify_phase(%{run: %{phase: phase, requirements_revision: req}} = pilot, _profile) when phase in [:understanding, :investigation] do
    with {:ok, ref} <- save(pilot, phase, pilot.proposal.data), do: {phase, req, ref}
  end

  defp verify_phase(%{run: %{phase: :planning, requirements_revision: req}} = pilot, profile) do
    data = Map.merge(pilot.proposal.data, %{"revision" => req, "summary" => pilot.proposal.data["summary"]})
    with {:ok, ref} <- save(pilot, :plan, data), do: {:planning, req, ref, Enum.sort(Map.keys(profile["criteria"]))}
  end

  defp verify_phase(%{run: %{phase: :implementation, requirements_revision: req}} = pilot, _profile) do
    with {:ok, result} <- invoke(pilot, :accept, %{run: run_input(pilot), staged: pilot.proposal.data}),
         {:ok, artifact} when not is_nil(artifact) <- artifact(result) do
      {:implementation, req, artifact}
    else
      _unconfirmed -> nil
    end
  end

  defp verify_phase(%{run: %{phase: phase, artifact: candidate, requirements_revision: req}} = pilot, _profile) do
    case observe(pilot) do
      {:ok, ^candidate} -> verify_candidate(pilot, phase, req, candidate.revision)
      _changed -> nil
    end
  end

  defp verify_candidate(pilot, :validation, req, revision) do
    refs = Map.new(pilot.run.criteria, &{&1, "native:" <> revision <> ":" <> &1})
    {:validation, req, revision, refs}
  end

  defp verify_candidate(pilot, :review, req, revision) do
    data = Map.put(pilot.proposal.data, "revision", revision)
    verdict = %{"approved" => :approved, "changes_requested" => :changes_requested}[data["verdict"]]

    with true <- not is_nil(verdict),
         {:ok, ref} <- save(pilot, :review, data) do
      {:review, req, revision, {verdict, ref}}
    end
  end

  defp verify_candidate(pilot, :demo, req, revision) do
    with {:ok, _description} <- description(pilot, pilot.item),
         {:ok, ref} <- save(pilot, :demo, pilot.proposal.data) do
      {:demo, req, revision, ref}
    else
      _unconfirmed -> nil
    end
  end

  @spec restore(map(), InternalWorkflow.t()) :: {:ok, map()} | {:error, term()}
  def restore(pilot, run) do
    with {:ok, _handoff} <- handoff(%{pilot | run: run}),
         {:ok, demo} <- fetch(pilot, run, :demo, run.demo_ref) do
      {:ok, %{pilot | proposal: nil, demo_evidence: demo}}
    end
  end

  @spec publish_progress(map()) :: :ok | {:error, :pilot_workpad_unconfirmed}
  def publish_progress(%{item: item, scope: scope, run: run} = pilot) do
    with true <- item.state_id == scope.progress_id,
         description when is_binary(description) <- item.issue.description,
         {:ok, summary} <- understanding_summary(pilot) do
      text = InternalProjectProgress.render(description, run.phase, summary)

      if InternalReviewVideo.same_description?(item.issue.description, text) do
        :ok
      else
        write_progress(scope, item, text)
      end
    else
      _unconfirmed -> {:error, :pilot_workpad_unconfirmed}
    end
  end

  defp write_progress(scope, item, text) do
    with {:ok, ^item} <- Linear.read(scope),
         _response <- Linear.stage_review(scope, text),
         {:ok, current} <- Linear.read(scope),
         true <- current.state_id == item.state_id and current.team_id == item.team_id and current.issue.title == item.issue.title,
         true <- InternalReviewVideo.same_description?(current.issue.description, text) do
      :ok
    else
      _unconfirmed -> {:error, :pilot_workpad_unconfirmed}
    end
  end

  defp understanding_summary(%{run: run} = pilot) do
    with {:ok, evidence} <- fetch(pilot, run, :understanding, run.understanding_ref) do
      {:ok, if(evidence, do: evidence["summary"])}
    end
  end

  @spec description(map(), map()) :: {:ok, String.t()} | {:error, :project_demo_unconfirmed}
  def description(pilot, item) do
    data = pilot.demo_evidence || (pilot.proposal && pilot.proposal.data)

    with {:ok, profile} <- profile(pilot),
         %{"revision" => revision, "video_url" => video, "video_sha256" => sha, "client" => client, "request_links" => links} <- data,
         true <- valid_demo_evidence?(pilot, profile, revision, video, sha, client, links),
         {:ok, %{"verified" => true, "application_logs" => logs, "diff_summary" => diff, "diff_sha256" => diff_sha, "native_validation" => native}} <-
           invoke(pilot, :verify_demo, %{evidence: data, run: run_input(pilot)}),
         true <- valid_report_evidence?(logs, diff, diff_sha, native),
         {:ok, summary} <- understanding_summary(pilot) do
      checks = profile["criteria"] |> Enum.sort() |> Enum.map_join("\n", fn {_id, text} -> "- [x] " <> text end)
      refs = Enum.map_join(links, "\n", &"- [Base API request; local values shown in the video](#{&1})")

      evidence =
        "## Acceptance criteria\n\n#{checks}\n\n## Changes\n\nCandidate: `#{revision}`. Diff SHA-256: `#{diff_sha}`. The isolated candidate and full diff are retained for owner review.\n\n```text\n#{diff}\n```\n\n## Validation\n\nRepository-native checks passed on the candidate above. Bounded original check output:\n\n```text\n#{native}\n```\n\n#{refs}\n\n## Application logs\n\nOriginal output from the recorded local scenarios. The local HTTP transport dispatches the application's SQS consumer; cloud gateway and queue delivery are outside this local proof.\n\n```json\n#{logs}\n```\n\n## Demo\n\n![Demo (MP4)](#{video})\n"

      {:ok, InternalProjectProgress.review(item.issue.description, pilot.run.phase, summary, evidence)}
    else
      _invalid -> {:error, :project_demo_unconfirmed}
    end
  end

  defp valid_demo_evidence?(pilot, profile, revision, video, sha, client, links) do
    revision == pilot.run.artifact.revision and client == profile["demo_client"] and
      SymphonyElixir.InternalPilotInventory.asset?(video) and is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{64}\z/, sha) and
      is_list(links) and links != [] and Enum.all?(links, &allowed_demo_link?(&1, profile))
  end

  defp valid_report_evidence?(logs, diff, diff_sha, native) do
    is_binary(logs) and byte_size(logs) in 1..16_384 and
      is_binary(diff) and byte_size(diff) <= 2_048 and
      is_binary(native) and byte_size(native) <= 4_096 and
      is_binary(diff_sha) and Regex.match?(~r/\A[0-9a-f]{64}\z/, diff_sha)
  end

  defp allowed_demo_link?(link, profile) when is_binary(link) do
    origin = URI.parse(profile["demo_config"]["origin"])

    case URI.parse(link) do
      %URI{scheme: "https", userinfo: nil, query: nil, fragment: nil, path: path} = uri when is_binary(path) ->
        {uri.host, uri.port} == {origin.host, origin.port} and Regex.match?(~r/\A\/r\/[A-Za-z0-9_-]{4,64}\z/, path)

      _invalid ->
        false
    end
  end

  defp allowed_demo_link?(_link, _profile), do: false

  @spec eligible?(map(), map()) :: boolean()
  def eligible?(pilot, item) do
    with {:ok, profile} <- profile(pilot), body when is_binary(body) <- item.issue.description do
      first = body |> String.split("\n", parts: 2) |> hd() |> String.trim()
      url = profile["jira_url"]
      first in [url, "<#{url}>", "[#{url}](#{url})", "[#{url}](<#{url}>)"]
    else
      _invalid -> false
    end
  end

  defp request(pilot, profile, provider, bindings) do
    %Request{
      run_id: pilot.run.run_id,
      phase: pilot.run.phase,
      policy_version: pilot.run.policy_revision,
      requirements_revision: pilot.run.requirements_revision,
      workspace_id: "resolve-before-launch",
      scope: %{
        project: pilot.run.project_id,
        repositories: [profile["repository"]],
        data_class: profile["data_class"],
        workspace_policy: "isolated",
        access: if(pilot.run.phase == :implementation, do: :write, else: :read)
      },
      profile_bindings: Map.take(bindings, [provider]),
      required_capabilities: [@capabilities[pilot.run.phase]],
      independent_from: if(pilot.run.phase == :review, do: :codex)
    }
  end

  defp command(%{"image" => image, "argv" => [_ | _] = argv}, image), do: {:ok, %{image: image, argv: argv, protect_git: true}}
  defp command(_command, _image), do: {:error, :project_command_unconfirmed}

  defp artifact(%{"artifact" => nil}), do: {:ok, nil}

  defp artifact(%{"artifact" => %{"ref" => ref, "revision" => revision, "heads" => heads}}) when is_map(heads) do
    heads = Map.new(heads, fn {repo, commits} -> {repo, %{base: commits["base"], head: commits["head"]}} end)
    {:ok, %{ref: ref, revision: revision, heads: heads}}
  end

  defp artifact(_invalid), do: {:error, :project_artifact_unconfirmed}

  defp handoff(pilot) do
    run = pilot.run
    review_ref = run.review_ref || (run.correction && run.correction.findings_ref)

    refs = [
      {:understanding, run.understanding_ref},
      {:investigation, run.investigation_ref},
      {:plan, run.plan_ref},
      {:review, review_ref}
    ]

    Enum.reduce_while(refs, {:ok, %{}}, fn {kind, ref}, {:ok, acc} ->
      case fetch(pilot, run, kind, ref) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, kind, value)}}
        error -> {:halt, error}
      end
    end)
  end

  defp fetch(_pilot, _run, _kind, nil), do: {:ok, nil}
  defp fetch(pilot, run, kind, ref), do: InternalPilotEvidence.fetch(pilot.journal.root, run, kind, ref)
  defp save(pilot, kind, data), do: InternalPilotEvidence.put(pilot.journal.root, pilot.run, kind, data)
  defp run_input(pilot), do: Map.take(pilot.run, [:run_id, :issue_id, :phase, :requirements_revision, :policy_revision, :artifact, :correction])

  defp invoke(pilot, operation, input) do
    with {:ok, profile} <- profile(pilot),
         payload = Map.merge(input, %{operation: operation, workspace: pilot.workspace, profile_revision: profile["revision"]}),
         {:ok, output} <- HeadlessAgent.isolated(:project_runner, [profile["runner"]], pilot.workspace, Jason.encode!(payload), invocation_timeout(pilot, operation)),
         {:ok, result} when is_map(result) <- Jason.decode(output) do
      {:ok, result}
    else
      _unconfirmed -> {:error, :project_adapter_unavailable}
    end
  end

  defp invocation_timeout(%{run: %{phase: :demo}}, :stage), do: 1_900_000
  defp invocation_timeout(_pilot, _operation), do: 600_000

  defp pinned_files(files) when is_map(files) and map_size(files) in 1..64 do
    if Enum.all?(files, &pinned_file?/1), do: :ok, else: :error
  end

  defp pinned_files(_files), do: :error

  defp pinned_file?({path, expected}) do
    with true <- Path.type(path) == :absolute,
         {:ok, %{type: :regular, mode: mode}} <- File.lstat(path),
         true <- band(mode, 0o022) == 0,
         {:ok, bytes} <- File.read(path) do
      digest(bytes) == expected
    else
      _changed -> false
    end
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
