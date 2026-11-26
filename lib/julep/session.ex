defmodule Julep.Session do
  @moduledoc false
  # One Mint connection carrying one WebSocket. It turns socket messages into
  # events and frames into socket writes, and makes no lifecycle decisions: the
  # server decides what each event means in the current phase.

  alias Julep.FrameCheck
  alias Julep.Reason

  @enforce_keys [:conn, :ref]
  defstruct [
    :conn,
    :ref,
    :websocket,
    upgrade_headers: [],
    early_data: [],
    frame_check: FrameCheck.new()
  ]

  @type t :: %__MODULE__{
          conn: Mint.HTTP.t(),
          ref: Mint.Types.request_ref(),
          websocket: Mint.WebSocket.t() | nil,
          upgrade_headers: Mint.Types.headers(),
          early_data: iodata(),
          frame_check: FrameCheck.t()
        }

  @type event :: :upgraded | {:frame, Mint.WebSocket.frame()} | {:error, term()}

  @spec upgrade(Mint.HTTP.t(), Julep.Plan.upgrade()) :: {:ok, t()} | {:error, term()}
  def upgrade(conn, {scheme, target, headers}) do
    with {:ok, conn} <- activate(conn),
         {:ok, conn, ref} <- request_upgrade(scheme, conn, target, headers) do
      {:ok, %__MODULE__{conn: conn, ref: ref}}
    end
  end

  @spec stream(t(), term()) :: {:ok, t(), [event()]} | {:error, t(), term()}
  def stream(%__MODULE__{websocket: nil} = session, message) do
    case Mint.WebSocket.stream(session.conn, message) do
      {:ok, conn, responses} ->
        upgrade_responses(responses, %{session | conn: conn})

      {:error, conn, error, _responses} ->
        {:error, %{session | conn: conn}, {:upgrade_error, Reason.from_error(error)}}
    end
  end

  def stream(%__MODULE__{} = session, message) do
    case Mint.WebSocket.stream(session.conn, message) do
      {:ok, conn, responses} ->
        websocket_responses(responses, %{session | conn: conn}, [])

      {:error, conn, error, _responses} ->
        {:error, %{session | conn: conn}, {:transport_error, Reason.from_error(error)}}
    end
  end

  @spec send_frame(t(), Julep.frame()) :: {:ok, t()} | {:error, t(), term()}
  def send_frame(%__MODULE__{} = session, frame) do
    case Mint.WebSocket.encode(session.websocket, normalize(frame)) do
      {:ok, websocket, data} ->
        session = %{session | websocket: websocket}

        case Mint.WebSocket.stream_request_body(session.conn, session.ref, data) do
          {:ok, conn} ->
            {:ok, %{session | conn: conn}}

          {:error, conn, error} ->
            {:error, %{session | conn: conn}, {:transport_error, Reason.from_error(error)}}
        end

      {:error, websocket, error} ->
        {:error, %{session | websocket: websocket}, {:ws_error, Reason.from_error(error)}}
    end
  end

  @spec close(t() | nil) :: :ok
  def close(nil), do: :ok

  def close(%__MODULE__{conn: conn}) do
    {:ok, _conn} = Mint.HTTP.close(conn)
    :ok
  end

  defp activate(conn) do
    case Mint.HTTP.set_mode(conn, :active) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, error} ->
        {:ok, _conn} = Mint.HTTP.close(conn)
        {:error, {:open_error, Reason.from_error(error)}}
    end
  end

  defp request_upgrade(scheme, conn, target, headers) do
    case Mint.WebSocket.upgrade(scheme, conn, target, headers) do
      {:ok, conn, ref} ->
        {:ok, conn, ref}

      {:error, conn, error} ->
        {:ok, _conn} = Mint.HTTP.close(conn)
        {:error, {:upgrade_error, Reason.from_error(error)}}
    end
  end

  defp upgrade_responses([], session), do: {:ok, session, []}

  defp upgrade_responses([{:status, ref, 101} | rest], %{ref: ref} = session),
    do: upgrade_responses(rest, session)

  # Fail at the status line rather than buffer a body that may never end.
  defp upgrade_responses([{:status, ref, status} | _rest], %{ref: ref} = session),
    do: {:error, session, {:upgrade_failed, status}}

  defp upgrade_responses([{:headers, ref, headers} | rest], %{ref: ref} = session),
    do: upgrade_responses(rest, %{session | upgrade_headers: session.upgrade_headers ++ headers})

  # Frames the server sends in the same segment as the 101 arrive as response data.
  defp upgrade_responses([{:data, ref, data} | rest], %{ref: ref} = session),
    do: upgrade_responses(rest, %{session | early_data: [session.early_data, data]})

  defp upgrade_responses([{:done, ref} | _rest], %{ref: ref} = session), do: establish(session)

  defp upgrade_responses([{:error, ref, error} | _rest], %{ref: ref} = session),
    do: {:error, session, {:upgrade_error, Reason.from_error(error)}}

  # Mint.WebSocket.new/4 has to run while handling the message that completed
  # the 101: frame bytes that reach Mint's plain HTTP/1 parser after it make Mint
  # close the socket. Only a 101 gets this far; any other status failed at the
  # status line.
  #
  # Dialyzer concludes that Mint.WebSocket.new/4 never succeeds, for any caller,
  # though every connection goes through it; the warning is silenced here only.
  @dialyzer {:nowarn_function, establish: 1}
  defp establish(session) do
    case Mint.WebSocket.new(session.conn, session.ref, 101, session.upgrade_headers) do
      {:ok, conn, websocket} ->
        early_data = IO.iodata_to_binary(session.early_data)

        session = %{
          session
          | conn: conn,
            websocket: websocket,
            upgrade_headers: [],
            early_data: []
        }

        {session, events} = decode(early_data, session)
        {:ok, session, [:upgraded | events]}

      {:error, conn, error} ->
        {:error, %{session | conn: conn}, {:upgrade_error, Reason.from_error(error)}}
    end
  end

  defp websocket_responses([], session, events), do: {:ok, session, events}

  defp websocket_responses([{:data, ref, data} | rest], %{ref: ref} = session, events) do
    {session, decoded} = decode(data, session)
    websocket_responses(rest, session, events ++ decoded)
  end

  defp websocket_responses([{:error, ref, error} | _rest], %{ref: ref} = session, events),
    do: {:ok, session, events ++ [{:error, {:transport_error, Reason.from_error(error)}}]}

  defp websocket_responses([_response | rest], session, events),
    do: websocket_responses(rest, session, events)

  # FrameCheck sees the raw bytes first, since decoding strips the header bits it
  # judges. A violation fails the connection (RFC 6455 section 7.1.7), so the
  # rest of the chunk is dropped.
  defp decode("", session), do: {session, []}

  defp decode(data, session) do
    case FrameCheck.check(session.frame_check, data) do
      {:ok, frame_check} ->
        case Mint.WebSocket.decode(session.websocket, data) do
          {:ok, websocket, frames} ->
            {%{session | websocket: websocket, frame_check: frame_check},
             Enum.map(frames, &frame_event/1)}

          {:error, websocket, error} ->
            {%{session | websocket: websocket, frame_check: frame_check},
             [{:error, {:ws_error, Reason.from_error(error)}}]}
        end

      {:error, violation} ->
        {session, [{:error, {:ws_error, violation}}]}
    end
  end

  defp frame_event({:error, reason}), do: {:error, {:ws_error, reason}}
  defp frame_event(frame), do: {:frame, frame}

  # Mint's encoder wants binary payloads and a status code alongside any close
  # reason.
  defp normalize(frame) when frame in [:close, :ping, :pong], do: frame
  defp normalize({:close, code, reason}), do: {:close, code, IO.iodata_to_binary(reason)}
  defp normalize({:close, reason}), do: {:close, 1_000, IO.iodata_to_binary(reason)}

  defp normalize({type, payload}) when type in [:text, :binary, :ping, :pong],
    do: {type, IO.iodata_to_binary(payload)}
end
