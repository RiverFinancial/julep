defmodule Julep.TestProxy do
  @moduledoc false
  # An in-process HTTP CONNECT proxy for tests, plaintext or TLS, stopped with
  # the test. It handles connections one at a time and reports
  # {:proxy, pid, {:connect, "host:port", headers}} for each CONNECT, with
  # headers as downcased {name, value} tuples.
  #
  # Modes:
  #   :tunnel            - dial the origin, answer 200 and relay bytes both ways
  #   {:reject, status}  - answer with that status without dialing

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @spec start(term()) :: :inet.port_number()
  def start(mode \\ :tunnel), do: launch(mode, :gen_tcp, [])

  @spec start_tls(term()) :: {:inet.port_number(), [:public_key.der_encoded()]}
  def start_tls(mode \\ :tunnel) do
    {server_opts, cacerts} = Julep.TestTLS.proxy()
    {launch(mode, :ssl, server_opts), cacerts}
  end

  defp launch(mode, transport, tls_opts) do
    ready = make_ref()
    caller = self()
    test = self()

    serve = fn ->
      opts = [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
      {:ok, listener} = transport.listen(0, opts ++ tls_opts)
      send(caller, {ready, port(listener, transport)})
      accept_loop(listener, test, mode, transport)
    end

    start_supervised!(Supervisor.child_spec({Task, serve}, id: make_ref()))

    receive do
      {^ready, port} -> port
    end
  end

  defp port(listener, :gen_tcp), do: listener |> :inet.port() |> elem(1)
  defp port(listener, :ssl), do: listener |> :ssl.sockname() |> elem(1) |> elem(1)

  defp accept_loop(listener, test, mode, transport) do
    case accept(listener, transport) do
      {:ok, client} -> handle(client, test, mode, transport)
      {:error, _reason} -> :ok
    end

    accept_loop(listener, test, mode, transport)
  end

  defp accept(listener, :gen_tcp), do: :gen_tcp.accept(listener)

  defp accept(listener, :ssl) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      :ssl.handshake(socket, 5_000)
    end
  end

  defp handle(client, test, mode, transport) do
    case transport.recv(client, 0, 5_000) do
      {:ok, request_line} ->
        ["CONNECT", host_port | _version] = String.split(String.trim(request_line), " ")
        headers = read_headers(client, transport, [])
        send(test, {:proxy, self(), {:connect, host_port, headers}})
        respond(client, host_port, mode, transport)

      {:error, _reason} ->
        transport.close(client)
    end
  end

  defp respond(client, _host_port, {:reject, status}, transport) do
    transport.send(client, "HTTP/1.1 #{status} Proxy Rejected\r\n\r\n")
    transport.close(client)
  end

  defp respond(client, host_port, :tunnel, transport) do
    [host, port] = String.split(host_port, ":")
    opts = [:binary, active: false]

    case :gen_tcp.connect(String.to_charlist(host), String.to_integer(port), opts, 5_000) do
      {:ok, origin} ->
        transport.send(client, "HTTP/1.1 200 Connection established\r\n\r\n")
        :ok = setopts(client, [packet: :raw, active: true], transport)
        :ok = :inet.setopts(origin, packet: :raw, active: true)
        relay(client, origin, transport)

      {:error, _reason} ->
        transport.send(client, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
        transport.close(client)
    end
  end

  defp setopts(socket, opts, :gen_tcp), do: :inet.setopts(socket, opts)
  defp setopts(socket, opts, :ssl), do: :ssl.setopts(socket, opts)

  defp read_headers(socket, transport, headers) do
    case transport.recv(socket, 0, 5_000) do
      {:ok, "\r\n"} ->
        Enum.reverse(headers)

      {:ok, line} ->
        [name, value] = line |> String.trim() |> String.split(":", parts: 2)
        read_headers(socket, transport, [{String.downcase(name), String.trim(value)} | headers])

      {:error, _reason} ->
        Enum.reverse(headers)
    end
  end

  defp relay(client, origin, transport) do
    receive do
      {tag, ^client, data} when tag in [:tcp, :ssl] ->
        :ok = :gen_tcp.send(origin, data)
        relay(client, origin, transport)

      {:tcp, ^origin, data} ->
        :ok = transport.send(client, data)
        relay(client, origin, transport)

      {tag, _socket} when tag in [:tcp_closed, :ssl_closed] ->
        transport.close(client)
        :gen_tcp.close(origin)
    end
  end
end
