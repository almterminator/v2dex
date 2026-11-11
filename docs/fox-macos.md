# Fox in the native macOS app

Build target: `Sources/V2DexApp`, bundle `com.alireza.v2dex`, macOS 14+, Apple Silicon.
The React Native / Android / Windows targets are unchanged by this macOS release.

Fox runs directly on the Mac. It does not contact PTM, 87.107.160.21, a Karoos
Worker, or the VPS Fox service. Each installation has its own account session.
The initial account label is `lllkarooslll@gmail.com`. Sign in from the Fox account
button when tokens are absent or revoked. Email confirmation, TOTP and CAPTCHA
are presented to the user when Mozilla requires them.

Access/refresh tokens are stored under `~/Library/Application Support/V2Dex/Fox`
(directory 0700, files 0600). This folder is PRIVATE and must never be shipped
with the project or app. The Firefox password is used during sign-in, cleared
from the form, removed from the upstream credential cache after success, and is
not compiled into the app. The local control API requires a random local token.
Its dashboard password is random, hashed with bcrypt, and not retained.

Modes:
- Fastest: engine tests real CONNECT delay through the account's tunnel and picks
  its fastest reachable location. The recommended endpoint may win.
- Location: country name, emoji flag and measured delay; failed probes show Timeout.
- Full Tunnel: the same toggle as Configs. Uses Xray -> local Fox SOCKS, with
  sing-box TUN. The Fox process and Xray bypass TUN to prevent recursive routing.
  The current Fox upstream, local bootstrap transport endpoint, and Mozilla
  control-plane IPs are resolved before TUN
  starts and get exact /32 and /128 kernel route exclusions. Process matching
  alone was insufficient in the live macOS test. These addresses are refreshed
  on each connect; reconnect after a network change to refresh them.
  DNS is DoH over the tunnel; QUIC on UDP/443 is rejected so browsers use TCP.
  Fox upstream itself carries TCP/web ports; this does not add UDP support.
- Normal: local Xray HTTP/SOCKS and the existing system-proxy mode.

Configuration imports and saved subscriptions keep their existing runtime path.
Fox settings and tokens are separate. Disconnect before switching source/mode.
The child Fox engine starts off, stops with its parent app, and refreshes OAuth
and ProxyPass tokens using the upstream engine's account lifecycle.

## One-time Full Tunnel authorization

`native/privileged-helper/tunnel_daemon.py` is installed as a root-owned
LaunchDaemon using `scripts/install_macos_tunnel_helper.py`. macOS requests an
administrator approval once during installation. The daemon accepts start and
stop only from the signed-in user's private local socket and reconstructs a
restricted sing-box TUN configuration. It does not store an administrator
password or accept arbitrary commands. The app's existing AppleScript prompt
remains a fallback for installations where the helper has never been installed.
After installation, a missing helper socket is reported as an error rather than
requesting another password. The helper's copy of sing-box must be refreshed
when upgrading that binary.

## Build

`zsh scripts/build_fox_macos.sh`

Place verified `xray`, `sing-box`, and `firefox-vpn-core` binaries in `.local/bin`.
Current Fox binary is the unmodified official macOS v1.0.5 release:
https://github.com/armanlife/firefox-vpn-client/releases/tag/v1.0.5

Verified release archive SHA256:
`1cc7ce4a10c1f1a69b6a454fb738b95a29cccded40a041cf8b1305d68b165266`

The build expects a local source checkout in `vendor/firefox-vpn-client`, tag v1.0.5,
commit `e21e4d70846a3aeec9e19f2e349e9bcd77f31b3c`, GPL-3.0.
Full source and license: https://github.com/armanlife/firefox-vpn-client
No upstream source modifications are needed for this integration.

The build script uses swiftc directly because the local Swift Package Manager
currently aborts with an incompatible BuildServerProtocol framework symbol.
Output is `.build-artifacts/fox-macos/V2Dex.app`. Local builds are ad-hoc signed,
not notarized distribution releases.


## Preparing a clean source checkout

The private runtime binaries and the external Firefox core source are not present
in this Git checkout. Populate `.local/bin` with verified binaries before invoking
the build script, and prepare the source/license directory it reads:

```sh
mkdir -p vendor
git clone --branch v1.0.5 https://github.com/armanlife/firefox-vpn-client.git vendor/firefox-vpn-client
git -C vendor/firefox-vpn-client checkout e21e4d70846a3aeec9e19f2e349e9bcd77f31b3c
```

The initial binary notes above describe the original v1.0.5 integration. The later
v1.0.8 macOS OAuth repair and its build instructions are documented in
[`../patches/README-fox-macos-auth.md`](../patches/README-fox-macos-auth.md). Android
uses the separately documented v1.0.5 API repair in the adjacent patch notes.
Local Fox sessions, OAuth tokens and personalized bootstrap configurations must
never be included in the project or a distributable app bundle.
