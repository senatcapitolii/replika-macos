import SwiftUI

struct ProxyPanel: View {
    @ObservedObject var store: RewriteStore
    @State private var draft: ProxyProfile?
    @State private var credential = ""
    @State private var clearCredential = false
    @State private var failed = false

    private func t(_ key: TextKey) -> String { store.language.text(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker(t(.proxy), selection: Binding(
                    get: { store.proxySettings.activeID },
                    set: { id in
                        store.selectProxy(id)
                        load(store.proxySettings.profiles.first { $0.id == id })
                    }
                )) {
                    Text(t(.proxyOff)).tag(nil as UUID?)
                    ForEach(store.proxySettings.profiles) { profile in
                        Text(profile.title).tag(Optional(profile.id))
                    }
                    if let id = store.proxySettings.activeID,
                       !store.proxySettings.profiles.contains(where: { $0.id == id }) {
                        Text(t(.proxyError)).tag(Optional(id))
                    }
                }
                .pickerStyle(.menu)
                Button(t(.new)) { load(ProxyProfile()) }
            }
            if let draft = Binding($draft) {
                ScrollView {
                    fields(draft)
                }
                .scrollBounceBehavior(.basedOnSize)
                HStack {
                    if store.proxySettings.profiles.contains(where: { $0.id == draft.wrappedValue.id }) {
                        Button(t(.remove), role: .destructive) { remove(draft.wrappedValue) }
                    }
                    if failed {
                        Text(t(.proxyError))
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Button(t(.save)) { save(draft.wrappedValue) }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                Spacer()
            }
        }
        .disabled(store.isProcessing)
        .onAppear { load(try? store.proxySettings.activeProfile()) }
    }

    private func fields(_ draft: Binding<ProxyProfile>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(t(.proxyProtocol), selection: draft.transport) {
                ForEach(ProxyProfile.Transport.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }
            TextField(t(.proxyAddress), text: draft.address, prompt: Text("proxy.example.com:8080"))
            TextField(t(.proxyUser), text: draft.username)
            HStack {
                SecureField(t(.proxyKey), text: $credential,
                            prompt: draft.wrappedValue.hasCredential && !clearCredential ? Text("••••••••") : nil)
                if draft.wrappedValue.hasCredential, !clearCredential {
                    Button(t(.remove), systemImage: "xmark.circle") {
                        credential = ""
                        clearCredential = true
                    }
                    .labelStyle(.iconOnly)
                    .help(t(.proxyKey))
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private func load(_ profile: ProxyProfile?) {
        draft = profile
        credential = ""
        clearCredential = false
        failed = false
    }

    private func save(_ profile: ProxyProfile) {
        do {
            try store.saveProxy(profile, credential: credential, clearCredential: clearCredential)
            load(try store.proxySettings.activeProfile())
        } catch {
            failed = true
        }
    }

    private func remove(_ profile: ProxyProfile) {
        do {
            try store.removeProxy(profile)
            load(nil)
        } catch {
            failed = true
        }
    }
}
