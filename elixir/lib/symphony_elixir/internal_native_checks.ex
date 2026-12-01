defmodule SymphonyElixir.InternalNativeChecks do
  @moduledoc """
  Selects repository-native checks using an operator-owned command registry.

  Commands run inside the existing validation lease. An optional scratch copy
  gives compilers a writable tree while the candidate mount remains read-only.
  Report completion only when every selected command exits successfully.
  """

  alias SymphonyElixir.{EngineeringPolicy, InternalContainerWorker}

  @type t :: %{command: InternalContainerWorker.command(), checks: [String.t()], changed_paths: [String.t()]}

  @doc "Prepares the native commands for one repository and its observed change set."
  @spec prepare(EngineeringPolicy.t(), [String.t()], map()) :: {:ok, t()} | {:error, :invalid_native_checks}
  def prepare(policy, paths, %{"repository" => repository, "image" => image, "checks" => registry, "scratch" => scratch} = config)
      when is_binary(image) and is_map(registry) and is_boolean(scratch) do
    with {^repository, _revision} <- EngineeringPolicy.identity(policy),
         {:ok, [_first | _rest] = checks} <- EngineeringPolicy.required_checks(policy, paths),
         commands = Enum.map(checks, &Map.get(registry, &1)),
         true <- Enum.all?(commands, &valid_commands?/1),
         {:ok, setup} <- setup(scratch, Map.get(config, "verification", "git"), config["candidate"]) do
      steps =
        commands
        |> Enum.flat_map(& &1)
        |> Enum.uniq()
        |> Enum.map(&(Enum.map_join(&1, " ", fn arg -> quote_argument(arg) end) <> " >&2"))

      outcome = ~S(printf '%s\n' '{"version":1,"status":"succeeded"}')
      script = Enum.join([setup | steps] ++ [outcome], "\n")
      command = %{image: image, argv: ["/bin/sh", "-ec", script], validation_scratch: scratch}
      {:ok, %{command: command, checks: checks, changed_paths: paths}}
    else
      _unavailable -> {:error, :invalid_native_checks}
    end
  end

  def prepare(_policy, _paths, _registry), do: {:error, :invalid_native_checks}

  @doc "Builds a receipt for a successfully completed and drained native validation lease."
  @spec receipt(t(), EngineeringPolicy.binding()) :: EngineeringPolicy.receipt()
  def receipt(plan, binding) do
    {run, boot, generation} = binding.attempt_id
    refs = Map.new(plan.checks, &{&1, %{status: :pass, ref: "native:#{run}:#{boot}:#{generation}:#{&1}"}})
    %{binding: binding, changed_paths: plan.changed_paths, checks: refs, waivers: %{}}
  end

  defp setup(scratch, "git", %{commits: %{base: base, head: head}}) do
    if commit?(base) and commit?(head) do
      tree = native_tree(scratch)

      {:ok,
       """
       mkdir /tmp/native-home
       export HOME=/tmp/native-home
       export SYMPHONY_NATIVE_BASE=#{base} SYMPHONY_NATIVE_HEAD=#{head}
       #{tree}
       candidate=$(git rev-parse --verify HEAD)
       test "$candidate" = "$SYMPHONY_NATIVE_HEAD"
       state=$(git status --porcelain --untracked-files=all)
       test -z "$state"
       """}
    else
      {:error, :invalid_native_checks}
    end
  end

  defp setup(false, "candidate-file-sha256", %{artifact: %{ref: file}, commits: %{head: head}}) do
    setup(false, "file-sha256", %{artifact: %{ref: file, revision: head}})
  end

  defp setup(false, "file-sha256", %{artifact: %{ref: file, revision: revision}})
       when is_binary(file) and is_binary(revision) and byte_size(revision) == 64 do
    if commit?(revision) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/, file) do
      {:ok,
       """
       cd /workspace
       file=#{quote_argument(file)}
       test -f "$file" && test ! -L "$file"
       sum=$(sha256sum "$file")
       test "${sum%% *}" = "#{revision}"
       """}
    else
      {:error, :invalid_native_checks}
    end
  end

  defp setup(_scratch, _verification, _candidate), do: {:error, :invalid_native_checks}

  defp native_tree(true), do: "mkdir /tmp/native-tree && cp -R /workspace/. /tmp/native-tree && cd /tmp/native-tree"
  defp native_tree(false), do: "cd /workspace"

  defp commit?(value), do: is_binary(value) and Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, value)

  defp valid_commands?(commands) when is_list(commands) and length(commands) in 1..16,
    do: Enum.all?(commands, &valid_argv?/1)

  defp valid_commands?(_commands), do: false

  defp valid_argv?([entry | _args] = argv) when is_binary(entry) and length(argv) <= 64 do
    String.starts_with?(entry, "/") and
      Enum.all?(argv, &(is_binary(&1) and byte_size(&1) <= 4096 and String.valid?(&1) and not String.contains?(&1, <<0>>)))
  end

  defp valid_argv?(_argv), do: false
  defp quote_argument(value), do: "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
end
