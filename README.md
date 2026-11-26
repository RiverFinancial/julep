# Julep

WebSocket clients for Elixir, built on [Mint](https://github.com/elixir-mint/mint)
and [Mint.WebSocket](https://github.com/elixir-mint/mint_web_socket).

A Julep client is a process that owns one WebSocket connection for its whole
life. Julep dials the server, upgrades the connection, answers pings and
reconnects when the connection drops. Your module decides what happens to
frames and lifecycle events through callbacks shaped like a GenServer's.

  * Reconnects with backoff, sends keepalive pings and drops idle connections.
  * Tunnels `wss://` connections through HTTP and HTTPS proxies.
  * Shapes the upgrade request before every attempt, so signatures stay fresh.
  * Rejects server frames that break RFC 6455, which Mint.WebSocket accepts.
  * Emits telemetry for connection attempts, disconnects and frames.

Julep is not released yet, and its API may change before 0.1.0.

## Installation

```elixir
def deps do
  [
    {:julep, "~> 0.1"}
  ]
end
```

## Usage

```elixir
defmodule MyApp.Ticker do
  use Julep

  def start_link(url), do: Julep.start_link(__MODULE__, url: url, keepalive: 15_000)

  @impl Julep
  def init(_arg), do: {:ok, %{}}

  # Runs after every successful connection, including reconnects.
  @impl Julep
  def handle_connect(state),
    do: {:noreply, state, {:send, {:text, ~s({"subscribe":"ticker"})}}}

  @impl Julep
  def handle_frame({:text, json}, state) do
    IO.puts(json)
    {:noreply, state}
  end

  @impl Julep
  def handle_disconnect(_reason, state), do: {:reconnect, state}

  # Runs before every connection attempt, so the timestamp is always fresh.
  @impl Julep
  def prepare(:upgrade, request, _state) do
    timestamp = Integer.to_string(System.os_time(:second))
    %{request | headers: [{"x-timestamp", timestamp} | request.headers]}
  end

  def prepare(_stage, request, _state), do: request
end
```

Start it under a supervisor, which `use Julep` makes possible with a
`child_spec/1`:

```elixir
children = [{MyApp.Ticker, "wss://example.com/ws"}]
```

Or start it and wait for the first connection in one call:

```elixir
{:ok, pid} = Julep.connect(MyApp.Ticker, url: "wss://example.com/ws")
```

See `Julep` for the callbacks, their return values and every option.

## Proxies

Julep tunnels `wss://` connections through an HTTP or HTTPS proxy with a
`CONNECT` request, negotiating TLS with the server inside the tunnel. It does not
read proxy settings from the environment, so resolve them the way your
application does and pass a `Julep.Proxy`:

```elixir
{:ok, proxy} = Julep.Proxy.new(System.fetch_env!("HTTPS_PROXY"))
Julep.start_link(MyApp.Ticker, url: "wss://example.com/ws", proxy: proxy)
```

Plaintext `ws://` URLs cannot be proxied, since Mint only tunnels TLS
connections through `CONNECT`.

## Telemetry

See `Julep.Telemetry` for the events and their measurements and metadata.

## License

Julep is released under the MIT License. See [LICENSE](https://github.com/RiverFinancial/julep/blob/main/LICENSE).
