defmodule Julep.Plan do
  @moduledoc false
  # How to reach the origin, fixed when the client starts: the Mint arguments for
  # the dial and for the upgrade. Origin TLS options ride whichever leg negotiates
  # the origin's TLS, the direct dial or the destination inside a CONNECT tunnel.
  # A proxy's own TLS options ride only the proxy leg.

  alias Julep.Endpoint
  alias Julep.Proxy
  alias Julep.Request

  @enforce_keys [:endpoint, :send_timeout]
  defstruct [:endpoint, :proxy, :send_timeout, tls_opts: [], subprotocols: []]

  @type t :: %__MODULE__{
          endpoint: Endpoint.t(),
          proxy: Proxy.t() | nil,
          send_timeout: pos_integer(),
          tls_opts: keyword(),
          subprotocols: [String.t()]
        }

  @type headers :: [{String.t(), String.t()}]
  @type dial :: {:http | :https, String.t(), :inet.port_number(), keyword()}
  @type upgrade :: {:ws | :wss, String.t(), headers()}

  @default_send_timeout :timer.seconds(10)

  @spec new(keyword()) :: t()
  def new(opts) do
    endpoint = Endpoint.new(Keyword.fetch!(opts, :url))
    proxy = Keyword.get(opts, :proxy)

    # Mint's public API only tunnels TLS destinations through CONNECT; plaintext
    # ones would be forward-proxied, which does not carry a WebSocket upgrade.
    if proxy != nil and endpoint.scheme == :ws do
      raise ArgumentError, "a :proxy can only tunnel wss:// URLs"
    end

    %__MODULE__{
      endpoint: endpoint,
      proxy: proxy,
      send_timeout: Keyword.get(opts, :send_timeout, @default_send_timeout),
      tls_opts: Keyword.get(opts, :tls_opts, []),
      subprotocols: Keyword.get(opts, :subprotocols, [])
    }
  end

  @spec tunnelled?(t()) :: boolean()
  def tunnelled?(%__MODULE__{proxy: proxy}), do: proxy != nil

  @spec dial(t(), timeout :: non_neg_integer(), connect_headers :: headers()) :: dial()
  def dial(%__MODULE__{proxy: nil, endpoint: endpoint} = plan, timeout, _connect_headers) do
    {mint_scheme(endpoint), endpoint.host, endpoint.port,
     [protocols: [:http1], transport_opts: socket_opts(plan, timeout) ++ origin_tls_opts(plan)]}
  end

  def dial(%__MODULE__{proxy: %Proxy{} = proxy, endpoint: endpoint} = plan, timeout, headers) do
    proxy_leg =
      {proxy.scheme, proxy.host, proxy.port,
       [
         tunnel_timeout: timeout,
         transport_opts: socket_opts(plan, timeout) ++ proxy_tls_opts(proxy)
       ]}

    {mint_scheme(endpoint), endpoint.host, endpoint.port,
     [
       protocols: [:http1],
       transport_opts: socket_opts(plan, timeout) ++ origin_tls_opts(plan),
       proxy: proxy_leg,
       proxy_headers: auth_headers(proxy) ++ headers
     ]}
  end

  @spec upgrade_request(t()) :: Request.t()
  def upgrade_request(%__MODULE__{endpoint: endpoint}),
    do: %Request{path: endpoint.path, query: endpoint.query}

  @spec upgrade(t(), Request.t()) :: upgrade()
  def upgrade(%__MODULE__{} = plan, %Request{} = request) do
    headers = request.headers ++ subprotocol_headers(plan.subprotocols)
    {plan.endpoint.scheme, target(request), headers}
  end

  # Without a send timeout, a peer that stops reading blocks the client forever.
  # send_timeout_close turns the stall into a transport error instead.
  defp socket_opts(plan, timeout),
    do: [timeout: timeout, send_timeout: plan.send_timeout, send_timeout_close: true]

  defp origin_tls_opts(%__MODULE__{endpoint: %Endpoint{scheme: :wss}, tls_opts: tls_opts}),
    do: tls_opts

  defp origin_tls_opts(%__MODULE__{}), do: []

  defp proxy_tls_opts(%Proxy{scheme: :https, tls_opts: tls_opts}), do: tls_opts
  defp proxy_tls_opts(%Proxy{}), do: []

  defp auth_headers(%Proxy{auth: nil}), do: []

  defp auth_headers(%Proxy{auth: {username, password}}),
    do: [{"proxy-authorization", "Basic " <> Base.encode64(username <> ":" <> password)}]

  defp target(%Request{path: path, query: nil}), do: path
  defp target(%Request{path: path, query: query}), do: path <> "?" <> query

  defp subprotocol_headers([]), do: []

  defp subprotocol_headers(subprotocols),
    do: [{"sec-websocket-protocol", Enum.join(subprotocols, ", ")}]

  defp mint_scheme(%Endpoint{scheme: :wss}), do: :https
  defp mint_scheme(%Endpoint{scheme: :ws}), do: :http
end
