defmodule SymphonyElixir.HeadlessAgent do
  @moduledoc """
  Executes local coding CLIs and consumes their structured terminal results.
  """

  alias SymphonyElixir.{Config, PathSafety}

  @spec isolated(atom(), [String.t()], Path.t(), String.t(), pos_integer()) :: {:ok, String.t()} | {:error, term()}
  def isolated(provider, command, workspace, prompt, timeout_ms) do
    kept = ["CODEX_HOME", "HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "TMPDIR", "USER"]
    removed = Enum.reject(Map.keys(System.get_env()), &(&1 in kept))

    run(provider, command, workspace, prompt, scratch: true, secret_names: removed, timeout_ms: timeout_ms)
  end

  @spec run(atom(), [String.t()], Path.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(provider, [command | args], workspace, prompt, opts) do
    with {:ok, workspace} <- workspace_path(workspace),
         executable when is_binary(executable) <- System.find_executable(command),
         {:ok, scratch} <- scratch_directory() do
      run_in_directory(provider, executable, args, workspace, scratch, prompt, opts)
    else
      nil -> {:error, {:agent_executable_missing, provider}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp workspace_path(workspace) do
    with {:ok, path} <- PathSafety.canonicalize(Path.expand(workspace)),
         {:ok, root} <- PathSafety.canonicalize(Config.local_workspace_root()),
         true <- String.starts_with?(path, root <> "/") do
      {:ok, path}
    else
      _ -> {:error, :invalid_headless_workspace}
    end
  end

  defp scratch_directory do
    path = Path.join(System.tmp_dir!(), "symphony-agent-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false))

    with :ok <- File.mkdir(path), do: {:ok, path}
  end

  defp run_in_directory(provider, executable, args, workspace, scratch, prompt, opts) do
    File.chmod!(scratch, 0o700)
    input = Path.join(scratch, "input")
    File.write!(input, encode_input(provider, prompt))

    port =
      Port.open({:spawn_executable, ~c"/bin/sh"}, [
        :binary,
        :exit_status,
        args: Enum.map(["-c", ~s(exec "$@" < "$0" 2>/dev/null), input, executable | args], &String.to_charlist/1),
        cd: String.to_charlist(if(opts[:scratch] || provider == :classifier, do: scratch, else: workspace)),
        env: Enum.map(opts[:secret_names] || [], &{String.to_charlist(&1), false}),
        line: 8_388_608
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    cleanup = watch_owner(self(), os_pid, scratch)
    progress = Keyword.get(opts, :on_progress, fn -> :ok end)
    timeout_ms = opts[:timeout_ms] || 300_000
    max_duration_ms = opts[:max_duration_ms] || timeout_ms
    deadline = System.monotonic_time(:millisecond) + max_duration_ms

    try do
      progress.()
      await_result(port, provider, timeout_ms, deadline, progress, nil)
    after
      send(cleanup, {:finished, self()})

      receive do
        {:cleaned_up, ^cleanup} -> :ok
      end
    end
  rescue
    error in [File.Error, ErlangError, ArgumentError] ->
      File.rm_rf(scratch)
      {:error, {:agent_launch_failed, provider, error.__struct__}}
  end

  defp watch_owner(owner, os_pid, scratch) do
    spawn(fn ->
      monitor = Process.monitor(owner)

      receive do
        {:finished, ^owner} ->
          clean_process(os_pid, scratch)
          send(owner, {:cleaned_up, self()})

        {:DOWN, ^monitor, :process, ^owner, _reason} ->
          clean_process(os_pid, scratch)
      end
    end)
  end

  defp clean_process(os_pid, scratch) do
    System.cmd("/bin/kill", ["-KILL", "--", "-#{os_pid}"], stderr_to_stdout: true)
    File.rm_rf(scratch)
  end

  defp encode_input(provider, prompt) when provider in [:gemini, :gemini_plan] do
    Jason.encode!(%{event: "user", message: %{content: prompt}}) <> "\n"
  end

  defp encode_input(_provider, prompt), do: prompt

  defp await_result(port, provider, timeout_ms, deadline, progress, result) do
    remaining = min(timeout_ms, deadline - System.monotonic_time(:millisecond))

    if remaining <= 0 do
      {:error, {:agent_timeout, provider}}
    else
      receive_result(port, provider, timeout_ms, deadline, progress, result, remaining)
    end
  end

  defp receive_result(port, provider, timeout_ms, deadline, progress, result, remaining) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        progress.()
        await_result(port, provider, timeout_ms, deadline, progress, parse_result(provider, Jason.decode(line), result))

      {^port, {:data, {:noeol, _line}}} ->
        {:error, {:agent_output_too_large, provider}}

      {^port, {:exit_status, 0}} ->
        result || {:error, {:missing_agent_result, provider}}

      {^port, {:exit_status, status}} ->
        {:error, {:agent_exit, provider, status}}
    after
      remaining -> {:error, {:agent_timeout, provider}}
    end
  end

  defp parse_result(:claude, {:ok, %{"type" => "result", "is_error" => false, "result" => result}}, _previous)
       when is_binary(result), do: {:ok, result}

  defp parse_result(:claude_review, {:ok, %{"type" => "result", "is_error" => false, "structured_output" => result}}, _previous)
       when is_map(result), do: {:ok, Jason.encode!(result)}

  defp parse_result(:demo_runner, {:ok, %{"type" => "demo", "result" => result}}, _previous)
       when is_map(result), do: {:ok, Jason.encode!(result)}

  defp parse_result(provider, {:ok, %{"type" => type, "result" => result}}, _previous)
       when (provider == :profile_probe and type == "profile_identity") or (provider == :project_runner and type == "project") do
    if is_map(result), do: {:ok, Jason.encode!(result)}, else: nil
  end

  defp parse_result(:publication_runner, {:ok, %{"type" => "publication", "result" => result}}, _previous)
       when is_map(result), do: {:ok, Jason.encode!(result)}

  defp parse_result(:gemini, {:ok, %{"event" => "result", "result" => %{"status" => "SUCCESS", "response" => result}}}, _previous)
       when is_binary(result), do: {:ok, result}

  defp parse_result(:gemini_plan, {:ok, %{"event" => "result", "result" => %{"status" => "SUCCESS", "structured_output" => result}}}, _previous)
       when is_map(result), do: {:ok, Jason.encode!(result)}

  defp parse_result(provider, {:ok, %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => result}}}, _previous)
       when provider in [:classifier, :codex_proposal] and is_binary(result), do: {:ok, result}

  defp parse_result(_provider, _event, previous), do: previous
end
