defmodule Julep.Proxy do
  @moduledoc """
  HTTP and HTTPS proxies for tunnelling WebSocket connections.

  To connect through a proxy, build one with `new/2` and pass it as the
  `:proxy` option to `Julep.start_link/2`. Its credentials are left out of
  `inspect/1`.

  Julep never reads the environment itself. To respect `https_proxy`,
  `no_proxy` and the like, call `resolve!/2` and pass on the result:

      Julep.start_link(MyApp.Ticker, url: url, proxy: Julep.Proxy.resolve!(url))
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

  @type env :: %{optional(String.t()) => String.t()}
  @type resolution :: {:ok, t()} | :none | :error

  @doc """
  Builds a proxy from a URL such as `"http://user:secret@proxy.internal:3128"`.

  Returns `:error` unless the URL has an `http` or `https` scheme and a host.

  ## Options

    * `:tls_opts` - TLS options for the connection to an `https` proxy, merged
      over Mint's defaults. Ignored for an `http` proxy. Defaults to `[]`.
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

  defp userinfo_to_auth(nil), do: nil

  defp userinfo_to_auth(userinfo) do
    {username, password} =
      case String.split(userinfo, ":", parts: 2) do
        [username, password] -> {username, password}
        [username] -> {username, ""}
      end

    {URI.decode_www_form(username), URI.decode_www_form(password)}
  end

  # The variables, in order of preference, that specify the proxy to use for a
  # particular scheme.
  @proxy_env_vars %{
    "wss" => ~w(https_proxy http_proxy all_proxy),
    "ws" => ~w(http_proxy all_proxy)
  }

  @doc """
  Resolves the proxy for a `ws://` or `wss://` URL from the environment.

  Returns `{:ok, proxy}` when a proxy applies, `:none` when the URL should be
  reached directly, and `:error` when the variable that applies does not hold
  an `http` or `https` proxy URL, as for `new/2`.

  Follows the conventions of `curl` and most HTTP clients:

    * A `wss://` URL uses `https_proxy`, then `http_proxy`, then `all_proxy`. A
      `ws://` URL uses `http_proxy`, then `all_proxy`.
    * A lowercase variable wins over its uppercase form, and an empty value
      counts as unset.
    * `no_proxy` is a comma-separated list of hosts to reach directly, ignoring
      case. `*` matches every host. A name matches itself and its subdomains,
      with or without a leading `.` or `*.`. An IP address matches the same
      address however it is written, so `::1` matches `0:0:0:0:0:0:0:1`.
    * An address range, such as `10.0.0.0/8` or `fd00::/8`, matches a URL whose
      host is an address inside it. Names are never resolved to check them
      against a range.
    * A `no_proxy` entry with a port, such as `example.com:8443` or
      `[::1]:8443`, matches that port only.

  ## Options

    * `:env` - the environment to read, as a map of variable names to values.
      Defaults to `System.get_env/0`.
    * `:tls_opts` - TLS options for the resolved proxy, as for `new/2`.
  """
  @spec resolve(String.t(), env: env(), tls_opts: keyword()) :: resolution()
  def resolve(url, opts \\ []) when is_binary(url) do
    opts = Keyword.validate!(opts, [:env, tls_opts: []])
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    uri = URI.parse(url)

    cond do
      bypass?(uri, env) -> :none
      proxy_url = proxy_url(uri.scheme, env) -> new(proxy_url, tls_opts: opts[:tls_opts])
      true -> :none
    end
  end

  @doc """
  Resolves the proxy for a URL from the environment, as `resolve/2` does.

  Returns the proxy, or `nil` when the URL should be reached directly. Raises
  where `resolve/2` returns `:error`.

  Takes the options of `resolve/2`.
  """
  @spec resolve!(String.t(), env: env(), tls_opts: keyword()) :: t() | nil
  def resolve!(url, opts \\ []) when is_binary(url) do
    case resolve(url, opts) do
      {:ok, proxy} -> proxy
      :none -> nil
    end
  end

  defp proxy_url(scheme, env),
    do: Enum.find_value(Map.get(@proxy_env_vars, scheme, []), &read(env, &1))

  defp read(env, name),
    do: blank_to_nil(env[name]) || blank_to_nil(env[String.upcase(name)])

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp bypass?(uri, env) do
    case read(env, "no_proxy") do
      nil -> false
      list -> list |> String.split(",") |> Enum.any?(&bypass_entry_matches?(uri, &1))
    end
  end

  defp bypass_entry_matches?(uri, entry) do
    case entry |> String.trim() |> String.downcase() do
      "" ->
        false

      "*" ->
        true

      entry ->
        {host, port} = parse_bypass_entry(entry)

        host_matches?(String.downcase(uri.host || ""), host) and
          port in [nil, to_string(uri.port)]
    end
  end

  # A bare IPv6 address has colons of its own, so we have to be careful.
  defp parse_bypass_entry("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [host, ":" <> port] -> {host, port}
      [host, ""] -> {host, nil}
      _malformed -> {rest, nil}
    end
  end

  defp parse_bypass_entry(entry) do
    case String.split(entry, ":") do
      [host, port] -> {host, port}
      _no_port -> {entry, nil}
    end
  end

  # Addresses are compared by value, since one address has many spellings, and
  # a lone address is a range of one.
  defp host_matches?(host, entry) do
    case {address(host), range(entry)} do
      {nil, nil} ->
        domain = domain(entry)
        domain != "" and (host == domain or String.ends_with?(host, "." <> domain))

      {address, {network, bits}} when is_binary(address) ->
        address_in_range?(address, network, bits)

      _name_and_address ->
        false
    end
  end

  defp address(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, {a, b, c, d}} -> <<a, b, c, d>>
      {:ok, address} -> for group <- Tuple.to_list(address), into: <<>>, do: <<group::16>>
      {:error, :einval} -> nil
    end
  end

  defp domain("*." <> domain), do: domain
  defp domain("." <> domain), do: domain
  defp domain(domain), do: domain

  defp range(entry) do
    {address, prefix} =
      case String.split(entry, "/", parts: 2) do
        [address, prefix] -> {address, prefix}
        [address] -> {address, nil}
      end

    with network when is_binary(network) <- address(address),
         {:ok, bits} <- parse_prefix_length(prefix, bit_size(network)) do
      {network, bits}
    else
      _invalid -> nil
    end
  end

  defp parse_prefix_length(nil, size), do: {:ok, size}

  defp parse_prefix_length(prefix, size) do
    case Integer.parse(prefix) do
      {bits, ""} when bits in 0..size//1 -> {:ok, bits}
      _invalid -> :error
    end
  end

  defp address_in_range?(address, network, bits) when bit_size(address) == bit_size(network) do
    host_bits = bit_size(network) - bits

    Bitwise.bsr(:binary.decode_unsigned(address), host_bits) ==
      Bitwise.bsr(:binary.decode_unsigned(network), host_bits)
  end

  defp address_in_range?(_address, _network, _bits), do: false
end
