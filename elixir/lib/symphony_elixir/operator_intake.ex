defmodule SymphonyElixir.OperatorIntake do
  @moduledoc """
  Resolves canonical Jira identity, reconciles scoped Linear intake, and keeps
  operator context in the private host directory.
  """

  import Bitwise
  alias SymphonyElixir.Jira.Client, as: Jira
  alias SymphonyElixir.Linear.Client, as: Linear
  alias SymphonyElixir.OperatorAccess

  @scope """
  query SymphonyOperatorScope($project: String!, $state: String!) {
    viewer { id }
    organization { id }
    project(id: $project) { id slugId archivedAt teams(first: 100) { nodes { id } } }
    workflowState(id: $state) { id type name team { id archivedAt } }
  }
  """

  @fields "id identifier url description archivedAt team { id } project { id } state { name }"
  @lookup """
  query SymphonyOperatorLookup($id: ID!, $team: ID!, $project: ID!, $links: [IssueFilter!]!) {
    exact: issues(filter: { id: { in: [$id] } }, includeArchived: true, first: 2) {
      nodes { #{@fields} } pageInfo { hasNextPage }
    }
    linked: issues(filter: { team: { id: { in: [$team] } }, project: { id: { in: [$project] } },
                             or: $links }, includeArchived: true, first: 2) {
      nodes { #{@fields} } pageInfo { hasNextPage }
    }
  }
  """

  @status """
  query SymphonyOperatorIssue($id: ID!) {
    issues(filter: { id: { in: [$id] } }, includeArchived: true, first: 2) {
      nodes { #{@fields} } pageInfo { hasNextPage }
    }
  }
  """

  @create """
  mutation SymphonyOperatorCreate($input: IssueCreateInput!) {
    issueCreate(input: $input) { success issue { id } }
  }
  """

  @max_context 4_096
  @max_record 32_768
  @fixture_jira %{
    "base_url" => "https://jira.fixture.test",
    "project_key" => "PILOT",
    "email" => "fixture@example.test",
    "api_token" => "fixture"
  }

  @doc "Returns the stable UUID for one source issue in one target workspace, team and project."
  @spec issue_id(map(), map()) :: String.t()
  def issue_id(profile, jira) do
    parts = [profile["workspace_id"], profile["team_id"], profile["project_id"], jira.origin, jira.id]

    <<one::32, two::16, _::4, ver::12, _::2, four::14, five::48, _::binary>> =
      :crypto.hash(:sha256, Jason.encode!(parts))

    [<<one::32>>, <<two::16>>, <<4::4, ver::12>>, <<2::2, four::14>>, <<five::48>>]
    |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end

  @doc "Registers or recovers the only Linear issue for an authorized source."
  @spec register(map(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def register(config, reference, context) do
    profile = config.agent.operator

    with true <- valid_context?(context),
         {:ok, jira} <- jira_identity(config, reference),
         :ok <- verify_scope(config),
         id = issue_id(profile, jira),
         {:ok, found} <- lookup(config, jira, id),
         {:ok, task_id} <- destination_id(config, found, id),
         :ok <- record_context(profile, task_id, jira, context),
         {:ok, issue} <- ensure_issue(config, jira, id, found) do
      {:ok, Map.put(public_issue(issue), :jira, jira.url)}
    else
      false -> {:error, :invalid_context}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads a Linear issue within the verified operator scope."
  @spec status(map(), String.t()) :: {:ok, map()} | {:error, atom()}
  def status(config, id) do
    with :ok <- verify_scope(config),
         {:ok, %{"issues" => %{"nodes" => [issue], "pageInfo" => %{"hasNextPage" => false}}}} <-
           graphql(config, @status, %{id: id}),
         true <- scoped_issue?(issue, config.agent.operator) and issue["id"] == id do
      {:ok, public_issue(issue)}
    else
      {:error, reason} -> {:error, reason}
      _unconfirmed -> {:error, :linear_issue_unconfirmed}
    end
  end

  defp jira_identity(config, reference) do
    {provider, opts} =
      if OperatorAccess.fixture?(config.agent.internal_pilot) do
        {@fixture_jira, [request_fun: &fixture_issue/5]}
      else
        {config.agent.jira_intake, []}
      end

    expected = config.agent.operator["jira_project_id"]

    case Jira.intake_identity(reference, provider, opts) do
      {:ok, %{project_id: ^expected} = jira} -> {:ok, jira}
      _unconfirmed -> {:error, :jira_source_unconfirmed}
    end
  end

  @doc "Reads the private registration only when the observed Linear issue and Jira identity still match."
  @spec registered_source(map(), String.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def registered_source(config, id, reference) do
    with profile when is_map(profile) <- config.agent.operator,
         true <- OperatorAccess.uuid?(id),
         {:ok, jira} <- jira_identity(config, reference),
         expected = source_record(jira),
         {:ok, %{"issue_id" => ^id, "source" => ^expected, "context" => context} = record} <-
           read_context(context_path(profile, id)),
         true <- valid_context?(context) do
      {:ok, record}
    else
      _unconfirmed -> {:error, :operator_source_unconfirmed}
    end
  end

  defp fixture_issue("GET", "/rest/api/3/issue/PILOT-" <> number, _query, nil, _settings)
       when number in ["1", "4", "5", "7"] do
    {:ok,
     %{
       status: 200,
       body: %{
         "id" => "1000" <> number,
         "key" => "PILOT-" <> number,
         "fields" => %{"project" => %{"id" => "100", "key" => "PILOT"}, "updated" => "fixture-1"}
       }
     }}
  end

  defp fixture_issue(_method, _path, _query, _body, _settings), do: {:error, :fixture_issue_not_found}

  defp verify_scope(config) do
    %{"viewer_id" => viewer, "workspace_id" => workspace, "team_id" => team, "project_id" => project, "state_id" => state} =
      config.agent.operator

    slug = config.tracker.project_slug

    with {:ok, data} <- graphql(config, @scope, %{project: project, state: state}),
         %{
           "viewer" => %{"id" => ^viewer},
           "organization" => %{"id" => ^workspace},
           "project" => %{"id" => ^project, "slugId" => ^slug, "archivedAt" => nil, "teams" => %{"nodes" => teams}},
           "workflowState" => %{"id" => ^state, "type" => type, "name" => name, "team" => %{"id" => ^team, "archivedAt" => nil}}
         } <- data,
         true <- is_list(teams) and Enum.any?(teams, &(&1 == %{"id" => team})),
         true <- allowed_state?(config, type, name) do
      :ok
    else
      _unconfirmed -> {:error, :linear_scope_unconfirmed}
    end
  end

  defp allowed_state?(config, type, name) when is_binary(name) do
    if OperatorAccess.fixture?(config.agent.internal_pilot) do
      type == "unstarted" and name in config.tracker.active_states
    else
      normalized = Enum.map(config.tracker.active_states, &String.downcase(String.trim(&1)))
      type in ["backlog", "triage"] and String.downcase(String.trim(name)) not in normalized
    end
  end

  defp allowed_state?(_config, _type, _name), do: false

  defp lookup(config, jira, id) do
    profile = config.agent.operator
    links = for line <- link_forms(jira.url), test <- [%{eq: line}, %{startsWith: line <> "\n"}], do: %{description: test}
    variables = %{id: id, team: profile["team_id"], project: profile["project_id"], links: links}

    with {:ok, data} <- graphql(config, @lookup, variables),
         {:ok, exact} <- complete_nodes(data["exact"]),
         {:ok, linked} <- complete_nodes(data["linked"]),
         true <- Enum.all?(exact, &(&1["id"] == id and bound_issue?(&1, profile, jira.url))),
         existing = Enum.filter(linked, &same_link?(&1["description"], jira.url)),
         true <- Enum.all?(existing, &bound_issue?(&1, profile, jira.url)),
         findings = Enum.uniq_by(exact ++ existing, & &1["id"]),
         [issue] <- findings do
      {:ok, issue}
    else
      [] -> {:ok, nil}
      _unconfirmed -> {:error, :linear_intake_conflict}
    end
  end

  defp complete_nodes(%{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}) when is_list(nodes) do
    if Enum.all?(nodes, &is_map/1), do: {:ok, nodes}, else: :error
  end

  defp complete_nodes(_unconfirmed), do: :error

  defp destination_id(config, found, id) do
    destination = if found, do: found["id"], else: id

    if OperatorAccess.fixture?(config.agent.internal_pilot) and destination != config.agent.internal_pilot["issue_id"],
      do: {:error, :linear_intake_conflict},
      else: {:ok, destination}
  end

  defp ensure_issue(_config, _jira, _id, %{} = found), do: {:ok, found}

  defp ensure_issue(config, jira, id, nil) do
    profile = config.agent.operator

    input = %{
      id: id,
      title: "Jira " <> jira.key,
      description: jira.url,
      teamId: profile["team_id"],
      projectId: profile["project_id"],
      stateId: profile["state_id"]
    }

    _response = graphql(config, @create, %{input: input})

    case lookup(config, jira, id) do
      {:ok, %{"id" => ^id} = issue} -> {:ok, issue}
      _unconfirmed -> {:error, :linear_create_unconfirmed}
    end
  end

  defp scoped_issue?(%{"team" => %{"id" => team}, "project" => %{"id" => project}, "id" => id, "identifier" => label, "url" => url}, profile) do
    team == profile["team_id"] and project == profile["project_id"] and OperatorAccess.uuid?(id) and
      is_binary(label) and is_binary(url) and String.starts_with?(url, "https://linear.app/")
  end

  defp scoped_issue?(_issue, _profile), do: false

  defp bound_issue?(issue, profile, url) do
    scoped_issue?(issue, profile) and is_nil(issue["archivedAt"]) and same_link?(issue["description"], url)
  end

  defp same_link?(description, url) when is_binary(description) do
    first = description |> String.split("\n", parts: 2) |> hd() |> String.trim()
    first in link_forms(url)
  end

  defp same_link?(_description, _url), do: false

  defp link_forms(url), do: [url, "<#{url}>", "[#{url}](#{url})", "[#{url}](<#{url}>)"]

  defp public_issue(issue) do
    %{id: issue["id"], identifier: issue["identifier"], url: issue["url"], state: get_in(issue, ["state", "name"])}
  end

  defp graphql(config, query, variables) do
    tracker = config.tracker

    request = &post(tracker.endpoint, &1, &2)

    case Linear.graphql(query, variables, tracker_settings: tracker, request_fun: request) do
      {:ok, %{"data" => data} = response} when is_map(data) and not is_map_key(response, "errors") -> {:ok, data}
      _unavailable -> {:error, :linear_unavailable}
    end
  end

  defp post(endpoint, payload, headers) do
    options = [headers: headers, json: payload, retry: false, redirect: false, receive_timeout: 5_000]
    options = Keyword.put(options, :connect_options, timeout: 3_000)

    case Req.post(endpoint, options) do
      {:ok, %{status: 200} = response} -> {:ok, response}
      {:ok, %{status: status}} -> {:ok, %{status: status, body: %{}}}
      {:error, _reason} -> {:error, :operator_transport}
    end
  end

  defp valid_context?(nil), do: true
  defp valid_context?(text), do: is_binary(text) and byte_size(text) <= @max_context and String.valid?(text)

  defp record_context(profile, id, jira, context) do
    path = context_path(profile, id)
    source = source_record(jira)

    case read_context(path) do
      {:ok, %{"source" => ^source, "context" => previous}} when context in [nil, previous] -> :ok
      {:ok, %{"source" => %{"revision" => revision}}} when revision != jira.revision -> {:error, :jira_revision_changed}
      {:error, :enoent} -> atomic_record(path, %{"source" => source, "context" => context, "issue_id" => id})
      _conflict -> {:error, :operator_context_conflict}
    end
  end

  defp context_path(profile, id), do: Path.join(Path.dirname(profile["token_file"]), "intake-#{id}.json")

  defp source_record(jira),
    do: %{"id" => jira.id, "project" => jira.project_id, "url" => jira.url, "revision" => jira.revision}

  defp read_context(path) do
    with {:ok, %File.Stat{type: :regular, links: 1, mode: mode, size: size}} when size <= @max_record <- File.lstat(path),
         true <- band(mode, 0o077) == 0,
         {:ok, body} <- File.read(path) do
      Jason.decode(body)
    end
  end

  defp atomic_record(path, record) do
    temp = path <> "." <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    payload = Jason.encode!(record)

    case File.open(temp, [:write, :binary, :exclusive, :raw]) do
      {:ok, file} ->
        try do
          with :ok <- File.chmod(temp, 0o600),
               :ok <- :file.write(file, payload),
               :ok <- :file.sync(file),
               :ok <- File.rename(temp, path) do
            sync_parent(path)
          else
            _error -> {:error, :operator_context_unavailable}
          end
        after
          _ = :file.close(file)
          _ = File.rm(temp)
        end

      {:error, _reason} ->
        {:error, :operator_context_unavailable}
    end
  end

  defp sync_parent(path) do
    case :file.open(String.to_charlist(Path.dirname(path)), [:raw, :read, :directory]) do
      {:ok, directory} ->
        result = :file.sync(directory)
        _ = :file.close(directory)
        if result == :ok, do: :ok, else: {:error, :operator_context_unavailable}

      {:error, _reason} ->
        {:error, :operator_context_unavailable}
    end
  end
end
