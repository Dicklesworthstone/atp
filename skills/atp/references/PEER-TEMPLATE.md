# Peer profile template

Copy to `~/.config/atp/peers/<host>.md` after the first verified transfer to
a new machine. Reuse the saved command verbatim next time — no rediscovery.

```markdown
# Peer profile: <host> (<user>@<ip>)

Last verified: <date> — <size/what>, <transport>, committed, sha_ok,
<N> feedback rounds, <wall time>. Both ends atp <version>.

## Known-good send (quic — DEFAULT for this peer)

    atp send SRC <user>@<host>:DEST \
      --data-host <ip> --transport quic \
      --server-cert /absolute/remote/path/to/chain.pem \
      --server-key /absolute/remote/path/to/server.key \
      --ca ~/.config/atp/<host>-ca.pem --server-name <san-name>

Why each non-default flag:
- --data-host <ip>: "<host>" is an ssh-config alias only; atp uses the
  target host for BOTH ssh and the direct data connection, so the data
  plane needs the resolvable IP.
- --server-cert / --server-key: the SSH-started receiver reads these paths
  on the remote host. Its SSH user needs read access to the chain and key.
- --ca / --server-name: the sender reads this local CA certificate and
  verifies the remote leaf for <san-name>. Leaf expires <date>.

## Fallback (rq, if QUIC/UDP 443-style blocking appears)

    atp send SRC <user>@<host>:DEST --data-host <ip> --transport rq

SSH bootstrap provisions a per-transfer symbol key. Use this fallback only
on a link suitable for unencrypted payloads.

## Quirks

- <firewall notes, sidecar port+1 status, --max-bytes needs, MTU, etc.>
```
