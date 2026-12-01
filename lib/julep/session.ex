defmodule Julep.Session do
  @moduledoc false
  # One Mint connection carrying one WebSocket. It turns socket messages into
  # events and frames into writes, and makes no lifecycle decisions itself.

  alias Julep.FrameCheck
  alias Julep.Reason
  alias Julep.Response

  @enforce_keys [:conn, :ref]
  defstruct [
    :conn,
    :ref,
    :websocket,
    :frame_check,
    subprotocols: [],
    upgrade_headers: [],
    early_data: []
  ]

  @type t :: %__MODULE__{
          conn: Mint.HTTP.t(),
          ref: Mint.Types.request_ref(),
          websocket: Mint.WebSocket.t() | nil,
          subprotocols: [String.t()],
          upgrade_headers: Mint.Types.headers(),
          early_data: iodata(),
          frame_check: FrameCheck.t()
        }

  @type event ::
          {:upgraded, Response.t()} | {:frame, Mint.WebSocket.frame()} | {:error, term()}

  @spec upgrade(Mint.HTTP.t(), Julep.Plan.upgrade(), FrameCheck.t()) ::
          {:ok, t()} | {:error, term()}
  def upgrade(conn, {scheme, target, headers}, frame_check \\ FrameCheck.new()) do
    with {:ok, conn} <- activate(conn),
         {:ok, conn, ref} <- request_upgrade(scheme, conn, target, headers) do
      {:ok,
       %__MODULE__{
         conn: conn,
         ref: ref,
         frame_check: frame_check,
         subprotocols: extract_requested_subprotocols(headers)
       }}
    end
  end

  @spec stream(t(), term()) :: {:ok, t(), [event()]} | {:error, t(), term()}
  def stream(%__MODULE__{websocket: nil} = session, message) do
    case Mint.WebSocket.stream(session.conn, message) do
      {:ok, conn, responses} ->
        upgrade_responses(responses, %{session | conn: conn})

      {:error, conn, error, _responses} ->
        {:error, %{session | conn: conn}, {:upgrade_error, Reason.error_from_mint(error)}}
    end
  end

  def stream(%__MODULE__{} = session, message) do
    case Mint.WebSocket.stream(session.conn, message) do
      {:ok, conn, responses} ->
        websocket_responses(responses, %{session | conn: conn}, [])

      {:error, conn, error, _responses} ->
        {:error, %{session | conn: conn}, {:transport_error, Reason.error_from_mint(error)}}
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
            {:error, %{session | conn: conn}, {:transport_error, Reason.error_from_mint(error)}}
        end

      {:error, websocket, error} ->
        {:error, %{session | websocket: websocket}, {:ws_error, Reason.error_from_mint(error)}}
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
        {:error, {:open_error, Reason.error_from_mint(error)}}
    end
  end

  defp request_upgrade(scheme, conn, target, headers) do
    case Mint.WebSocket.upgrade(scheme, conn, target, headers) do
      {:ok, conn, ref} ->
        {:ok, conn, ref}

      {:error, conn, error} ->
        {:ok, _conn} = Mint.HTTP.close(conn)
        {:error, {:upgrade_error, Reason.error_from_mint(error)}}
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

  defp upgrade_responses([{:done, ref} | _rest], %{ref: ref} = session) do
    case check_subprotocol(session.upgrade_headers, session.subprotocols) do
      {:ok, subprotocol} ->
        establish(session, %Response{subprotocol: subprotocol, headers: session.upgrade_headers})

      {:error, reason} ->
        {:error, session, {:upgrade_error, reason}}
    end
  end

  defp upgrade_responses([{:error, ref, error} | _rest], %{ref: ref} = session),
    do: {:error, session, {:upgrade_error, Reason.error_from_mint(error)}}

  defp extract_requested_subprotocols(headers) do
    headers
    |> Enum.filter(fn {name, _value} -> String.downcase(name) == "sec-websocket-protocol" end)
    |> Enum.flat_map(fn {_name, value} -> String.split(value, ",") end)
    |> Enum.map(&String.trim/1)
  end

  # RFC 6455 section 4.1 fails a connection whose server names a subprotocol
  # the client did not request. A server may also choose none.
  defp check_subprotocol(response_headers, requested) do
    case List.keyfind(response_headers, "sec-websocket-protocol", 0) do
      nil ->
        {:ok, nil}

      {_name, subprotocol} ->
        if subprotocol in requested do
          {:ok, subprotocol}
        else
          {:error, :unrequested_subprotocol}
        end
    end
  end

  # Mint.WebSocket.new/4 has to run while handling the message that completed
  # the 101: frame bytes that reach Mint's plain HTTP/1 parser after it make Mint
  # close the socket. Only a 101 gets this far; any other status failed at the
  # status line.
  #
  # Dialyzer concludes that Mint.WebSocket.new/4 never succeeds, for any caller,
  # though every connection goes through it; the warning is silenced here only.
  @dialyzer {:nowarn_function, establish: 2}
  defp establish(session, response) do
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
        {:ok, session, [{:upgraded, response} | events]}

      {:error, conn, error} ->
        {:error, %{session | conn: conn}, {:upgrade_error, Reason.error_from_mint(error)}}
    end
  end

  defp websocket_responses([], session, events), do: {:ok, session, events}

  defp websocket_responses([{:data, ref, data} | rest], %{ref: ref} = session, events) do
    {session, decoded} = decode(data, session)
    websocket_responses(rest, session, events ++ decoded)
  end

  defp websocket_responses([{:error, ref, error} | _rest], %{ref: ref} = session, events),
    do: {:ok, session, events ++ [{:error, {:transport_error, Reason.error_from_mint(error)}}]}

  defp websocket_responses([_response | rest], session, events),
    do: websocket_responses(rest, session, events)

  defp decode(<<>>, session), do: {session, []}

  defp decode(data, session) do
    case FrameCheck.check(session.frame_check, data) do
      {:ok, frame_check} ->
        case Mint.WebSocket.decode(session.websocket, data) do
          {:ok, websocket, frames} ->
            {%{session | websocket: websocket, frame_check: frame_check},
             Enum.map(frames, &frame_event/1)}

          {:error, websocket, error} ->
            {%{session | websocket: websocket, frame_check: frame_check},
             [{:error, {:ws_error, Reason.error_from_mint(error)}}]}
        end

      {:error, violation} ->
        # Any violation fails the connection, per RFC 6455 section 7.1.7.
        {session, [{:error, {:ws_error, violation}}]}
    end
  end

  defp frame_event({:error, reason}), do: {:error, {:ws_error, Reason.error_from_mint(reason)}}
  defp frame_event(frame), do: {:frame, frame}

  # Mint's encoder expects binary payloads, and a status code alongside any
  # close reason.
  defp normalize(frame) when frame in [:close, :ping, :pong], do: frame
  defp normalize({:close, code, reason}), do: {:close, code, IO.iodata_to_binary(reason)}
  defp normalize({:close, reason}), do: {:close, 1_000, IO.iodata_to_binary(reason)}

  defp normalize({type, payload}) when type in [:text, :binary, :ping, :pong],
    do: {type, IO.iodata_to_binary(payload)}
end
