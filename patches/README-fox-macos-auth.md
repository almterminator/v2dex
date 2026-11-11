# V2Dex and VPS Fox authentication fix

Base: `armanlife/firefox-vpn-client` tag `v1.0.8`.

`fox-core-1.0.8-macos-auth.patch` fixes the short challenge deadline and routes Firefox Accounts OAuth requests through system curl on macOS and Linux. The Go HTTP transport still handles sign-in and its existing challenge flow. The terminal account-add command no longer stores a plaintext password; OAuth tokens stay in the existing Fox account store.

Apply the patch at the upstream repository root with `git apply fox-core-1.0.8-macos-auth.patch`, then build `./cmd/firefox-vpn-core` from its `core` directory. Set `github.com/armanlife/firefox-vpn-client/core/internal/version.Current=1.0.8` using `-ldflags`. The VPS build is Linux amd64. The installed V2Dex app has a universal (arm64 and x86_64) build and was re-signed ad hoc after replacing its bundled core.

Verification on 2026-11-06: `go test ./internal/fxa ./cmd/firefox-vpn-core`; dummy live FxA OAuth request reached the origin with HTTP 401 instead of Fastly HTTP 406; the newly added account connected through V2Dex Fox and a proxied HTTP request returned 204.

VPS deployment on 2026-11-06: `/opt/karoos-fox/current` points to `releases/1.0.8-v2dex-auth`. The old `1.0.5` release and a private data backup remain on the server. The Fox status changed from `renewal_failed` to accepting, TDfox returned HTTP 204 through the proxy, and PTM and country services stayed active.
