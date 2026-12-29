import SwiftUI
import UIKit

/// Sign in, create an account, or set a new password with a recovery code: the Mac's sign-in screen on a phone. The icon, a
/// title, the fields as one group, one button, and the other two ways in under it. The server comes first until there is
/// one, then folds to a line at the bottom; it opens again by itself when it cannot be reached.
struct SignInScreen: View {
    @Environment(Account.self) private var account
    @AppStorage("serverURL") private var server = ""
    @State private var mode = Mode.signIn
    @State private var address = ""
    @State private var editingServer = false
    @State private var username = ""
    @State private var code = ""
    @State private var password = ""
    @State private var working = false
    @State private var problem: String?
    @State private var failures = 0
    @FocusState private var focus: Field?
    private enum Field { case server, username, code, password }
    private enum Mode { case signIn, create, recover }

    private var asksServer: Bool { editingServer || server.isEmpty || account.unreachable }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    AppIcon().frame(width: 76, height: 76)
                    Text(title).font(.title.bold())
                    if let line = subtitle {
                        Text(line).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                fields
                if let problem {
                    Text(problem).font(.subheadline).foregroundStyle(.red).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                VStack(spacing: 20) {
                    Button { Task { await go() } } label: {
                        ZStack {                                  // the label keeps its place: the button does not change size
                            Text(title).fontWeight(.semibold).opacity(working ? 0 : 1)
                            if working { ProgressView() }
                        }
                        .frame(maxWidth: .infinity).frame(height: 32)
                    }
                    .compatGlassButton(prominent: true)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(!ready)
                    otherWays
                }
                if !asksServer {
                    Button { address = server; editingServer = true; focus = .server } label: {
                        Label(host, systemImage: "server.rack").lineLimit(1)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel("Server: \(host). Change")
                }
            }
            .padding(.horizontal, 24).padding(.top, 56).padding(.bottom, 24)
            .frame(maxWidth: 440)                                 // an iPad's full width is too wide for a form
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground))
        .disabled(working)
        .animation(.snappy(duration: 0.25), value: mode)
        .animation(.snappy(duration: 0.25), value: asksServer)
        .animation(.snappy(duration: 0.2), value: problem)
        .sensoryFeedback(.error, trigger: failures)
        .onAppear { address = server }
        .onChange(of: username) { problem = nil }
        .onChange(of: password) { problem = nil }
        .onChange(of: code) { problem = nil }
    }

    // MARK: parts

    private var fields: some View {
        VStack(spacing: 0) {
            if asksServer {
                TextField("Server address", text: $address)
                    .textContentType(.URL).keyboardType(.URL)
                    .field($focus, .server) { focus = .username }
                Divider().padding(.leading, 16)
            }
            TextField("Username", text: $username)
                .textContentType(.username)
                .field($focus, .username) { focus = mode == .recover ? .code : .password }
            if mode == .recover {
                Divider().padding(.leading, 16)
                TextField("Recovery code", text: $code)
                    .font(code.isEmpty ? .body : .body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .field($focus, .code) { focus = .password }
            }
            Divider().padding(.leading, 16)
            SecureField(mode == .recover ? "New password" : "Password", text: $password)
                .textContentType(mode == .signIn ? .password : .newPassword)
                .field($focus, .password, last: true) { if ready { Task { await go() } } }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private var otherWays: some View {
        if mode == .signIn {
            HStack {
                Button("Create Account") { go(to: .create) }
                Spacer()
                Button("Forgot Password?") { go(to: .recover) }
            }
            .font(.subheadline)
            .padding(.horizontal, 4)
        } else {
            Button("Back to Sign In") { go(to: .signIn) }.font(.subheadline)
        }
    }

    private var title: String {
        switch mode { case .signIn: "Sign In"; case .create: "Create Account"; case .recover: "Reset Password" }
    }

    private var subtitle: String? {
        switch mode {
        case .signIn: account.notice ?? (server.isEmpty ? "Use your own server, or a friend's." : nil)
        case .create: "Use a password of 8 or more characters."
        case .recover: "Enter one of the ten codes you saved, and a new password of 8 or more characters."
        }
    }

    private var host: String { URL(string: server)?.host() ?? server }

    // MARK: actions

    private var ready: Bool {
        !working && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
            && !(asksServer && address.trimmingCharacters(in: .whitespaces).isEmpty)
            && (mode != .recover || code.filter { $0.isLetter || $0.isNumber }.count >= 16)
    }

    private func go(to next: Mode) {
        mode = next
        problem = nil
        password = ""
        code = ""
    }

    private func go() async {
        focus = nil
        problem = nil
        working = true
        defer { working = false }
        if asksServer {
            server = API.address(address)                         // "music.example.com" becomes https://music.example.com
            address = server
            editingServer = false
        }
        let name = username.trimmingCharacters(in: .whitespaces)
        problem = mode == .recover ? await account.recover(name, code: code, newPassword: password)
                                   : await account.signIn(name, password, create: mode == .create)
        if problem != nil { failures += 1 }
    }
}

private extension View {
    /// One row of the group: its height, its keyboard, and where Return goes.
    func field<F: Hashable>(_ focus: FocusState<F?>.Binding, _ which: F, last: Bool = false, next: @escaping () -> Void) -> some View {
        self.autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused(focus, equals: which)
            .submitLabel(last ? .go : .next)
            .onSubmit(next)
            .padding(.horizontal, 16).frame(height: 52)
    }
}

/// The app's own icon, as the Home Screen shows it.
private struct AppIcon: View {
    var body: some View {
        Image(uiImage: UIImage(named: "AppIcon60x60") ?? UIImage())
            .resizable()
            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            .accessibilityHidden(true)
    }
}
