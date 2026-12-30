import SwiftUI

/// Add or edit a relay. Lets the app be used standalone, without desktop RelayPulse.
struct ServerEditView: View {
    enum Mode: Equatable {
        case add
        case edit(Server)
    }

    @EnvironmentObject var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss

    let mode: Mode

    @State private var name = ""
    @State private var host = ""
    @State private var port = "0"
    @State private var scheme = "https"
    @State private var token = ""
    @State private var sshUser = "root"
    @State private var sshPort = "22"
    @State private var sshPassword = ""
    @State private var showTokenPlain = false
    @State private var error: String?
    @State private var showDelete = false

    private var originalName: String? {
        if case .edit(let s) = mode { return s.name }
        return nil
    }

    var body: some View {
        NavStack {
            Form {
                Section {
                    LabeledField("Name", text: $name, placeholder: "server-01")
                    LabeledField("Host / IP", text: $host, placeholder: "203.0.113.10")
                        .keyboardType(.URL)
                    HStack {
                        Text("Agent port").foregroundStyle(.secondary)
                        Spacer()
                        TextField("0", text: $port)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Picker("Scheme", selection: $scheme) {
                        Text("HTTPS").tag("https")
                        Text("HTTP").tag("http")
                    }
                } header: {
                    Text("Server")
                } footer: {
                    Text("Agent port 0: no agent needed — the server is read over SSH, and nothing is installed on it. If you installed the RelayPulse agent from the desktop app, enter its port (usually 19191).")
                }

                Section {
                    HStack {
                        if showTokenPlain {
                            TextField("Agent token", text: $token)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                        } else {
                            SecureField("Agent token", text: $token)
                        }
                        Button { showTokenPlain.toggle() } label: {
                            Image(systemName: showTokenPlain ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                    }
                } header: {
                    Text("Agent token")
                } footer: {
                    Text("The AGENT_TOKEN of the metrics agent running on the server. Leave empty if the agent requires no token.")
                }

                Section {
                    LabeledField("SSH user", text: $sshUser, placeholder: "root")
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    HStack {
                        Text("SSH port").foregroundStyle(.secondary)
                        Spacer()
                        TextField("22", text: $sshPort)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    SecureField("Password (optional)", text: $sshPassword)
                        .textContentType(.password)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                } header: {
                    Text("SSH")
                } footer: {
                    Text("Log in with the phone's SSH key (Tools › SSH key) or with this server's password, e.g. the root password from your VPS provider. The key is tried first. The password stays in this phone's Keychain.")
                }

                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }

                if case .edit = mode {
                    Section {
                        Button(role: .destructive) { showDelete = true } label: {
                            Label("Delete this server", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(isEdit ? "Edit server" : "Add server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .confirmationDialog("Delete \(name)?", isPresented: $showDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let n = originalName { fleet.removeServer(named: n) }
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
            .onAppear(perform: load)
        }
    }

    private var isEdit: Bool { if case .edit = mode { return true }; return false }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty &&
        !host.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func load() {
        guard case .edit(let s) = mode else { return }
        name = s.name; host = s.host; port = "\(s.agentPort)"
        scheme = s.agentScheme.isEmpty ? "https" : s.agentScheme
        token = s.agentToken
        sshUser = s.sshUser; sshPort = "\(s.sshPort)"
        sshPassword = SSHKeyStore.password(for: s.name)
    }

    private func save() {
        var s = Server(
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            agentPort: Int(port) ?? 0,
            agentScheme: scheme,
            agentToken: token.trimmingCharacters(in: .whitespaces),
            sshUser: sshUser.trimmingCharacters(in: .whitespaces).isEmpty ? "root" : sshUser.trimmingCharacters(in: .whitespaces),
            sshPort: Int(sshPort) ?? 22
        )
        // What this form does not show stays as it was. It used to be dropped,
        // and an edited relay 2..16 of a box then showed the first relay's numbers.
        if case .edit(let old) = mode {
            s.instance = old.instance; s.fingerprint = old.fingerprint; s.note = old.note
        }
        switch mode {
        case .add:
            guard fleet.addServer(s) else {
                error = "A server with that name already exists."
                return
            }
        case .edit:
            guard fleet.updateServer(s, originalName: originalName ?? s.name) else {
                error = "A server with that name already exists."
                return
            }
        }
        SSHKeyStore.setPassword(sshPassword, for: s.name)
        dismiss()
    }
}

private struct LabeledField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    init(_ label: String, text: Binding<String>, placeholder: String = "") {
        self.label = label; self._text = text; self.placeholder = placeholder
    }
    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            TextField(placeholder, text: $text).multilineTextAlignment(.trailing)
        }
    }
}
