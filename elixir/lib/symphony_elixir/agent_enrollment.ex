defmodule SymphonyElixir.AgentEnrollment do
  @moduledoc """
  Loads the operator's private provider enrollment and confirms identities for routing.

  The registry is a strict, owner-private JSON document that holds opaque
  account keys, scopes and approved model options. It never contains
  credentials. Loading does not start any provider process. Observation runs
  the enrolled, data-free identity probe once per bound profile, accepts only
  fresh and matching observations, and builds the availability snapshot that
  `SymphonyElixir.AgentRouter` evaluates. Quota stays unknown because a login
  status says nothing about remaining capacity.
  """

  import Bitwise, only: [band: 2]

  alias SymphonyElixir.{AgentProfiles, AgentRouter, HeadlessAgent, PathSafety}
  alias SymphonyElixir.AgentProfiles.{Availability, Profile}
  alias SymphonyElixir.AgentRouter.Request

  @max_bytes 1_048_576
  @max_profiles 32
  @max_scopes 32
  @max_options 16
  @max_repositories 64
  @max_text_bytes 256
  @max_path_bytes 4096
  @freshness_ms 10_000
  @max_ttl_ms 120_000
  @probe_timeout_ms 100_000
  @providers %{"codex" => :codex, "claude" => :claude, "gemini" => :gemini}
  @capabilities %{"research" => :research, "implement" => :implement, "test" => :test, "review" => :review}
  @access %{"read" => :read, "write" => :write}
  @identifier ~r/\A[A-Za-z0-9][A-Za-z0-9_.:@-]{0,63}\z/
  @account_key ~r/\A[0-9a-f]{64}\z/
  @control ~r/[\x00-\x1F\x7F]/

  @type enrollment :: %{
          profiles: [Profile.t()],
          bindings: %{optional(AgentProfiles.provider()) => String.t()},
          probe: Path.t(),
          revision: String.t()
        }
  @type slots :: %{optional(AgentProfiles.account()) => AgentProfiles.slots()}
  @type probe_result :: {:ok, map()} | {:error, term()}
  @type probe_fun :: (AgentProfiles.provider(), Path.t(), Path.t() -> probe_result())
  @type error :: {:error, :invalid_agent_enrollment | :agent_identity_unconfirmed}

  @doc """
  Reads and validates the enrollment registry without invoking any provider.

  The revision is the lowercase hex SHA-256 of the exact registry bytes.
  """
  @spec load(term()) :: {:ok, enrollment()} | {:error, :invalid_agent_enrollment}
  def load(path) when is_binary(path) do
    with {:ok, bytes} <- read_private(path),
         {:ok, decoded} <- Jason.decode(bytes, objects: :ordered_objects),
         {:ok, document} <- plain(decoded),
         {:ok, enrollment} <- parse(document) do
      {:ok, Map.put(enrollment, :revision, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower))}
    else
      _invalid -> {:error, :invalid_agent_enrollment}
    end
  end

  def load(_path), do: {:error, :invalid_agent_enrollment}

  @doc """
  Loads the registry and probes each bound profile for a fresh identity.

  Failed, stale, mismatched or malformed observations never produce a verified
  identity. Only scheduler slots for bound accounts are kept.
  """
  @spec observe(Path.t(), Path.t(), term(), probe_fun()) :: {:ok, enrollment(), Availability.t()} | error()
  def observe(path, workspace, slots, probe_fun \\ &default_probe/3) when is_function(probe_fun, 3) do
    with {:ok, enrollment} <- load(path),
         :ok <- trusted_probe(enrollment.probe, workspace) do
      bound = bound_profiles(enrollment)
      identities = probe_identities(bound, enrollment.probe, workspace, probe_fun)

      availability = %Availability{
        now_ms: now_ms(),
        identities: identities,
        account_slots: account_slots(slots, bound)
      }

      {:ok, enrollment, availability}
    end
  end

  @doc """
  Routes one phase against a freshly loaded registry and fresh identity probes.

  The registry bindings replace any bindings carried by the request.
  """
  @spec route(Path.t(), Path.t(), Request.t(), term(), probe_fun()) ::
          {:ok, AgentRouter.decision()} | {:wait, AgentRouter.decision()} | {:blocked, AgentRouter.decision()} | error()
  def route(path, workspace, %Request{} = request, slots, probe_fun \\ &default_probe/3) do
    with {:ok, enrollment, availability} <- observe(path, workspace, slots, probe_fun) do
      AgentRouter.route(%{request | profile_bindings: enrollment.bindings}, enrollment.profiles, availability)
    end
  end

  defp read_private(path) do
    with :absolute <- Path.type(path),
         false <- String.contains?(path, <<0>>),
         {:ok, %File.Stat{type: :directory, uid: uid, mode: dir_mode}} <- File.lstat(Path.dirname(path)),
         0o700 <- band(dir_mode, 0o777),
         {:ok, stat} <- File.lstat(path),
         true <- registry_file?(stat, uid),
         {:ok, bytes} <- File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         true <- is_binary(bytes) and byte_size(bytes) <= @max_bytes,
         {:ok, current} <- File.lstat(path),
         true <- registry_file?(current, uid) and identity(current) == identity(stat) and current.size == byte_size(bytes) do
      {:ok, bytes}
    end
  end

  defp registry_file?(%File.Stat{type: :regular, links: 1, uid: uid, mode: mode, size: size}, uid),
    do: band(mode, 0o777) == 0o600 and size <= @max_bytes

  defp registry_file?(_stat, _uid), do: false

  defp identity(stat), do: {stat.major_device, stat.minor_device, stat.inode}

  # Duplicate JSON keys would otherwise be resolved silently by the decoder.
  defp plain(%Jason.OrderedObject{values: pairs}) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with false <- Map.has_key?(acc, key),
           {:ok, value} <- plain(value) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _duplicate_or_invalid -> {:halt, :error}
      end
    end)
  end

  defp plain(values) when is_list(values), do: map_all(values, &plain/1)
  defp plain(value), do: {:ok, value}

  defp parse(%{"version" => 1, "probe" => probe, "bindings" => bindings, "profiles" => profiles} = document)
       when map_size(document) == 4 and is_map(bindings) do
    with true <- absolute_path?(probe),
         {:ok, profiles} <- bounded(profiles, @max_profiles, &profile/1),
         true <- unique?(Enum.map(profiles, & &1.id)),
         {:ok, bindings} <- bindings(bindings, profiles) do
      {:ok, %{profiles: profiles, bindings: bindings, probe: probe}}
    end
  end

  defp parse(_document), do: :error

  defp profile(%{"id" => id, "provider" => provider, "account_key" => account_key, "scopes" => scopes, "options" => options} = raw)
       when map_size(raw) == 5 do
    with true <- is_binary(id) and Regex.match?(@identifier, id),
         {:ok, provider} <- Map.fetch(@providers, provider),
         true <- account_key?(account_key),
         {:ok, scopes} <- bounded(scopes, @max_scopes, &scope/1),
         {:ok, options} <- bounded(options, @max_options, &option/1),
         true <- unique?(Enum.map(options, &{&1.model, &1.effort})) do
      {:ok, %Profile{id: id, provider: provider, account_key: account_key, scopes: scopes, options: options}}
    end
  end

  defp profile(_raw), do: :error

  defp scope(
         %{
           "project" => project,
           "repositories" => repositories,
           "data_class" => data_class,
           "workspace_policy" => workspace_policy,
           "access" => access
         } = raw
       )
       when map_size(raw) == 5 do
    with true <- Enum.all?([project, data_class, workspace_policy], &text?/1),
         {:ok, repositories} <- bounded(repositories, @max_repositories, &text/1),
         true <- unique?(repositories),
         {:ok, access} <- Map.fetch(@access, access) do
      {:ok,
       %{
         project: project,
         repositories: repositories,
         data_class: data_class,
         workspace_policy: workspace_policy,
         access: access
       }}
    end
  end

  defp scope(_raw), do: :error

  defp option(%{"model" => model, "effort" => effort, "capabilities" => capabilities} = raw) when map_size(raw) == 3 do
    with true <- text?(model) and (is_nil(effort) or text?(effort)),
         {:ok, capabilities} <- bounded(capabilities, map_size(@capabilities), &Map.fetch(@capabilities, &1)),
         true <- unique?(capabilities) do
      {:ok, %{model: model, effort: effort, capabilities: capabilities}}
    end
  end

  defp option(_raw), do: :error

  defp bindings(raw, profiles) when map_size(raw) in 1..3 do
    by_id = Map.new(profiles, &{&1.id, &1})

    raw
    |> Enum.sort()
    |> map_all(fn {provider, id} ->
      with {:ok, provider} <- Map.fetch(@providers, provider),
           %Profile{provider: ^provider} <- Map.get(by_id, id) do
        {:ok, {provider, id}}
      else
        _mismatch -> :error
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      :error -> :error
    end
  end

  defp bindings(_raw, _profiles), do: :error

  defp bounded(values, max, fun) when is_list(values) and values != [] and length(values) <= max, do: map_all(values, fun)
  defp bounded(_values, _max, _fun), do: :error

  defp map_all(values, fun) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case fun.(value) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        _invalid -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      :error -> :error
    end
  end

  defp text(value), do: if(text?(value), do: {:ok, value}, else: :error)

  defp text?(value) do
    is_binary(value) and byte_size(value) in 1..@max_text_bytes//1 and String.valid?(value) and
      String.trim(value) == value and not Regex.match?(@control, value)
  end

  defp absolute_path?(value) do
    is_binary(value) and byte_size(value) <= @max_path_bytes and String.valid?(value) and
      not Regex.match?(@control, value) and Path.type(value) == :absolute and Path.expand(value) == value
  end

  defp account_key?(value), do: is_binary(value) and Regex.match?(@account_key, value)
  defp unique?(values), do: Enum.uniq(values) == values

  defp trusted_probe(probe, workspace) when is_binary(workspace) do
    with {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(probe),
         true <- band(mode, 0o111) != 0 and band(mode, 0o022) == 0,
         {:ok, %File.Stat{type: :directory}} <- File.stat(workspace),
         {:ok, canonical_probe} <- PathSafety.canonicalize(probe),
         {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace),
         false <- inside?(canonical_probe, canonical_workspace) do
      :ok
    else
      _untrusted -> {:error, :agent_identity_unconfirmed}
    end
  end

  defp trusted_probe(_probe, _workspace), do: {:error, :agent_identity_unconfirmed}

  defp bound_profiles(%{profiles: profiles, bindings: bindings}) do
    bindings
    |> Enum.sort()
    |> Enum.map(fn {_provider, id} -> Enum.find(profiles, &(&1.id == id)) end)
  end

  defp probe_identities(profiles, probe, workspace, probe_fun) do
    observations =
      Task.async_stream(profiles, &observed_identity(&1, run_probe(probe_fun, &1.provider, probe, workspace)),
        ordered: true,
        max_concurrency: map_size(@providers),
        timeout: @probe_timeout_ms + 5_000,
        on_timeout: :kill_task
      )

    for {:ok, entries} <- observations, entry <- entries, into: %{}, do: entry
  end

  defp run_probe(probe_fun, provider, probe, workspace) do
    probe_fun.(provider, probe, workspace)
  rescue
    _error -> {:error, :probe_failed}
  catch
    _kind, _reason -> {:error, :probe_failed}
  end

  # Freshness is judged against this node's clock right after the probe returns.
  defp observed_identity(
         %Profile{} = profile,
         {:ok,
          %{
            "version" => 1,
            "provider" => provider,
            "account_key" => account_key,
            "observed_at_ms" => observed_at,
            "expires_at_ms" => expires_at
          } = observation}
       )
       when map_size(observation) == 5 and is_integer(observed_at) and is_integer(expires_at) do
    now = now_ms()

    cond do
      not valid_observation?(account_key, observed_at, expires_at, now) ->
        []

      Map.get(@providers, provider) != profile.provider ->
        [{profile.id, %{account_key: profile.account_key, status: :denied, expires_at_ms: now}}]

      now - observed_at > @freshness_ms or expires_at <= now ->
        [{profile.id, %{account_key: profile.account_key, status: :expired, expires_at_ms: expires_at}}]

      account_key != profile.account_key ->
        [{profile.id, %{account_key: account_key, status: :denied, expires_at_ms: expires_at}}]

      true ->
        [{profile.id, %{account_key: account_key, status: :verified, expires_at_ms: expires_at}}]
    end
  end

  defp observed_identity(_profile, _result), do: []

  defp valid_observation?(key, observed_at, expires_at, now) do
    account_key?(key) and observed_at <= now and expires_at > observed_at and expires_at - observed_at <= @max_ttl_ms
  end

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp account_slots(slots, profiles) when is_map(slots) do
    profiles
    |> Enum.flat_map(fn %Profile{provider: provider, account_key: account_key} ->
      account = {provider, account_key}

      case Map.get(slots, account) do
        %{running: running, limit: limit}
        when is_integer(running) and is_integer(limit) and running >= 0 and limit >= 0 ->
          [{account, %{running: running, limit: limit}}]

        _unknown ->
          []
      end
    end)
    |> Map.new()
  end

  defp account_slots(_slots, _profiles), do: %{}

  defp default_probe(provider, probe, workspace) do
    case HeadlessAgent.isolated(:profile_probe, [probe, Atom.to_string(provider)], workspace, "", @probe_timeout_ms) do
      {:ok, encoded} -> Jason.decode(encoded)
      {:error, _reason} -> {:error, :probe_failed}
    end
  end

  defp now_ms, do: System.system_time(:millisecond)
end
