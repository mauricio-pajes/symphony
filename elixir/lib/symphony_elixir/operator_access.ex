defmodule SymphonyElixir.OperatorAccess do
  @moduledoc "Defines the opt-in, local operator boundary and reads its private key."

  import Bitwise

  @uuid ~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
  @key ~r/\A[0-9a-f]{64}\z/
  @ids ~w(viewer_id workspace_id team_id project_id state_id)
  @fields ~w(token_file jira_project_id viewer_id workspace_id team_id project_id state_id)

  @doc "Validates the destination declaration without probing real services."
  @spec validate(map()) :: :ok | {:error, :invalid_operator_profile}
  def validate(%{agent: %{operator: nil}}), do: :ok

  def validate(%{agent: %{operator: profile, jira_intake: jira, internal_pilot: pilot}, tracker: tracker, server: server}) do
    if valid_profile?(profile) and tracker.kind == "linear" and present?(tracker.project_slug) and
         server.host == "127.0.0.1" and allowed_destination?(pilot, tracker.endpoint, jira) do
      :ok
    else
      {:error, :invalid_operator_profile}
    end
  end

  @doc "Reads one key from an absolute, owner-private file and directory."
  @spec token(term()) :: {:ok, String.t()} | {:error, :invalid_operator_key}
  def token(path) when is_binary(path) do
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :directory, mode: dir_mode, uid: owner}} <- File.lstat(Path.dirname(path)),
         true <- band(dir_mode, 0o077) == 0,
         {:ok, %File.Stat{type: :regular, mode: mode, uid: ^owner, size: size, links: 1}} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 and size in 64..65,
         {:ok, raw} <- File.read(path),
         value = String.trim_trailing(raw, "\n"),
         true <- Regex.match?(@key, value) do
      {:ok, value}
    else
      _invalid -> {:error, :invalid_operator_key}
    end
  end

  def token(_path), do: {:error, :invalid_operator_key}

  @doc "Converts the bearer value to a daemon-local digest while keeping the raw key at the HTTP boundary."
  @spec proof(term()) :: binary() | nil
  def proof(["Bearer " <> candidate]) when byte_size(candidate) == 64, do: :crypto.hash(:sha256, candidate)
  def proof(_headers), do: nil

  @doc "Authenticates a local request without taking the actor identity from its payload."
  @spec authorized?(map(), term(), term()) :: boolean()
  def authorized?(%{"token_file" => path}, {127, 0, 0, 1}, candidate) when is_binary(candidate) and byte_size(candidate) == 32 do
    case token(path) do
      {:ok, expected} -> Plug.Crypto.secure_compare(:crypto.hash(:sha256, expected), candidate)
      {:error, _reason} -> false
    end
  end

  def authorized?(_profile, _peer, _credential), do: false

  @doc "Returns whether the profile is bound to the synthetic recoverable runner."
  @spec fixture?(term()) :: boolean()
  def fixture?(%{"implementation" => mode})
      when mode in ["recoverable_fixture", "engineering_api", "engineering_ui", "engineering_scope"],
      do: true

  def fixture?(_pilot), do: false

  @doc "Validates a canonical Linear identifier for a scoped operation."
  @spec uuid?(term()) :: boolean()
  def uuid?(value), do: is_binary(value) and Regex.match?(@uuid, value)

  defp valid_profile?(profile) when is_map(profile) do
    Enum.sort(Map.keys(profile)) == Enum.sort(@fields) and Enum.all?(@ids, &uuid?(profile[&1])) and
      present?(profile["jira_project_id"]) and match?({:ok, _}, token(profile["token_file"]))
  end

  defp valid_profile?(_profile), do: false

  defp allowed_destination?(%{"implementation" => "project"}, "https://api.linear.app/graphql", %{"project_key" => key}), do: present?(key)
  defp allowed_destination?(nil, "https://api.linear.app/graphql", %{"project_key" => key}), do: present?(key)
  defp allowed_destination?(pilot, endpoint, _jira), do: fixture?(pilot) and loopback_graphql?(endpoint)
  defp present?(value), do: is_binary(value) and value != ""

  defp loopback_graphql?(endpoint) when is_binary(endpoint) do
    match?(%URI{scheme: "http", host: "127.0.0.1", path: "/graphql", userinfo: nil, query: nil, fragment: nil}, URI.parse(endpoint))
  end

  defp loopback_graphql?(_endpoint), do: false
end
