import SwiftUI
import PRMonitorCore
import ServiceManagement

// Explicit wrapper type avoids the SDK's same-named State macro.
private typealias ViewState<Value> = SwiftUI.State<Value>

extension Signal {
    var color: Color {
        switch self {
        case .failure: return .red
        case .success: return .green
        case .waiting, .running: return .yellow
        case .unknown: return .orange
        case .idle: return .secondary
        }
    }
    var symbol: String {
        switch self {
        case .failure: return "xmark.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .waiting: return "clock.fill"
        case .running: return "arrow.trianglehead.2.clockwise.rotate.90"
        case .unknown: return "questionmark.circle"
        case .idle: return "minus.circle"
        }
    }
}

struct StatusGlyph: View {
    var signal: Signal
    var body: some View {
        if signal == .running {
            ProgressView().controlSize(.small).frame(width: 16, height: 16)
                .accessibilityLabel("In progress")
        } else {
            Image(systemName: signal.symbol).foregroundStyle(signal.color).frame(width: 16)
                .accessibilityLabel(signal.rawValue)
        }
    }
}

struct MonitorView: View {
    @ObservedObject var store: MonitorStore
    var maximumHeight: CGFloat = 820
    @AppStorage("monitorListFilter") private var filter = MonitorListFilter.all
    var body: some View {
        let list = MonitorList(prs: store.prs, runs: store.runs, filter: filter)
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("PRMonitor").font(.headline)
                    Text(store.login.isEmpty ? "Your pull request monitor" : "@\(store.login)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if store.isRefreshing { ProgressView().controlSize(.small) }
                Button { store.refreshNow() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(!store.canRefresh).help("Refresh now")
                Button { store.openSettings?() } label: { Image(systemName: "gearshape") }.help("Settings")
            }.padding(16)
            Divider()
            HStack {
                if store.paused { Image(systemName: "pause.circle").foregroundStyle(.secondary) }
                Text(store.statusText).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).padding(.vertical, 10)
            if let retry = store.retryNotBefore, retry > Date() {
                HStack {
                    Label("Next GitHub check", systemImage: "clock")
                    Text(retry, style: .time)
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 10)
            }
            Picker("Show", selection: $filter) {
                ForEach(MonitorListFilter.allCases) { choice in
                    Text("\(choice.title) (\(list.counts[choice]))").tag(choice)
                }
            }.pickerStyle(.segmented).controlSize(.small).labelsHidden()
                .accessibilityLabel("Pull request filter")
                .accessibilityIdentifier("monitor-list-filter")
                .help("Counts cover PRs only. Filters change the list, not the overall menu bar status.")
                .padding(.horizontal, 16).padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if store.needsSetup {
                        ContentUnavailableView {
                            Label("Connect GitHub", systemImage: "key")
                        } description: {
                            Text("Sign in with your browser or add a token in Settings.")
                        } actions: {
                            Button("Open Settings") { store.openSettings?() }
                        }
                    }
                    ForEach(store.errors, id: \.self) { error in
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    ForEach(list.prs) { row in
                        PRCard(row: row)
                    }
                    if !list.otherRuns.isEmpty {
                        Text("SPACELIFT · FOLLOW-THROUGH").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Linked stacks still needing attention, including after merge.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(list.otherRuns) { run in RunRow(run: run) }
                    }
                    if !store.needsSetup && list.isEmpty && store.errors.isEmpty && !store.isRefreshing {
                        if store.prs.isEmpty && store.runs.isEmpty {
                            ContentUnavailableView("All clear", systemImage: "checkmark.seal",
                                description: Text("No open pull requests or linked Spacelift runs need your attention."))
                        } else if filter == .healthy {
                            ContentUnavailableView("No healthy items yet", systemImage: "line.3.horizontal.decrease.circle",
                                description: Text("Items still waiting for review, checks or Spacelift appear under Needs attention."))
                        } else {
                            ContentUnavailableView("Nothing needs attention", systemImage: "checkmark.seal",
                                description: Text("All monitored items are healthy."))
                        }
                    }
                }.padding(16).padding(.top, -6)
            }.frame(maxHeight: .infinity)
            Divider()
            HStack {
                Button(store.paused ? "Resume checks" : "Pause checks") { store.togglePause() }
                Spacer()
                if let date = store.lastUpdated {
                    Text(date, style: .time).font(.caption).foregroundStyle(.secondary).help("Last GitHub refresh")
                }
                Button("About") { store.openAbout?() }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }.font(.caption).padding(12)
        }.frame(width: 460, height: maximumHeight)
    }
}

