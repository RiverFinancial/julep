defmodule Julep.Proxy do
  @moduledoc """
  An HTTP proxy to tunnel `wss://` connections through.

  Pass one as the `:proxy` option to `Julep.start_link/2`. Julep asks the proxy to
  open a tunnel to the origin with an HTTP `CONNECT` request, then negotiates TLS
  with the origin inside it, so the proxy only relays bytes it cannot read.

  Julep does not read proxy settings from the environment. Resolve them the way
  your application already does, for example from `HTTPS_PROXY`, then build the
  proxy with `new/2` or construct the struct directly.

  The `auth` field holds plaintext credentials, so it is left out of inspect
  output.
  """

  @derive {Inspect, except: [:auth]}
  @enforce_keys [:scheme, :host, :port]
  defstruct [:scheme, :host, :port, auth: nil, tls_opts: []]

  @type t :: %__MODULE__{
          scheme: :http | :https,
          host: String.t(),
          port: :inet.port_number(),
          auth: {username :: String.t(), password :: String.t()} | nil,
          tls_opts: keyword()
        }

  @doc """
  Builds a proxy from a URL such as `"http://user:secret@proxy.internal:3128"`.

  Returns `:error` unless the URL has an `http` or `https` scheme and a host.
  Percent-encoded credentials are decoded, so `p%40ss` becomes `p@ss`.

  ## Options

    * `:tls_opts` - TLS options for the connection to an `https` proxy, merged
      over Mint's defaults, which verify the proxy against the system trust store.
      Ignored for an `http` proxy. Defaults to `[]`.
  """
  @spec new(String.t(), tls_opts: keyword()) :: {:ok, t()} | :error
  def new(url, opts \\ []) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port, userinfo: userinfo}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok,
         %__MODULE__{
           scheme: if(scheme == "https", do: :https, else: :http),
           host: host,
           port: port,
           auth: userinfo_to_auth(userinfo),
           tls_opts: Keyword.get(opts, :tls_opts, [])
         }}

      _uri ->
        :error
    end
  end

  # Split before decoding so an encoded colon in the password (%3A) is not
  # mistaken for the separator.
  defp userinfo_to_auth(nil), do: nil

  defp userinfo_to_auth(userinfo) do
    {username, password} =
      case String.split(userinfo, ":", parts: 2) do
        [username, password] -> {username, password}
        [username] -> {username, ""}
      end

    {URI.decode_www_form(username), URI.decode_www_form(password)}
  end
end
