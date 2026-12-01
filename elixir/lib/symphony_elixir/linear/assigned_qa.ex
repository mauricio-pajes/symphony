defmodule SymphonyElixir.Linear.AssignedQA do
  @moduledoc "Reads and updates the personal QA queue with exact project, team and label scope."

  alias SymphonyElixir.{InternalReviewVideo, OperatorAccess}
  alias SymphonyElixir.Linear.Client

  @fields "id identifier title url description createdAt archivedAt state { id name } team { id } project { slugId } labels { nodes { id } }"
  @list """
  query SymphonyAssignedQAPoll($project: String!, $team: ID!, $states: [String!]!, $after: String) {
    issues(filter: {project: {slugId: {eq: $project}}, team: {id: {eq: $team}}, state: {name: {in: $states}}}, first: 50, after: $after) {
      nodes { #{@fields} }
      pageInfo { hasNextPage endCursor }
    }
  }
  """
  @read """
  query SymphonyAssignedQARead($id: String!, $progress: String!, $review: String!) {
    issue(id: $id) { #{@fields} }
    progress: workflowState(id: $progress) { id name type team { id } }
    review: workflowState(id: $review) { id name type team { id } }
  }
  """
  @update """
  mutation SymphonyAssignedQAUpdate($id: String!, $input: IssueUpdateInput!) {
    issueUpdate(id: $id, input: $input) { success issue { id } }
  }
  """

  @attachment """
  query SymphonyAssignedQAAttachment($id: ID!) {
    attachments(first: 1, filter: {id: {eq: $id}}) {
      nodes { id url issue { id } }
    }
  }
  """

  @spec candidates(map()) :: {:ok, [map()]} | {:error, atom()}
  def candidates(scope), do: candidates(scope, nil, [])

  defp candidates(scope, cursor, collected) do
    args = %{project: scope.tracker.project_slug, team: scope.team, states: ["Todo", "In Progress"], after: cursor}

    case graphql(scope, @list, args) do
      {:ok, %{"issues" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => true, "endCursor" => next}}}}
      when is_binary(next) and next != cursor ->
        candidates(scope, next, Enum.filter(nodes, &bound?(scope, &1)) ++ collected)

      {:ok, %{"issues" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}}} ->
        {:ok, Enum.sort_by(Enum.filter(nodes, &bound?(scope, &1)) ++ collected, &{&1["createdAt"], &1["identifier"]})}

      _unconfirmed ->
        {:error, :qa_linear_unavailable}
    end
  end

  @spec project(map(), map(), String.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def project(scope, issue, state, description) do
    case read(scope, issue["id"]) do
      {:ok, ^issue} -> project_current(scope, issue, state, description)
      _changed -> {:error, :qa_linear_changed}
    end
  end

  @spec confirm_attachment(map(), String.t(), String.t(), String.t()) :: :ok | {:error, atom()}
  def confirm_attachment(scope, issue_id, attachment_id, asset) do
    case graphql(scope, @attachment, %{id: attachment_id}) do
      {:ok, %{"attachments" => %{"nodes" => [%{"id" => ^attachment_id, "url" => ^asset, "issue" => %{"id" => ^issue_id}}]}}} -> :ok
      {:error, :qa_linear_unavailable} = error -> error
      _unconfirmed -> {:error, :qa_attachment_unconfirmed}
    end
  end

  defp project_current(scope, issue, state, description) do
    if confirmed?(issue, state, description) do
      {:ok, issue}
    else
      update_and_confirm(scope, issue, state, description)
    end
  end

  defp update_and_confirm(scope, issue, state, description) do
    _reply = graphql(scope, @update, %{id: issue["id"], input: %{stateId: state, description: description}})

    with {:ok, current} <- read(scope, issue["id"]),
         true <- current["title"] == issue["title"] and confirmed?(current, state, description) do
      {:ok, current}
    else
      _unconfirmed -> {:error, :qa_linear_unconfirmed}
    end
  end

  defp read(scope, id) do
    %{team: team, progress: progress, review: review} = scope
    args = %{id: id, progress: progress, review: review}

    with {:ok,
          %{
            "issue" => %{"id" => ^id} = issue,
            "progress" => %{"id" => ^progress, "name" => "In Progress", "type" => "started", "team" => %{"id" => ^team}},
            "review" => %{"id" => ^review, "name" => "Human Review", "type" => "started", "team" => %{"id" => ^team}}
          }} <- graphql(scope, @read, args),
         true <- bound?(scope, issue) do
      {:ok, issue}
    else
      _unconfirmed -> {:error, :qa_linear_unavailable}
    end
  end

  defp bound?(%{team: team, label: label, tracker: %{project_slug: project}}, %{
         "id" => id,
         "archivedAt" => nil,
         "team" => %{"id" => team},
         "project" => %{"slugId" => project},
         "labels" => %{"nodes" => labels}
       }),
       do: OperatorAccess.uuid?(id) and Enum.any?(labels, &(&1["id"] == label))

  defp bound?(_scope, _issue), do: false

  defp confirmed?(issue, state, description),
    do: get_in(issue, ["state", "id"]) == state and InternalReviewVideo.same_description?(issue["description"], description)

  defp graphql(scope, query, args) do
    case Client.graphql(query, args, tracker_settings: scope.tracker) do
      {:ok, %{"data" => data} = response} when is_map(data) ->
        if response["errors"] in [nil, []], do: {:ok, data}, else: {:error, :qa_linear_unavailable}

      _unconfirmed ->
        {:error, :qa_linear_unavailable}
    end
  end
end
