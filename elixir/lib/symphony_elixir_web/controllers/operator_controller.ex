defmodule SymphonyElixirWeb.OperatorController do
  @moduledoc "Loopback endpoint for authenticated operator commands."

  use Phoenix.Controller, formats: [:json]
  alias Plug.Conn
  alias SymphonyElixir.OperatorAccess
  alias SymphonyElixirWeb.Endpoint

  @spec command(Conn.t(), map()) :: Conn.t()
  def command(%Conn{remote_ip: {127, 0, 0, 1}, host: "127.0.0.1"} = conn, _params) do
    proof = OperatorAccess.proof(get_req_header(conn, "authorization"))

    with [] <- get_req_header(conn, "origin"),
         true <- is_binary(proof) do
      server = Endpoint.config(:orchestrator) || SymphonyElixir.Orchestrator
      deadline = System.monotonic_time(:millisecond) + 5_000
      dispatch(conn, server, {:operator, proof, conn.remote_ip, deadline, conn.body_params})
    else
      _denied -> unauthorized(conn)
    end
  end

  def command(conn, _params), do: unauthorized(conn)

  defp dispatch(conn, server, message) do
    case call_operator(server, message) do
      {:ok, result} -> json(conn, result)
      {:error, :operator_unauthorized} -> unauthorized(conn)
      {:error, :operator_unavailable} -> conn |> put_status(503) |> json(%{error: :operator_unavailable})
      {:error, reason} when is_atom(reason) -> conn |> put_status(409) |> json(%{error: reason})
      _unavailable -> conn |> put_status(503) |> json(%{error: :operator_unavailable})
    end
  end

  defp unauthorized(conn), do: conn |> put_status(401) |> json(%{error: :operator_unauthorized})

  defp call_operator(server, message) do
    GenServer.call(server, message, 40_000)
  catch
    :exit, _reason -> {:error, :operator_unavailable}
  end
end