struct PRCard: View {
    let row: MonitorList.Row
    @ViewState private var expanded = false
    var body: some View {
        let signal = row.signal
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 7) {
                Text("\(row.pr.repository) #\(row.pr.number)").font(.caption).foregroundStyle(.secondary)
                if row.pr.checks.isEmpty { Text("No checks reported").font(.caption).foregroundStyle(.secondary) }
                ForEach(row.pr.checks) { check in
                    HStack(alignment: .top, spacing: 8) {
                        StatusGlyph(signal: check.signal)
                        VStack(alignment: .leading, spacing: 2) {
                            if let url = check.url { Link(check.name, destination: url) }
                            else { Text(check.name) }
                            if !check.detail.isEmpty { Text(check.detail).foregroundStyle(.secondary) }
                        }.font(.caption)
                        Spacer(minLength: 0)
                    }
                }
                ForEach(row.runs) { run in RunRow(run: run) }
                if !row.pr.approvals.isEmpty {
                    HStack {
                        Spacer(minLength: 0)
                        ApprovalAvatars(approvals: row.pr.approvals, headSHA: row.pr.headSHA)
                    }.padding(.top, 5)
                }
            }.padding(.top, 6)
        } label: {
            HStack(alignment: .top) {
                StatusGlyph(signal: signal)
                VStack(alignment: .leading, spacing: 4) {
                    Link(destination: row.pr.url) { Text(row.pr.title).font(.system(.body, weight: .semibold)).multilineTextAlignment(.leading) }
                    Text(row.pr.reviewLabel).font(.caption).foregroundStyle(signal.color)
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityIdentifier("pr-details-\(row.pr.id)")
        .padding(12).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct ApprovalAvatars: View {
    let approvals: [PullRequestApproval]
    let headSHA: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            icons
            ScrollView(.horizontal) { icons }.frame(height: 40)
        }
    }

    private var icons: some View {
        HStack(spacing: 5) {
            ForEach(approvals) { approval in
                Link(destination: approval.profileURL) {
                    AsyncImage(url: approval.avatarURL) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Circle().fill(.secondary.opacity(0.15))
                                .overlay(Text(String(approval.login.prefix(1)).uppercased()).font(.caption.weight(.semibold)))
                        }
                    }.frame(width: 26, height: 26).clipShape(Circle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("Approved by @\(approval.login)")
                    .help("Approved by @\(approval.login)" + (approval.commitSHA == headSHA ? "" : " · earlier revision"))
            }
        }
    }
}

struct RunRow: View {
    let run: StackRun
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusGlyph(signal: run.signal)
            VStack(alignment: .leading, spacing: 3) {
                Link("Spacelift · \(run.stackName)", destination: run.url).font(.caption.weight(.medium))
                Text(run.state.replacingOccurrences(of: "_", with: " ").capitalized)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

private enum AuthenticationRequest: Hashable {
    case github, importGitHub, spacelift
}

struct SettingsView: View {
    @ObservedObject var store: MonitorStore
    var close: () -> Void
    @ViewState private var value: Configuration
    @ViewState private var githubToken = ""
    @ViewState private var spaceliftSecret = ""
    @ViewState private var error = ""
    @ViewState private var authenticationRequest: AuthenticationRequest?
    @ViewState private var authenticationNotice = ""
    @ViewState private var githubCode = ""
    @ViewState private var spaceliftSession = ""
    @ViewState private var sessionEndpoint = ""
    @ViewState private var saving = false
    @ViewState private var loaded = false
    @ViewState private var confirmReset = false
    init(store: MonitorStore, close: @escaping () -> Void) {
        self.store = store; self.close = close
        _value = ViewState(initialValue: store.configuration)
    }
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("GitHub") {
                    Picker("Sign-in method", selection: Binding(get: { value.githubAuth }, set: { value.githubAuthentication = $0 })) {
                        Text("Browser / SSO").tag(GitHubAuthentication.browser)
                        Text("Access token").tag(GitHubAuthentication.token)
                    }.disabled(authenticationRequest != nil || saving)
                    if value.githubAuth == .browser {
                        Button("Sign in to GitHub in browser…") {
                            authenticationRequest = .github
                        }.disabled(authenticationRequest != nil || saving)
                        Text("Uses the official GitHub CLI (brew install gh). Complete the device authorization in your browser and choose your organization's SSO/Okta login when prompted. Organization approval of GitHub CLI may be required.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        SecureField("GitHub token", text: $githubToken, prompt: Text("Leave blank to keep saved token"))
                        HStack {
                            Button("Import from GitHub CLI") { authenticationRequest = .importGitHub }
                                .disabled(authenticationRequest != nil || saving)
                            Link("Token permissions", destination: URL(string: "https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens")!)
                        }
                        Text("Classic token: repo scope for private repositories. Fine-grained: read Pull requests, Checks, Commit statuses and Metadata. Authorize the token for organization SSO when required.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextField("Repositories (optional)", text: $value.repositories, axis: .vertical).lineLimit(2...4)
                    Text("Leave empty to discover all your open PRs. Otherwise use owner/repo, separated by commas or new lines.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Monitoring") {
                    HStack {
                        Text("Poll every")
                        TextField("Seconds", value: $value.interval, format: .number)
                            .labelsHidden().frame(width: 75).accessibilityLabel("Polling interval in seconds")
                        Text("seconds (15–3600)").foregroundStyle(.secondary)
                    }
                    Toggle("Gently pulse the colored menu bar icon", isOn: $value.blinking)
                    HStack {
                        Toggle("Play a quiet click when status changes", isOn: $value.sound)
                        Button { store.playClick() } label: { Image(systemName: "speaker.wave.1") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Preview click sound")
                            .help("Preview the click, even when automatic sounds are off.")
                    }
                    Toggle("Launch at login", isOn: $value.launchAtLogin)
                    Text("The first check is silent. Right-click the menu bar icon to pause or resume. Pausing stops polling and pulsing.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Spacelift") {
                    Toggle("Monitor linked Spacelift stacks", isOn: $value.spaceliftEnabled)
                    if value.spaceliftEnabled {
                        TextField("Account URL", text: $value.spaceliftURL, prompt: Text("https://company.app.spacelift.io"))
                            .disabled(authenticationRequest != nil || saving)
                        Picker("Sign-in method", selection: Binding(get: { value.spaceliftAuth }, set: { value.spaceliftAuthentication = $0 })) {
                            Text("Browser / SSO").tag(SpaceliftAuthentication.browser)
                            Text("API key").tag(SpaceliftAuthentication.apiKey)
                        }.disabled(authenticationRequest != nil || saving)
                        if value.spaceliftAuth == .browser {
                            Button("Sign in to Spacelift in browser…") {
                                authenticationRequest = .spacelift
                            }.disabled(authenticationRequest != nil || saving)
                            Text("Uses Spacelift's official browser handoff, including SAML/Okta. No API key or spacectl installation required. Browser sessions expire; sign in again when requested.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            TextField("API key ID", text: $value.spaceliftKeyID)
                            SecureField("API key secret", text: $spaceliftSecret, prompt: Text("Leave blank to keep saved secret"))
                        }
                        Text("Linked stacks remain monitored after merge. Waiting states mean a reaction is needed, not that only you can approve. This app never approves or applies changes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Reset saved stack links…") { confirmReset = true }
                    Text("Forgets saved associations. The next check rediscovers open and recently closed PRs; older merged PR links may be lost.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Text("API tokens, keys and Spacelift sessions are stored in macOS Keychain. Browser GitHub sign-in uses GitHub CLI's credential storage. No browser cookies or Okta passwords are read.")
                        .font(.caption).foregroundStyle(.secondary)
                    if store.credentialAccessRequired {
                        Button("Retry Keychain access") { store.retryCredentialAccess() }
                            .disabled(authenticationRequest != nil || saving)
                        Text("Denied requests are not repeated automatically. Retry to allow access to the saved credential.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.formStyle(.grouped)
            if authenticationRequest != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Complete sign-in in your browser…").font(.caption)
                    Spacer()
                    Button("Cancel sign-in") { authenticationRequest = nil; githubCode = "" }
                }.padding(.horizontal).padding(.bottom, 8)
            }
            if !githubCode.isEmpty {
                HStack {
                    Text("GitHub device code:").font(.caption)
                    Text(githubCode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Button("Copy code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(githubCode, forType: .string)
                    }
                }.padding(.bottom, 8)
            }
            if !authenticationNotice.isEmpty {
                Text(authenticationNotice).font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 8)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal).padding(.bottom, 8) }
            Divider()
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).disabled(saving)
                Spacer()
                Button(saving ? "Saving…" : "Save") {
                    saving = true
                    Task {
                        do {
                            let endpoint = try? value.spaceliftEndpoint()
                            let pending = sessionEndpoint == endpoint?.absoluteString && !spaceliftSession.isEmpty ? spaceliftSession : nil
                            try await store.save(value, githubToken: githubToken, spaceliftSecret: spaceliftSecret, spaceliftSession: pending)
                            close()
                        } catch { self.error = error.localizedDescription }
                        saving = false
                    }
                }.keyboardShortcut(.defaultAction).disabled(authenticationRequest != nil || saving)
            }.padding(16)
        }.frame(width: 560, height: 720)
        .confirmationDialog("Forget saved Spacelift associations?", isPresented: $confirmReset) {
            Button("Reset saved stack links", role: .destructive) { store.resetStackLinks() }
        }
        .task {
            guard !loaded else { return }; loaded = true
            value.launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        .onChange(of: value.spaceliftURL) { _, _ in
            authenticationRequest = nil
            spaceliftSession = ""; sessionEndpoint = ""; authenticationNotice = ""
        }
        .onDisappear { authenticationRequest = nil }
        .task(id: authenticationRequest) {
            guard let request = authenticationRequest else { return }
            error = ""; authenticationNotice = ""; githubCode = ""
            defer {
                if authenticationRequest == request { authenticationRequest = nil }
            }
            do {
                switch request {
                case .github:
                    _ = try await GitHubBrowserLogin().signIn { code in
                        Task { @MainActor in
                            if authenticationRequest == .github { githubCode = code }
                        }
                    }
                    try Task.checkCancellation()
                    githubCode = ""
                    authenticationNotice = "GitHub sign-in complete. Save to use the GitHub CLI account."
                case .importGitHub:
                    githubToken = try await GitHubBrowserLogin().existingToken()
                    authenticationNotice = "GitHub token imported. Save to use it."
                case .spacelift:
                    let endpoint = try value.spaceliftEndpoint()
                    let session = try await SpaceliftBrowserLogin(endpoint: endpoint).signIn { url in
                        await MainActor.run { NSWorkspace.shared.open(url) }
                    }
                    try Task.checkCancellation()
                    spaceliftSession = session; sessionEndpoint = endpoint.absoluteString
                    authenticationNotice = "Spacelift sign-in complete. Save to use this session."
                }
            } catch is CancellationError { githubCode = "" }
            catch { self.error = error.localizedDescription }
        }
    }
}
