defmodule Julep.SessionTest do
  use ExUnit.Case, async: true

  alias Julep.Response
  alias Julep.Session

  # Mint has no process of its own, so the test holds the connection and plays
  # the server on the other end of the socket by hand.

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  describe "upgrade/2" do
    test "writes the upgrade request" do
      {_session, _socket, request} = request()

      assert request =~ "GET /ws HTTP/1.1\r\n"
      assert request =~ "upgrade: websocket\r\n"
      assert request =~ "x-test: 1\r\n"
    end

    test "closes the connection and reports an open error when the socket has closed" do
      {conn, _socket} = open()
      {:ok, conn} = Mint.HTTP.close(conn)

      assert {:error, {:open_error, :einval}} = Session.upgrade(conn, {:ws, "/ws", []})
    end

    test "closes the connection and reports a header Mint rejects without its value" do
      {conn, socket} = open()

      assert {:error, {:upgrade_error, {:invalid_header_value, "x-bad"}}} =
               Session.upgrade(conn, {:ws, "/ws", [{"x-bad", "a\r\nb"}]})

      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
    end
  end

  describe "stream/2 before the upgrade completes" do
    test "waits for more when the response arrives in pieces" do
      {session, socket, request} = request()
      <<first::binary-size(11), rest::binary>> = response(request)

      :ok = :gen_tcp.send(socket, first)
      assert {:ok, session, []} = stream(session)

      :ok = :gen_tcp.send(socket, rest)
      assert {:ok, %Session{}, [{:upgraded, _response}]} = stream(session)
    end

    test "reports :upgraded on a 101" do
      {session, socket, request} = request()
      :ok = :gen_tcp.send(socket, response(request))

      assert {:ok, %Session{}, [{:upgraded, _response}]} = stream(session)
    end

    test "returns the frames that arrive with the 101" do
      {session, socket, request} = request()
      :ok = :gen_tcp.send(socket, [response(request), <<0x81, 5, "early">>])

      assert {:ok, %Session{}, [{:upgraded, _response}, {:frame, {:text, "early"}}]} =
               stream(session)
    end

    test "fails at the status line for any other status" do
      {session, socket, _request} = request()
      :ok = :gen_tcp.send(socket, "HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n")

      assert {:error, %Session{}, {:upgrade_failed, 403}} = stream(session)
    end

    test "reports an upgrade error for a response that is not HTTP" do
      {session, socket, _request} = request()
      :ok = :gen_tcp.send(socket, "garbage\r\n\r\n")

      assert {:error, %Session{}, {:upgrade_error, :invalid_status_line}} = stream(session)
    end

    test "reports an upgrade error for a 101 with the wrong accept header" do
      {session, socket, _request} = request()

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 101 Switching Protocols\r\n",
          "upgrade: websocket\r\nconnection: Upgrade\r\n",
          "sec-websocket-accept: wrong\r\n\r\n"
        ])

      assert {:error, %Session{}, {:upgrade_error, :invalid_nonce}} = stream(session)
    end

    test "reports the subprotocol the server chose and the headers of its response" do
      {session, socket, request} = request([{"sec-websocket-protocol", "v2, v1"}])
      :ok = :gen_tcp.send(socket, response(request, "sec-websocket-protocol: v1\r\n"))

      assert {:ok, %Session{}, [{:upgraded, response}]} = stream(session)
      assert %Response{subprotocol: "v1"} = response
      assert {"upgrade", "websocket"} in response.headers
    end

    test "accepts one asked for in a header of its own, whatever the case of its name" do
      headers = [{"sec-websocket-protocol", "v2"}, {"Sec-WebSocket-Protocol", "v1"}]
      {session, socket, request} = request(headers)
      :ok = :gen_tcp.send(socket, response(request, "sec-websocket-protocol: v1\r\n"))

      assert {:ok, %Session{}, [{:upgraded, _response}]} = stream(session)
    end

    test "reports no subprotocol for a server that chooses none of those asked for" do
      {session, socket, request} = request([{"sec-websocket-protocol", "v2, v1"}])
      :ok = :gen_tcp.send(socket, response(request))

      assert {:ok, %Session{}, [{:upgraded, %Response{subprotocol: nil}}]} = stream(session)
    end

    test "reports an upgrade error for a subprotocol the request did not ask for" do
      {session, socket, request} = request([{"sec-websocket-protocol", "v2, v1"}])
      :ok = :gen_tcp.send(socket, response(request, "sec-websocket-protocol: v3\r\n"))

      assert {:error, %Session{}, {:upgrade_error, :unrequested_subprotocol}} = stream(session)
    end

    test "reports an upgrade error for a subprotocol when the request asked for none" do
      {session, socket, request} = request()
      :ok = :gen_tcp.send(socket, response(request, "sec-websocket-protocol: v1\r\n"))

      assert {:error, %Session{}, {:upgrade_error, :unrequested_subprotocol}} = stream(session)
    end

    test "reports an upgrade error when the socket closes first" do
      {session, socket, _request} = request()
      :ok = :gen_tcp.close(socket)

      assert {:error, %Session{}, {:upgrade_error, :closed}} = stream(session)
    end
  end

  describe "stream/2 once upgraded" do
    test "returns each frame in a message" do
      {session, socket} = upgraded()
      :ok = :gen_tcp.send(socket, <<0x81, 1, "a", 0x82, 1, "b">>)

      assert {:ok, %Session{}, [{:frame, {:text, "a"}}, {:frame, {:binary, "b"}}]} =
               stream(session)
    end

    test "reports a ws error for a frame that breaks RFC 6455" do
      {session, socket} = upgraded()
      :ok = :gen_tcp.send(socket, <<0x81, 1::1, 1::7, 0::32, "a">>)

      assert {:ok, %Session{}, [{:error, {:ws_error, :masked_server_frame}}]} = stream(session)
    end

    test "reports a ws error for a text frame that is not UTF-8" do
      {session, socket} = upgraded()
      :ok = :gen_tcp.send(socket, <<0x81, 2, 0xC3, 0x28>>)

      assert {:ok, %Session{}, [{:error, {:ws_error, :invalid_utf8}}]} = stream(session)
    end

    test "reports a ws error for a frame Mint rejects" do
      {session, socket} = upgraded()
      :ok = :gen_tcp.send(socket, <<0x83, 0>>)

      assert {:ok, %Session{}, [{:error, {:ws_error, {:unsupported_opcode, _opcode}}}]} =
               stream(session)
    end

    test "leaves the bytes of a rejected frame out of the reason" do
      rejected = [
        invalid_utf8: <<0x81, 2, 0xC3, 0x28>>,
        invalid_close_payload: <<0x88, 1, 3>>,
        cannot_combine_frames: <<0x01, 1, "a", 0x81, 1, "b">>
      ]

      for {name, bytes} <- rejected do
        {session, socket} = upgraded()
        :ok = :gen_tcp.send(socket, bytes)

        assert {:ok, %Session{}, [{:error, {:ws_error, ^name}}]} = stream(session)
      end
    end

    test "reports a transport error when the socket closes" do
      {session, socket} = upgraded()
      :ok = :gen_tcp.close(socket)

      assert {:error, %Session{}, {:transport_error, :closed}} = stream(session)
    end
  end

  describe "send_frame/2" do
    test "writes a frame" do
      {session, socket} = upgraded()

      assert {:ok, %Session{}} = Session.send_frame(session, {:text, "hi"})
      assert {0x81, "hi"} = read_frame(socket)
    end

    test "sends {:close, reason} with status 1000" do
      {session, socket} = upgraded()

      assert {:ok, %Session{}} = Session.send_frame(session, {:close, "bye"})
      assert {0x88, <<1_000::16, "bye">>} = read_frame(socket)
    end

    test "reports a ws error for a frame Mint cannot encode" do
      {session, _socket} = upgraded()
      ping = {:ping, String.duplicate("a", 126)}

      assert {:error, %Session{}, {:ws_error, :payload_too_large}} =
               Session.send_frame(session, ping)
    end

    test "reports a transport error when the socket has closed" do
      {session, _socket} = upgraded()
      {:ok, conn} = Mint.HTTP.close(session.conn)

      assert {:error, %Session{}, {:transport_error, :closed}} =
               Session.send_frame(%{session | conn: conn}, {:text, "hi"})
    end
  end

  describe "close/1" do
    test "closes the connection" do
      {session, socket} = upgraded()

      assert :ok = Session.close(session)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
    end

    test "accepts no session" do
      assert :ok = Session.close(nil)
    end
  end

  defp open do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
    {:ok, socket} = :gen_tcp.accept(listener)
    {conn, socket}
  end

  defp request(headers \\ []) do
    {conn, socket} = open()
    {:ok, session} = Session.upgrade(conn, {:ws, "/ws", [{"x-test", "1"} | headers]})
    {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
    {session, socket, request}
  end

  defp upgraded do
    {session, socket, request} = request()
    :ok = :gen_tcp.send(socket, response(request))
    {:ok, session, [{:upgraded, _response}]} = stream(session)
    {session, socket}
  end

  defp response(request, headers \\ "") do
    [_header, key] = Regex.run(~r/sec-websocket-key: (\S+)/, request)
    accept = Base.encode64(:crypto.hash(:sha, key <> @guid))

    "HTTP/1.1 101 Switching Protocols\r\n" <>
      "upgrade: websocket\r\nconnection: Upgrade\r\n" <>
      headers <>
      "sec-websocket-accept: #{accept}\r\n\r\n"
  end

  # The socket is the only thing that writes to this process.
  defp stream(session) do
    receive do
      message -> Session.stream(session, message)
    after
      1_000 -> flunk("the socket delivered nothing")
    end
  end

  # Client frames are masked; the tests only send short ones.
  defp read_frame(socket) do
    {:ok, <<opcode, 1::1, len::7, mask::binary-size(4), masked::binary-size(len)>>} =
      :gen_tcp.recv(socket, 0, 1_000)

    key = binary_part(:binary.copy(mask, div(len, 4) + 1), 0, len)
    {opcode, :crypto.exor(masked, key)}
  end
end
