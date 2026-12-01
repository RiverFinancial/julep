# Changelog

## Unreleased

Initial release.

  * `Julep`, a behaviour for WebSocket clients that reconnect, with keepalive,
    idle recycling and stricter frame checks than `Mint.WebSocket`.
  * `Julep.Relay`, a ready-made client that relays frames to another process.
  * `Julep.Proxy`, for tunnelling through HTTP and HTTPS proxies, including one
    named in the environment.
  * `Julep.Telemetry`, events for connection attempts, disconnects and frames.

Since `0.1.0-rc.1`:

  * Added: `c:Julep.handle_upgrade/2`, an optional callback that receives the
    server's response to the upgrade as a `Julep.Response`, with the subprotocol
    it chose.
  * Added: `:subprotocol` in the metadata of the `[:julep, :connect, :stop]`
    telemetry event for a successful attempt.
  * Added: `:max_frame_size`, an option that drops the connection when the
    server sends a text or binary frame over a given size. There is no limit
    unless it is set.
  * Fixed: a URL that Mint cannot request no longer puts its query, which can
    carry a signature, in the disconnect reason.
  * Fixed: a server that answers the upgrade with a subprotocol the client did
    not request is refused, with `{:upgrade_error, :unrequested_subprotocol}`.
  * Fixed: a crash report no longer shows the frames of a `Julep.send/3` or
    `Julep.cast/2` when it fails.
  * Fixed: a frame that arrives just as `:idle_timeout` runs out no longer
    drops the connection with `:idle_timeout`.
