defmodule SymphonyElixir.AssignedQARecording do
  @moduledoc "Reserves an interactive QA attempt and verifies the recorder's durable evidence."

  import Bitwise, only: [band: 2]
  alias SymphonyElixir.{HeadlessAgent, InternalPilotInventory, OperatorAccess}

  @receipt "assigned-qa-receipt.json"
  @video "assigned-qa.mp4"
  @intent "assigned-qa-recording"
  @sha ~r/\A[0-9a-f]{64}\z/
  @preflight_timeout_ms 30_000
  @preflight_blockers ~w(vpn_unavailable session_missing credential_missing credential_rejected environment_mismatch executor_unavailable)

  @spec valid_profile?(term()) :: boolean()
  def valid_profile?(nil), do: true

  def valid_profile?(%{"preflight" => preflight} = profile) do
    valid_executable?(Map.delete(profile, "preflight")) and valid_executable?(preflight)
  end

  def valid_profile?(profile), do: valid_executable?(profile)

  defp valid_executable?(%{"path" => path, "sha256" => sha} = profile) when map_size(profile) == 2 and is_binary(path) and is_binary(sha) do
    with :absolute <- Path.type(path),
         true <- Regex.match?(@sha, sha),
         {:ok, %File.Stat{type: :regular, links: 1, mode: mode, size: size}} <- File.lstat(path),
         true <- band(mode, 0o111) != 0 and band(mode, 0o022) == 0 and size in 1..1_048_576,
         {:ok, contents} <- File.read(path) do
      digest(contents) == sha
    else
      _untrusted -> false
    end
  end

  defp valid_executable?(_profile), do: false

  @spec reserved?(Path.t()) :: boolean()
  def reserved?(workspace), do: match?({:ok, _}, File.lstat(Path.join(workspace, @intent)))

  @spec execute(nil | map(), Path.t(), map()) :: {:ok, map()} | {:error, atom() | {:qa_recording_preflight, String.t()}}
  def execute(nil, _workspace, _plan), do: {:error, :qa_recording_waiting}

  def execute(profile, workspace, plan) do
    intent = Path.join(workspace, @intent)
    receipt = Path.join(workspace, @receipt)

    with true <- valid_profile?(profile),
         :ok <- preflight(profile, workspace, intent, plan),
         :ok <- launch_or_recover(profile["path"], workspace, intent, receipt, plan),
         {:ok, result} <- verify_receipt(workspace, receipt, plan) do
      {:ok, result}
    else
      {:error, {:qa_recording_preflight, _reason}} = error -> error
      {:error, :qa_recording_preflight_unconfirmed} = error -> error
      _invalid -> {:error, :qa_recording_unconfirmed}
    end
  end

  defp preflight(%{"preflight" => %{"path" => path}}, workspace, intent, plan) do
    case File.lstat(intent) do
      {:error, :enoent} -> run_preflight(path, workspace, plan)
      _reserved_or_unavailable -> :ok
    end
  end

  defp preflight(_profile, _workspace, _intent, _plan), do: :ok

  defp run_preflight(path, workspace, plan) do
    source = plan |> Map.get("source", %{}) |> Map.take(~w(ticket candidate deployed_build environment))
    context = plan |> Map.take(["source_revision"]) |> Map.put("source", source)

    with {:ok, result} <- HeadlessAgent.isolated(:project_runner, [path, workspace], workspace, Jason.encode!(context), @preflight_timeout_ms),
         {:ok, %{"status" => status} = report} when map_size(report) == 1 <- Jason.decode(result) do
      case status do
        "ready" -> :ok
        blocker when blocker in @preflight_blockers -> {:error, {:qa_recording_preflight, blocker}}
        _unknown -> {:error, :qa_recording_preflight_unconfirmed}
      end
    else
      _unconfirmed -> {:error, :qa_recording_preflight_unconfirmed}
    end
  end

  defp launch_or_recover(path, workspace, intent, receipt, plan) do
    expected = plan["source_revision"]

    case File.mkdir(intent) do
      :ok ->
        run_recorder(path, workspace, intent, plan)

      {:error, :eexist} ->
        with {:ok, %File.Stat{type: :directory}} <- File.lstat(intent),
             {:ok, ^expected} <- File.read(Path.join(intent, "source")),
             {:ok, %File.Stat{type: :regular}} <- File.lstat(receipt) do
          :ok
        end

      error ->
        error
    end
  end

  defp run_recorder(path, workspace, intent, plan) do
    with :ok <- File.chmod(intent, 0o700),
         :ok <- File.write(Path.join(intent, "source"), plan["source_revision"], [:exclusive, :sync]) do
      # The result file is authoritative even when the runner loses its response.
      # An interrupted attempt keeps its reservation and never replays actions.
      _reply = HeadlessAgent.isolated(:project_runner, [path, workspace], workspace, Jason.encode!(plan), 1_800_000)
      :ok
    end
  end

  defp verify_receipt(workspace, receipt, plan) do
    %{"source_revision" => revision, "source" => %{"deployed_build" => build, "criteria" => criteria}} = plan
    video = Path.join(workspace, @video)

    with {:ok, receipt} <- read_receipt(receipt),
         %{
           "source_revision" => ^revision,
           "build_before" => ^build,
           "build_after" => ^build,
           "cursor_visible" => true,
           "video_sha256" => sha,
           "video_url" => asset,
           "attachment_id" => attachment_id,
           "cases" => cases
         } <- receipt,
         {:ok, duration} <- verify_video(video, sha),
         true <- verified_cases?(criteria, cases, duration),
         true <- InternalPilotInventory.asset?(asset) and OperatorAccess.uuid?(attachment_id) do
      {:ok, %{cases: length(cases), failures: Enum.count(cases, &(&1["outcome"] == "failed")), video: asset, attachment_id: attachment_id}}
    end
  end

  defp read_receipt(path) do
    with {:ok, %File.Stat{type: :regular, links: 1, mode: mode, size: size}} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 and size in 1..131_072,
         {:ok, bytes} <- File.read(path) do
      Jason.decode(bytes)
    end
  end

  defp verify_video(path, sha) do
    with {:ok, %File.Stat{type: :regular, links: 1, size: size}} <- File.lstat(path),
         true <- size in 1..524_288_000,
         true <- checksum(path) == sha,
         probe when is_binary(probe) <- System.find_executable("ffprobe"),
         {output, 0} <- probe_video(probe, path),
         {:ok, %{"streams" => streams, "format" => %{"format_name" => format, "duration" => seconds}}} <- Jason.decode(output),
         true <- "mp4" in String.split(format, ",") and Enum.any?(streams, &(&1["codec_type"] == "video")),
         {duration, ""} when duration > 0 <- Float.parse(seconds) do
      {:ok, trunc(duration * 1_000)}
    end
  end

  defp probe_video(probe, path) do
    fields = "format=format_name,duration:stream=codec_type"
    System.cmd(probe, ["-v", "error", "-protocol_whitelist", "file", "-show_entries", fields, "-of", "json", path], stderr_to_stdout: true)
  end

  defp checksum(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp verified_cases?(criteria, cases, duration) when is_list(cases) and length(cases) in 1..100 do
    Enum.all?(cases, &verified_case?(&1, duration)) and
      Enum.all?(criteria, fn criterion -> Enum.any?(cases, &(&1["criterion"] == criterion)) end)
  end

  defp verified_cases?(_criteria, _cases, _duration), do: false

  defp verified_case?(%{"outcome" => outcome, "observed" => observed, "start_ms" => start, "end_ms" => finish}, duration) do
    outcome in ["passed", "failed"] and is_binary(observed) and String.trim(observed) != "" and
      is_integer(start) and is_integer(finish) and start >= 0 and finish > start and finish <= duration
  end

  defp verified_case?(_case, _duration), do: false

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
