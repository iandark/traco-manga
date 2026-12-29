import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @AppStorage(Preferences.themeKey) private var theme = Theme.system
    @State private var isOther = false
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var failure: String?
    @State private var isApplying = false

    var body: some View {
        Form {
            Picker("Theme", selection: $theme) { ForEach(Theme.allCases, id: \.self) { Text($0.name) } }
            Section("Server") {
                Picker("Library from", selection: $isOther) {
                    Text("This Mac").tag(false)
                    Text("Another Suwayomi server").tag(true)
                }
                .pickerStyle(.radioGroup)
                if isOther {
                    TextField("Address", text: $url, prompt: Text(verbatim: "https://"))
                    TextField("User", text: $user)
                    SecureField("Password", text: $password)
                }
                FailureText(failure: failure)
                if isOther || model.server.address != nil {
                    Button("Use this server", action: apply).disabled(isApplying || !isChanged)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .onAppear(perform: show)
    }

    private var isChanged: Bool {
        guard isOther else { return model.server.address != nil }
        return url != model.server.address?.url || user != model.server.address?.user || password != saved
    }
    @State private var saved = ""

    private func show() {
        let address = model.server.address
        (isOther, url, user) = (address != nil, address?.url ?? "", address?.user ?? "")
        do { saved = try address?.password() ?? "" } catch { failure = error.localizedDescription }
        password = saved
    }

    /// Only when asked: changing it stops the server and leaves what is being read there.
    private func apply() {
        failure = nil
        do {
            let old = model.server.address
            let address = isOther ? try ServerAddress(typed: url, user: user) : nil
            try address?.setPassword(password)
            if let old, old != address { old.deletePassword() }
            isApplying = true
            Task {
                await model.use(address)
                isApplying = false
                show()
            }
        } catch { failure = error.localizedDescription }
    }
}
