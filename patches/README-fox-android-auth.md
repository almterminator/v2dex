# Android Fox OAuth update

V2Dex Android 1.1.7 embeds the upstream Firefox VPN core 1.0.5 API. Its
`mobile.Mobile.startTun(int)` JNI method differs from upstream core 1.0.8.
This patch applies the OAuth transport repair to 1.0.5 so the installed
Android shell, Full Tunnel, profiles, and widget remain intact.

Source: `https://github.com/armanlife/firefox-vpn-client`, tag `v1.0.5`.
Apply [`fox-core-1.0.5-android-oauth.patch`](fox-core-1.0.5-android-oauth.patch)
to a clean checkout of that tag. Build `./mobile` using Go 1.27.3, gomobile,
Android SDK, and Android NDK 27:

```sh
GOPROXY=direct gomobile bind -target=android/arm,android/arm64 \
  -androidapi 24 -trimpath -ldflags '-s -w' -o core.aar ./mobile
```

The patch uses a browser HTTP/2 and TLS profile only for Firefox Accounts
OAuth requests on the direct transport. Explicit API relay and test
transports retain their behavior. A short caller timeout no longer cancels
Fastly's longer challenge deadline. No login credentials are embedded in
the source or APK.

The APK staging script is [`../scripts/package-android-fox-core.py`](../scripts/package-android-fox-core.py).
It accepts the verified installed 1.1.7 APK and the built AAR, replaces
only the two `libgojni.so` files, changes the version to 1.1.8, and checks
all other payloads byte for byte. Zipalign and sign the staged APK with
`android/app/debug.keystore`, the same certificate as 1.1.7, before an
in-place `adb install -r`.

Verification: upstream FxA unit tests passed; a live invalid OAuth refresh
returned Firefox Accounts HTTP 400 over HTTP/2 instead of Fastly HTTP 406;
the generated `mobile.Mobile` methods and exported JNI symbols match the
installed library. The signed APK has v2/v3 signatures and was installed
in place on the SM-A066E phone.
