# V2Dex Windows 0.4.0

Native WPF desktop client for Windows 10/11 x64. The portable distribution includes
its .NET runtime, Xray v26.3.27, and the official unmodified Fox core v1.0.5.

## Features

- Import SOCKS5 (`socks://` / `socks5://`), HTTP, HTTPS and VLESS links, including
  authenticated proxies and V2Box-style base64 SOCKS credentials.
- Fox uses its own local engine, Firefox account session and country selection.
  It has no dependency on PTM, the Karoos VPS or Cloudflare Workers.
- Fox Fastest and Location modes; country flags and progressive best-first delay
  measurements. The bottom ping button probes only the connected tunnel.
- Router SOCKS: toggle Router, choose 43080 or 10808 under Connection, then connect.
  The router address can be detected from the active gateway or entered manually.
  Selection is saved. Xray bridges the router's SOCKS5 to local HTTP for Windows.
- Restore prior per-user proxy settings on disconnect and normal shutdown;
  recover V2Dex's stale proxy settings on next launch after a crash.
- Imported credentials are saved with Windows DPAPI for the current Windows user.
  Fox tokens stay in that user's LocalAppData. No account password is bundled.

## Connection model

`Windows system proxy -> local Xray -> selected imported proxy / router / Fox`

Local HTTP: `127.0.0.1:2081`; local SOCKS5: `127.0.0.1:2082`.
Fox internal SOCKS5: `127.0.0.1:19420`; authenticated local API: `127.0.0.1:19421`.
These listeners are loopback-only. Router 43080/10808 is the **upstream router
port**, not a new public listener on the Windows PC. The router must already
provide a working SOCKS5 service on that port.

This build uses Windows user-space system proxy settings. Apps that ignore those
settings can be configured explicitly with the local HTTP/SOCKS addresses above.
It does not include packet-level Full Tunnel/Wintun, UDP proxying or per-app VPN.
Machine-wide WinHTTP settings and administrator credentials are not changed.

## Run and build

Run `App/V2Dex.exe` in the distribution, or use `Start-V2Dex.cmd` at its root.
No SDK or administrator access is needed for normal use.

To rebuild from the distribution source, install the official .NET 8 SDK:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Source\windows\build-windows-app.ps1
```

Output: `Source/windows/artifacts/V2Dex-win-x64`. Keep both engine executables and
`flags` next to `V2Dex.exe`. The existing bridge/runtime files are retained for
compatibility with the older React Native backend; the WPF app uses `LocalEngine`
and `WindowsProxy` for connection management, not the legacy WinHTTP backend.

## Validation boundary

The WPF executable is cross-compiled on macOS. Source tests exercise URI parsing,
credentials, TLS configuration, VLESS settings and router preferences. Generated
configs are checked with the matching Xray core. WinINET changes, DPAPI, the WPF
window and real Windows Fox login require a Windows runtime acceptance test.
Run `Tools/Verify-Windows.ps1` on the target Windows computer before deployment.

Settings: `%LOCALAPPDATA%\V2Dex`. Files from this directory are private; do not
include them when sharing the application folder. Third-party licenses and Fox
corresponding source are included in the distribution.
