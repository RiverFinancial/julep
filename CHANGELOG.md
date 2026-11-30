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

  * Fixed: a URL that Mint cannot request no longer puts its query, which can
    carry a signature, in the disconnect reason.
  * Fixed: a crash report no longer shows the frames of a `Julep.send/3` or
    `Julep.cast/2` when it fails.
