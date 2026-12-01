defmodule SymphonyElixir.OperatorCLI do
  @moduledoc "Client for the local operator endpoint. Reads credentials and issue text from files."

  alias SymphonyElixir.OperatorAccess

  @usage """
  Usage: symphony operator --port PORT --token-file FILE register JIRA_KEY_OR_URL [--body-file FILE]
         symphony operator --port PORT --token-file FILE status LINEAR_UUID
         symphony operator --port PORT --token-file FILE approve LINEAR_UUID PACKAGE
         symphony operator --port PORT --token-file FILE qa LINEAR_UUID PACKAGE --body-file FILE
  """

  @switches [port: :integer, token_file: :string, body_file: :string]

  @doc "Runs a single command against the current daemon and returns its JSON result."
  @spec run([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def run(args) do
    with {opts, positional, []} <- OptionParser.parse(args, strict: @switches),
         port when is_integer(port) and port in 1..65_535 <- opts[:port],
         {:ok, token} <- OperatorAccess.token(opts[:token_file]),
         {:ok, command} <- request_body(positional, opts[:body_file]),
         {:ok, _started} <- Application.ensure_all_started(:req) do
      send_command(port, token, command)
    else
      {:error, :invalid_operator_key} -> {:error, "Invalid or missing private operator key"}
      _invalid -> {:error, String.trim(@usage)}
    end
  end

  defp request_body(["register", reference], file) do
    with {:ok, text} <- read_text(file), do: {:ok, %{action: "register", reference: reference, text: text}}
  end

  defp request_body(["status", id], nil), do: {:ok, %{action: "status", issue: id}}

  defp request_body(["approve", id, package], nil), do: {:ok, %{action: "approve", issue: id, package: package}}

  defp request_body(["qa", id, package], file) when is_binary(file) do
    with {:ok, text} <- read_text(file), do: {:ok, %{action: "qa", issue: id, package: package, text: text}}
  end

  defp request_body(_args, _file), do: {:error, :invalid_command}

  defp read_text(nil), do: {:ok, nil}

  defp read_text(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 4097)) do
      {:ok, text} when is_binary(text) and byte_size(text) in 1..4096 -> {:ok, text}
      _invalid -> {:error, :invalid_body_file}
    end
  end

  defp send_command(port, token, command) do
    url = "http://127.0.0.1:#{port}/api/v1/operator"
    options = [json: command, headers: [{"authorization", "Bearer " <> token}], receive_timeout: 45_000, retry: false, redirect: false]

    case Req.post(url, options) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{body: %{"error" => error}}} when is_binary(error) -> {:error, error}
      _unavailable -> {:error, "Operator endpoint unavailable. Check status before retrying."}
    end
  end
end
