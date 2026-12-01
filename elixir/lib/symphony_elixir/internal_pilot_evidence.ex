defmodule SymphonyElixir.InternalPilotEvidence do
  @moduledoc "Content-addressed evidence for the recoverable synthetic engineering pilot."

  import Bitwise
  alias SymphonyElixir.InternalWorkflow

  @max_bytes 32_768
  @reference ~r/\A[0-9a-f]{64}\z/
  @type error :: {:error, :pilot_evidence_unconfirmed}

  @spec put(Path.t(), InternalWorkflow.t(), atom(), map()) :: {:ok, String.t()} | error()
  def put(directory, run, kind, evidence) do
    envelope = %{run: run.run_id, requirements: run.requirements_revision, kind: kind, evidence: evidence}

    with {:ok, payload} <- Jason.encode(envelope),
         true <- byte_size(payload) <= @max_bytes,
         ref = digest(payload),
         path = evidence_path(directory, ref),
         :ok <- persist(path, payload),
         {:ok, _evidence} <- fetch(directory, run, kind, ref) do
      {:ok, ref}
    else
      _unconfirmed -> {:error, :pilot_evidence_unconfirmed}
    end
  end

  @spec fetch(Path.t(), InternalWorkflow.t(), atom(), String.t()) :: {:ok, map()} | error()
  def fetch(directory, run, kind, ref) when is_binary(ref) do
    with true <- Regex.match?(@reference, ref),
         path = evidence_path(directory, ref),
         {:ok, %File.Stat{type: :regular, links: 1, mode: mode, size: size}} <- File.lstat(path),
         true <- size <= @max_bytes and band(mode, 0o077) == 0,
         {:ok, bytes} <- File.read(path),
         true <- digest(bytes) == ref,
         {:ok, %{"run" => id, "requirements" => revision, "kind" => label, "evidence" => evidence}} <- Jason.decode(bytes),
         true <- id == run.run_id and revision == run.requirements_revision,
         true <- label == Atom.to_string(kind) and valid_evidence?(kind, evidence) do
      {:ok, evidence}
    else
      _unconfirmed -> {:error, :pilot_evidence_unconfirmed}
    end
  end

  def fetch(_directory, _run, _kind, _ref), do: {:error, :pilot_evidence_unconfirmed}

  @spec handoffs(Path.t(), InternalWorkflow.t()) :: {:ok, map()} | error()
  def handoffs(directory, run) do
    with {:ok, _understanding} <- optional(directory, run, :understanding, run.understanding_ref),
         {:ok, _investigation} <- optional(directory, run, :investigation, run.investigation_ref),
         {:ok, plan} <- optional(directory, run, :plan, run.plan_ref),
         {:ok, review} <- optional(directory, run, :review, run.review_ref),
         {:ok, demo} <- optional(directory, run, :demo, run.demo_ref),
         {:ok, _qa} <- optional(directory, run, :review, get_in(run.qa_feedback, [:findings_ref])),
         {:ok, _ready} <- optional(directory, run, :readiness, get_in(run.publication, [:readiness, :evidence_ref])) do
      {:ok, %{plan: summary_record(plan), review: summary_record(review), demo_evidence: demo}}
    end
  end

  defp optional(_directory, _run, _kind, nil), do: {:ok, nil}
  defp optional(directory, run, kind, ref), do: fetch(directory, run, kind, ref)

  defp summary_record(nil), do: nil
  defp summary_record(%{"summary" => summary, "revision" => revision}), do: %{summary: summary, revision: revision}

  defp valid_evidence?(kind, %{"summary" => summary, "revision" => revision}) when kind in [:plan, :review],
    do: is_binary(summary) and is_binary(revision)

  defp valid_evidence?(kind, _evidence) when kind in [:plan, :review], do: false
  defp valid_evidence?(_kind, evidence), do: is_map(evidence)

  defp persist(path, bytes) do
    temp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, file} <- File.open(temp, [:write, :binary, :raw, :exclusive]) do
      try do
        with :ok <- File.chmod(temp, 0o600),
             :ok <- :file.write(file, bytes),
             :ok <- :file.sync(file),
             :ok <- File.rename(temp, path),
             {:ok, directory} <- :file.open(String.to_charlist(Path.dirname(path)), [:raw, :read, :directory]) do
          try do
            :file.sync(directory)
          after
            :file.close(directory)
          end
        end
      after
        File.close(file)
        File.rm(temp)
      end
    end
  end

  defp evidence_path(directory, ref), do: Path.join(directory, "evidence-#{ref}.json")
  defp digest(value), do: Base.encode16(:crypto.hash(:sha256, value), case: :lower)
end
