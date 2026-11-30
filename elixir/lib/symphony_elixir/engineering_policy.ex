defmodule SymphonyElixir.EngineeringPolicy do
  @moduledoc """
  Compiles operator-owned repository policies and evaluates host validation receipts.

  Policy data selects named checks and carries review guidance. It cannot supply
  commands or approve its own checks. The caller must resolve the repository
  independently of the agent and construct receipts from trusted observations.
  """

  @max_policy_bytes 131_072
  @max_rules 128
  @max_paths 4_096
  @id_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,127}\z/

  @enforce_keys [:repository, :version, :revision, :rules]
  defstruct @enforce_keys

  @type rule :: %{id: String.t(), guidance: String.t(), prefixes: [String.t()], checks: [String.t()]}
  @opaque t :: %__MODULE__{repository: String.t(), version: String.t(), revision: String.t(), rules: [rule()]}
  @type binding :: %{
          run_id: String.t(),
          attempt_id: SymphonyElixir.InternalWorkflow.attempt_id(),
          issue_id: String.t(),
          project_id: String.t(),
          repository: String.t(),
          policy_revision: String.t(),
          requirements_revision: String.t(),
          artifact_revision: String.t()
        }
  @type check :: %{status: :pass | :fail, ref: String.t()}
  @type receipt :: %{
          binding: binding(),
          changed_paths: [String.t()],
          checks: %{optional(String.t()) => check()},
          waivers: %{optional(String.t()) => String.t()}
        }
  @type status :: :pass | :fail | :unknown | :advisory | :waived | :not_applicable
  @type result :: %{
          id: String.t(),
          guidance: String.t(),
          status: status(),
          checks: %{optional(String.t()) => check() | :unknown},
          waiver: String.t() | nil
        }
  @type report :: %{binding: binding(), version: String.t(), rules: [result()]}
  @type evaluation :: {:ok, report()} | {:blocked, report()} | {:error, :invalid_engineering_receipt}

  @doc "Loads a trusted local JSON catalog and selects its exact repository key."
  @spec load(Path.t(), String.t()) :: {:ok, t()} | {:error, :invalid_engineering_policy | :unknown_repository}
  def load(path, repository) do
    with {:ok, {:ok, json}} <- File.open(path, [:read, :binary], &read_policy/1),
         {:ok, catalog} <- Jason.decode(json) do
      select(catalog, repository)
    else
      _error -> {:error, :invalid_engineering_policy}
    end
  end

  @doc "Selects and validates the policy for an admitted repository."
  @spec select(map(), String.t()) :: {:ok, t()} | {:error, :invalid_engineering_policy | :unknown_repository}
  def select(%{"version" => version, "repositories" => repositories} = catalog, repository)
      when map_size(catalog) == 2 and is_map(repositories) do
    with true <- id?(version) and id?(repository),
         {:ok, raw_rules} <- Map.fetch(repositories, repository),
         {:ok, rules} <- compile_rules(raw_rules) do
      encoded_rules = Enum.map(rules, &[&1.id, &1.guidance, &1.prefixes, &1.checks])
      hash = :crypto.hash(:sha256, Jason.encode!([version, repository, encoded_rules]))
      revision = Base.encode16(hash, case: :lower)
      {:ok, %__MODULE__{version: version, repository: repository, revision: revision, rules: rules}}
    else
      :error -> {:error, :unknown_repository}
      _invalid -> {:error, :invalid_engineering_policy}
    end
  end

  def select(_catalog, _repository), do: {:error, :invalid_engineering_policy}

  @doc "Returns the selected repository and content-bound policy revision."
  @spec identity(t()) :: {String.t(), String.t()}
  def identity(%__MODULE__{repository: repository, revision: revision}), do: {repository, revision}

  @doc "Checks that the selected policy matches the revision pinned by admission."
  @spec pinned?(term(), String.t()) :: boolean()
  def pinned?(%__MODULE__{revision: revision}, revision), do: true
  def pinned?(_policy, _revision), do: false

  @doc "Lists the check IDs the host needs to run for a verified change set."
  @spec required_checks(t(), [String.t()]) :: {:ok, [String.t()]} | {:error, :invalid_changed_paths}
  def required_checks(%__MODULE__{rules: rules}, paths) do
    if changed_paths?(paths) do
      checks = for rule <- rules, applies?(rule.prefixes, paths), check <- rule.checks, do: check
      {:ok, Enum.uniq(checks)}
    else
      {:error, :invalid_changed_paths}
    end
  end

  @doc "Evaluates required checks and reports advisory guidance for the current artifact."
  @spec evaluate(t(), binding(), term()) :: evaluation()
  def evaluate(%__MODULE__{} = policy, expected, %{binding: binding, changed_paths: paths, checks: checks, waivers: waivers})
      when binding == expected do
    with %{repository: repository, policy_revision: revision} <- expected,
         {^repository, ^revision} <- identity(policy),
         true <- changed_paths?(paths),
         true <- valid_observations?(checks, waivers, policy.rules) do
      rules = Enum.map(policy.rules, &evaluate_rule(&1, paths, checks, waivers))
      report = %{binding: expected, version: policy.version, rules: rules}

      if Enum.any?(rules, &(&1.status in [:fail, :unknown])), do: {:blocked, report}, else: {:ok, report}
    else
      _invalid -> {:error, :invalid_engineering_receipt}
    end
  end

  def evaluate(_policy, _expected, _receipt), do: {:error, :invalid_engineering_receipt}

  defp read_policy(file) do
    case IO.binread(file, @max_policy_bytes + 1) do
      json when is_binary(json) and byte_size(json) <= @max_policy_bytes -> {:ok, json}
      _invalid -> {:error, :invalid_engineering_policy}
    end
  end

  defp compile_rules(raw) when is_list(raw) and length(raw) in 1..@max_rules do
    with true <- Enum.all?(raw, &valid_rule?/1),
         true <- raw |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == length(raw) do
      {:ok, Enum.map(raw, &%{id: &1["id"], guidance: &1["guidance"], prefixes: &1["paths"], checks: &1["checks"]})}
    else
      false -> {:error, :invalid_engineering_policy}
    end
  end

  defp compile_rules(_raw), do: {:error, :invalid_engineering_policy}

  defp valid_rule?(%{"id" => id, "guidance" => guidance, "paths" => paths, "checks" => checks} = rule) when map_size(rule) == 4 do
    id?(id) and reference?(guidance) and valid_list?(paths, &relative_path?/1) and valid_list?(checks, &id?/1)
  end

  defp valid_rule?(_raw), do: false

  defp valid_list?(values, valid?) do
    is_list(values) and length(values) <= @max_rules and Enum.all?(values, valid?) and
      length(Enum.uniq(values)) == length(values)
  end

  defp id?(text), do: is_binary(text) and byte_size(text) <= 128 and String.valid?(text) and Regex.match?(@id_pattern, text)

  defp reference?(text), do: is_binary(text) and byte_size(text) in 1..1024 and String.valid?(text) and String.trim(text) != ""

  defp changed_paths?(paths), do: is_list(paths) and length(paths) <= @max_paths and Enum.all?(paths, &relative_path?/1)

  defp relative_path?(path) do
    is_binary(path) and byte_size(path) in 1..1024 and String.valid?(path) and
      not String.contains?(path, [<<0>>, "\\", "\r", "\n"]) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp valid_observations?(checks, waivers, rules) when is_map(checks) and is_map(waivers) do
    known_checks = rules |> Enum.flat_map(& &1.checks) |> MapSet.new()
    waivable_rules = for rule <- rules, rule.checks != [], into: MapSet.new(), do: rule.id

    Enum.all?(checks, fn {id, result} -> MapSet.member?(known_checks, id) and valid_check?(result) end) and
      Enum.all?(waivers, fn {id, ref} -> MapSet.member?(waivable_rules, id) and reference?(ref) end)
  end

  defp valid_observations?(_checks, _waivers, _rules), do: false

  defp valid_check?(%{status: status, ref: ref}), do: status in [:pass, :fail] and reference?(ref)
  defp valid_check?(_result), do: false

  defp evaluate_rule(rule, paths, checks, waivers) do
    result = %{id: rule.id, guidance: rule.guidance, checks: %{}, waiver: nil}

    if applies?(rule.prefixes, paths) do
      observations = Map.new(rule.checks, &{&1, Map.get(checks, &1, :unknown)})
      status = check_status(Map.values(observations))
      waiver = if status in [:fail, :unknown], do: Map.get(waivers, rule.id)
      Map.merge(result, %{checks: observations, status: if(waiver, do: :waived, else: status), waiver: waiver})
    else
      Map.put(result, :status, :not_applicable)
    end
  end

  defp applies?([], _paths), do: true

  defp applies?(prefixes, paths) do
    Enum.any?(prefixes, fn prefix ->
      Enum.any?(paths, &(&1 == prefix or String.starts_with?(&1, prefix <> "/")))
    end)
  end

  defp check_status([]), do: :advisory

  defp check_status(results) do
    cond do
      Enum.any?(results, &match?(%{status: :fail}, &1)) -> :fail
      :unknown in results -> :unknown
      true -> :pass
    end
  end
end
