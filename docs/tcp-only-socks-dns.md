# Per-profile DNS for TCP-only SOCKS relays

Android Xray profiles can explicitly request DNS over HTTPS with `dns=doh` in
the SOCKS URI query, before the fragment:

```text
socks://USERNAME:PASSWORD@203.0.113.10:1080?dns=doh#TCP-only
```

Use a numeric proxy endpoint. The selected proxy must support TCP CONNECT to
the DoH server. This option intercepts TCP/UDP port 53 in Xray and resolves
address queries with certificate-verified `https://1.1.1.1/dns-query` through
the same SOCKS outbound. Its DNS timeout is 15 seconds to tolerate slow relay
handshakes. It does not add arbitrary UDP support to a TCP-only relay.

The option is checked only for a SOCKS profile. Existing profiles, SOCKS links
without this query option, and every other protocol retain the original Xray
configuration. No server IP, user credentials, or India-specific endpoint is
compiled into the application. The native Android importer already retains
the complete URI in `rawUri`, so no importer or VPN-service change is needed.

Validation:

```sh
npm run typecheck
npm run test:xray-dns
```

The regression compares 58 existing profile variants against the original
builder at commit `0d4189c2332019567dd94f122ceba0f3ba60e755`, including TLS,
Reality, TCP, WebSocket, gRPC, authenticated SOCKS and an option-looking
fragment. It also checks that the explicit opt-in retains the selected proxy
and rejects a hostname endpoint that could introduce a DNS bootstrap loop.

## Android 1.0.7–1.0.9 hotfix packaging

On the repair machine Gradle dependency downloads failed with TLS handshake
errors. The delivered APK therefore uses the verified installed 1.0.6 APK as
its native base and the source-built Metro/Hermes 96 bundle. Version 1.0.7/code
8 repairs per-profile DNS. Making the card-body background transparent in
1.0.8/code 9 did not remove the rectangle on the owner's Android phone.
Version 1.0.9/code 10 renders Android cards as one rounded dark View without
the separate gradient/inner surface or elevation shadow; desktop rendering
is unchanged. `scripts/package-android-dns-hotfix.py` checks the expected base
version and verifies that every other ZIP payload is retained byte for byte.
The output is then aligned for 16 KiB pages and signed with the same certificate.

This is a frontend hotfix package, not a successful full Gradle rebuild.
Original native DEX, Xray, tun2socks libraries, permissions and resources are
preserved. The native BuildConfig constants consequently remain from the
base; app package version metadata is read from the updated manifest. The
source Gradle version is also advanced for a future full build.

Build steps after `npm ci`, with `BASE_APK` pointing to the verified installed
APK and the original release signing configuration available:

```sh
mkdir -p .build-logs/dns-repair
node node_modules/react-native/cli.js bundle --platform android --dev false \
  --entry-file index.js --max-workers 2 \
  --bundle-output .build-logs/dns-repair/index.android.bundle \
  --assets-dest .build-logs/dns-repair/assets
node_modules/react-native/sdks/hermesc/osx-bin/hermesc -emit-binary -O \
  -out .build-logs/dns-repair/index.android.hbc \
  .build-logs/dns-repair/index.android.bundle
python3 scripts/package-android-dns-hotfix.py --base "$BASE_APK" \
  --bundle .build-logs/dns-repair/index.android.hbc \
  --output .build-logs/dns-repair/unsigned.apk \
  --audit .build-logs/dns-repair/package-audit.json \
  --version-name 1.0.9 --version-code 10
```

Before installation, verify the final signed APK's certificate against the
installed app and compare all payload entries, allowing only the bundle,
manifest version and APK signature records to change.

Android 1.0.7 acceptance on the owner's phone passed with the `india-DNS`
profile: a normal Android DNS lookup plus HTTP request returned HTTP 200 and
Chrome's fresh HTTPS trace returned country IN. Chrome was restored to its
original automatic DNS mode and Android Private DNS to off. Server services
and the existing saved proxy profiles were preserved.

Version 1.0.9 was installed as an in-place update on the owner's SM-A066E.
Inspection of the phone screenshot confirmed that the inset gray rectangles
inside both the tunnel-state and saved-config cards are gone. The final
signed APK retains the same 598 native/resource payload entries as the base;
only the manifest version, Hermes bundle and signature records differ.
