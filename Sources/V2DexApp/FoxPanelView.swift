import SwiftUI
import V2DexCore

struct FoxPanelView: View {
    @EnvironmentObject var store: AppStore
    @State private var search = ""
    private let orange = Color(red: 1, green: 0.49, blue: 0.18)
    private var busy: Bool { store.tunnel.connected || store.tunnel.connecting }
    private var locations: [FoxLocation] {
        store.foxLocations.filter { location in
            search.isEmpty || location.name.localizedCaseInsensitiveContains(search) || location.code.localizedCaseInsensitiveContains(search)
        }.sorted { lhs, rhs in
            locationSortKey(lhs) < locationSortKey(rhs)
        }
    }

    private func locationSortKey(_ location: FoxLocation) -> (Int, Int, String, String) {
        // A cached ping must not rank a country above this scan's completed
        // results while that country is still waiting for its new measurement.
        if store.foxPendingPingCodes.contains(location.code) {
            return (1, 0, location.name, location.code)
        }
        if !(location.pingError ?? "").isEmpty {
            return (2, 0, location.name, location.code)
        }
        if let ping = location.pingMS, ping > 0 {
            return (0, ping, location.name, location.code)
        }
        return (1, 0, location.name, location.code)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Fox").font(.system(size: 27, weight: .bold, design: .rounded))
                    Text(store.foxAccountLine).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                if store.foxLoading { ProgressView().controlSize(.small) }
                Button { store.showingFoxSignIn = true } label: {
                    Image(systemName: store.foxAccountReady ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.plus")
                        .font(.system(size: 22)).foregroundStyle(orange)
                }.buttonStyle(.plain).help("Firefox account")
            }
            HStack(spacing: 8) {
                modeButton("Fastest", value: "fastest", icon: "bolt.fill")
                modeButton("Location", value: "location", icon: "globe")
            }.disabled(busy)
            Toggle("Full Tunnel", isOn: Binding(get: { store.fullSystemTunnelEnabled }, set: { store.setFullSystemTunnelEnabled($0) }))
                .toggleStyle(.switch).tint(orange).disabled(busy)
            if store.foxMode == "fastest" {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle.fill").font(.system(size: 36)).foregroundStyle(orange)
                    Text("Connect to the fastest location").font(.system(size: 18, weight: .semibold))
                    Text("Fox tests the tunnel delay and selects the best available location for this Mac.")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    .background(RoundedRectangle(cornerRadius: 18).fill(orange.opacity(0.08)))
            } else {
                HStack {
                    TextField("Search countries", text: $search).textFieldStyle(.plain)
                    Button { store.pingFox() } label: {
                        if store.foxPinging { ProgressView().controlSize(.small) }
                        else { Image(systemName: "waveform.path.ecg").foregroundStyle(orange) }
                    }.buttonStyle(.plain).help("Test real delay").disabled(store.foxPinging || !store.foxAccountReady)
                }.padding(12).background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
                if locations.isEmpty {
                    Text(store.foxLoading ? "Loading locations..." : "No locations yet. Refresh to try again.")
                        .foregroundStyle(.secondary).padding(.vertical, 12)
                    Button("Refresh locations") { store.refreshFox() }
                }
                LazyVStack(spacing: 8) {
                    ForEach(locations) { location in
                        Button { store.setFoxSelection(mode: "location", country: location.code) } label: {
                            HStack(spacing: 12) {
                                Text(location.flag).font(.system(size: 30))
                                Text(location.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                Spacer()
                                if store.foxPendingPingCodes.contains(location.code) {
                                    ProgressView().controlSize(.small)
                                } else if let error = location.pingError, !error.isEmpty {
                                    Text("Timeout").font(.system(size: 12)).foregroundStyle(.red.opacity(0.85))
                                } else if let ping = location.pingMS, ping > 0 {
                                    Text("\(ping) ms").font(.system(size: 12, weight: .medium)).foregroundStyle(.green)
                                } else {
                                    Text("—").foregroundStyle(.secondary)
                                }
                                Image(systemName: store.foxCountry == location.code ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(store.foxCountry == location.code ? orange : .white.opacity(0.15))
                            }.padding(.horizontal, 14).padding(.vertical, 12)
                                .background(RoundedRectangle(cornerRadius: 12).fill(store.foxCountry == location.code ? orange.opacity(0.12) : Color.white.opacity(0.04)))
                        }.buttonStyle(.plain).disabled(busy)
                    }
                }
            }
            if !store.foxAccountReady {
                Button("Sign in to Firefox") { store.showingFoxSignIn = true }
                    .buttonStyle(.borderedProminent).tint(orange)
            }
        }.foregroundStyle(.white)
    }
    private func modeButton(_ name: String, value: String, icon: String) -> some View {
        Button { store.setFoxSelection(mode: value) } label: {
            Label(name, systemImage: icon).font(.system(size: 14, weight: .bold))
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 12).fill(store.foxMode == value ? orange.opacity(0.25) : Color.white.opacity(0.04)))
        }.buttonStyle(.plain)
    }
}

struct FoxSignInView: View {
    @EnvironmentObject var store: AppStore
    @State private var password = ""
    @State private var code = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Firefox account").font(.title2.bold())
                Spacer()
                Button("Close") { store.showingFoxSignIn = false }
            }
            Text(FoxRuntime.accountEmail).textSelection(.enabled).foregroundStyle(.secondary)
            if let state = store.foxSignIn, state.step != "failed", state.step != "cancelled" {
                Text(state.message).fixedSize(horizontal: false, vertical: true)
                if let error = state.error, !error.isEmpty { Text(error).foregroundStyle(.red) }
                if let captcha = state.captcha,
                   let data = Data(base64Encoded: captcha.components(separatedBy: ",").last ?? ""),
                   let image = NSImage(data: data) { Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 120) }
                if state.step.hasPrefix("need_") {
                    if state.step != "need_email_link" { TextField("Verification code", text: $code).textFieldStyle(.roundedBorder) }
                    Button("Continue") { store.answerFoxSignIn(code); code = "" }
                        .buttonStyle(.borderedProminent).tint(.orange)
                } else { ProgressView().controlSize(.small) }
            } else {
                if let state = store.foxSignIn { Text(state.error ?? state.message).foregroundStyle(.red) }
                SecureField("Firefox password", text: $password).textFieldStyle(.roundedBorder)
                Button("Sign in") { let value = password; password = ""; store.signInFox(password: value) }
                    .buttonStyle(.borderedProminent).tint(.orange).disabled(password.isEmpty || store.foxSigningIn)
                Text("Tokens stay on this Mac. The password is used for sign-in and is not included in the app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(26).frame(width: 390).preferredColorScheme(.dark)
    }
}
