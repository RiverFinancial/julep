defmodule Julep.ClientCase do
  @moduledoc false
  # What the tests of a running client share: starting one, putting its
  # messages in order, firing its timers and listening to its telemetry.

  use ExUnit.CaseTemplate

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Julep.TestClient

  using do
    quote do
      import Julep.ClientCase

      alias Julep.TestClient
      alias Julep.TestProxy
      alias Julep.TestRawServer
      alias Julep.TestServer
    end
  end

  # Starts a test client that reports to the calling test and stops with it.
  # Takes the options of Julep.start_link/2, and a function for any callback
  # the test wants to answer itself. See Julep.TestClient.
  def start_client!(opts) do
    {:ok, client} = Julep.start_link(TestClient, client_opts(opts))
    on_exit(fn -> stop_client(client) end)
    client
  end

  # Starts a test client and waits for its first connection.
  def connect_client!(opts) do
    client = start_client!(opts)
    assert_receive {:client, ^client, {:connected, 1}}
    client
  end

  # An answer that stops the client, for any callback that takes one argument
  # besides the state.
  def stop(reason \\ :normal), do: fn _argument, state -> {:stop, reason, state} end

  # An answer to prepare/3 that adds a header to the upgrade request.
  def upgrade_header(name, value) do
    fn
      :upgrade, request, _state -> put_header(request, name, value)
      _stage, request, _state -> request
    end
  end

  # An answer to prepare/3 that adds a header to the proxy's CONNECT request.
  def connect_header(name, value) do
    fn
      :connect, request, _state -> put_header(request, name, value)
      _stage, request, _state -> request
    end
  end

  def put_header(request, name, value),
    do: %{request | headers: [{name, value} | request.headers]}

  # The client takes its messages in order and the test client echoes what it
  # does not know. Once this reference comes back, everything sent to the
  # client before it has been handled, and so has anything it sent the test.
  def sync(client) do
    barrier = make_ref()
    send(client, barrier)
    assert_receive {:client, ^client, {:info, ^barrier}}
  end

  # The message the client's timer delivers when it fires.
  def timer_message(client, name) do
    ref = Map.fetch!(:sys.get_state(client).timers, name)
    {:timeout, ref, {Julep.Timers, name}}
  end

  def fire(client, name), do: send(client, timer_message(client, name))

  # Handlers are global and tests run concurrently, so forward only the events
  # from this test's own server.
  def attach(events, url) do
    id = make_ref()
    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward_telemetry/4, {self(), url})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward_telemetry(event, measurements, %{url: url} = metadata, {test, url}),
    do: send(test, {:telemetry, event, measurements, metadata})

  def forward_telemetry(_event, _measurements, _metadata, _config), do: :ok

  def proxy(url, opts \\ []) do
    {:ok, proxy} = Julep.Proxy.new(url, opts)
    proxy
  end

  def ws_url(port), do: "ws://127.0.0.1:#{port}/ws"
  def wss_url(port), do: "wss://localhost:#{port}/ws"

  # The options start_client!/1 passes to Julep, for a test that starts the
  # client another way.
  def client_opts(opts) do
    {answers, opts} = Keyword.split(opts, TestClient.callbacks())
    opts = Keyword.put_new(opts, :backoff, fn _failures -> 0 end)
    [arg: [test: self()] ++ answers] ++ opts
  end

  # A normal test exit leaves a linked client running, so stop it explicitly.
  def stop_client(client) do
    GenServer.stop(client, :normal, 1_000)
  catch
    :exit, _reason -> :ok
  end
end
