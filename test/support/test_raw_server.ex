defmodule Julep.TestRawServer do
  @moduledoc false
  # A bare-socket WebSocket server for protocol cases Bandit won't produce, such
  # as ignoring a close frame or sending frames a client must reject. It answers
  # the upgrade by hand, appending `after_upgrade` to the same write, and never
  # answers anything after that.
  #
  # It reports to the test that started it as the Bandit server does, as
  # {:server, pid, event}: :accepted once it has answered the upgrade,
  # {:frame, type} for each frame the client sends, and {:close, code, reason}
  # for a close frame that carries them. It writes `bytes` on {:push, bytes} and
  # stops reading on :stall.

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  @spec start(binary()) :: :inet.port_number()
  def start(after_upgrade \\ <<>>) do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    serve = fn -> serve(listener, test, after_upgrade) end
    start_supervised!(Supervisor.child_spec({Task, serve}, id: make_ref()))
    port
  end

  defp serve(listener, test, after_upgrade) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, request} = read_request(socket, "")
    accept = Base.encode64(:crypto.hash(:sha, header(request, "sec-websocket-key") <> @guid))

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 101 Switching Protocols\r\n",
        "upgrade: websocket\r\nconnection: Upgrade\r\n",
        "sec-websocket-accept: #{accept}\r\n\r\n",
        after_upgrade
      ])

    send(test, {:server, self(), :accepted})
    loop(socket, test)
  end

  defp loop(socket, test) do
    :ok = :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, data} ->
        Enum.each(frames(data), &report(test, &1))
        loop(socket, test)

      {:push, bytes} ->
        :ok = :gen_tcp.send(socket, bytes)
        loop(socket, test)

      :stall ->
        Process.sleep(:infinity)

      {:tcp_closed, ^socket} ->
        :ok
    end
  end

  defp read_request(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      {:ok, buffer}
    else
      with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000),
           do: read_request(socket, buffer <> data)
    end
  end

  defp header(request, name),
    do: Enum.find_value(String.split(request, "\r\n"), &header_value(&1, name))

  defp header_value(line, name) do
    case String.split(line, ":", parts: 2) do
      [key, value] -> if String.downcase(key) == name, do: String.trim(value)
      _line -> nil
    end
  end

  defp report(test, {:close, <<code::16, reason::binary>>}) do
    send(test, {:server, self(), {:frame, :close}})
    send(test, {:server, self(), {:close, code, reason}})
  end

  defp report(test, {opcode, _payload}), do: send(test, {:server, self(), {:frame, opcode}})

  # Client frames are masked; the tests only send short ones.
  defp frames(<<_fin::1, _rsv::3, opcode::4, 1::1, len::7, mask::binary-size(4), rest::binary>>)
       when len < 126 do
    <<masked::binary-size(^len), rest::binary>> = rest
    [{opcode_name(opcode), unmask(masked, mask)} | frames(rest)]
  end

  defp frames(_rest), do: []

  defp unmask(masked, mask) do
    size = byte_size(masked)
    :crypto.exor(masked, binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size))
  end

  defp opcode_name(0x1), do: :text
  defp opcode_name(0x2), do: :binary
  defp opcode_name(0x8), do: :close
  defp opcode_name(0x9), do: :ping
  defp opcode_name(0xA), do: :pong
end
