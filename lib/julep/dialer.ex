defmodule Julep.Dialer do
  @moduledoc false
  # Dials in a monitored helper process, so the client keeps handling its
  # mailbox while Mint blocks: callers can queue up and the connect timer can
  # fire. The helper hands the socket over in passive mode, so no socket message
  # can race the result, and reports `{Julep.Dialer, helper, result}`.

  alias Julep.Reason

  @type t :: {pid(), reference()}
  @type result :: {:ok, Mint.HTTP.t()} | {:error, term()}

  @spec start(Julep.Plan.dial(), timeout :: non_neg_integer()) :: t()
  def start(dial, timeout) do
    client = self()
    spawn_monitor(fn -> run(dial, timeout, client) end)
  end

  # Demonitors only. The helper is never killed, since it may already own the
  # socket; whatever an abandoned dial delivers is closed by discard/1.
  @spec cancel(t() | nil) :: nil
  def cancel(nil), do: nil

  def cancel({_pid, ref}) do
    Process.demonitor(ref, [:flush])
    nil
  end

  @spec discard(result()) :: :ok
  def discard({:ok, conn}) do
    {:ok, _conn} = Mint.HTTP.close(conn)
    :ok
  end

  def discard({:error, _reason}), do: :ok

  # An inner task bounds the whole dial by `timeout`, since Mint applies it to the
  # TCP connect, the tunnel and the TLS handshake separately. Killing the task is
  # safe here, unlike in cancel/1: the socket is handed to this process, so it
  # either dies with the task or arrives in the flush below and is closed.
  defp run(dial, timeout, client) do
    helper = self()

    {task, task_ref} =
      spawn_monitor(fn ->
        result = with {:ok, conn} <- open(dial), do: hand_over(conn, helper)
        send(helper, {__MODULE__, self(), result})
      end)

    result =
      receive do
        {__MODULE__, ^task, result} ->
          Process.demonitor(task_ref, [:flush])
          result

        {:DOWN, ^task_ref, :process, ^task, reason} ->
          {:error, {:open_error, reason}}
      after
        timeout ->
          Process.demonitor(task_ref, [:flush])
          Process.exit(task, :kill)
          flush_late_result(task)
          {:error, :connect_timeout}
      end

    result = with {:ok, conn} <- result, do: hand_over(conn, client)
    send(client, {__MODULE__, self(), result})
  end

  defp open({scheme, host, port, opts}) do
    case Mint.HTTP.connect(scheme, host, port, opts) do
      {:ok, conn} -> {:ok, conn}
      {:error, error} -> {:error, open_error(Reason.from_error(error))}
    end
  end

  # Mint nests errors from the CONNECT exchange under {:proxy, reason}. A TLS
  # failure on either leg is a plain transport error and stays an :open_error.
  defp open_error({:proxy, {:unexpected_status, status}}), do: {:tunnel_failed, status}
  defp open_error({:proxy, reason}), do: {:tunnel_error, reason}
  defp open_error(reason), do: {:open_error, reason}

  defp hand_over(conn, pid) do
    with {:ok, conn} <- Mint.HTTP.set_mode(conn, :passive),
         {:ok, conn} <- Mint.HTTP.controlling_process(conn, pid) do
      {:ok, conn}
    else
      {:error, error} -> {:error, {:open_error, Reason.from_error(error)}}
    end
  end

  defp flush_late_result(task) do
    receive do
      {__MODULE__, ^task, result} -> discard(result)
    after
      0 -> :ok
    end
  end
end
