import SwiftUI
import EmbyCore

public struct ServerLoginView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let isInitialSetup: Bool

    @State private var mainRoute: String = ServerProfile.defaultPresetRoute
    @State private var backupRoutesText: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var serverTitle: String = ""
    @State private var probeStatus: String?
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    public init(isInitialSetup: Bool) {
        self.isInitialSetup = isInitialSetup
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(red: 0.09, green: 0.45, blue: 0.98), Color(red: 0.05, green: 0.22, blue: 0.68)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 54, height: 54)
                            .shadow(color: AppTheme.accent.opacity(0.32), radius: 8, y: 4)
                        Image(systemName: "play.fill")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .offset(x: 1.5)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(isInitialSetup ? "欢迎使用 \(AppTheme.brandName)" : "添加片库服务器")
                            .font(.title3.bold())
                        Text("私人高清影院 · 仅通过系统钥匙串加密保存登录凭证")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 6)
            }

            Section("服务器线路") {
                TextField("主线路地址（如 https://v1.uhdnow.com）", text: $mainRoute)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                TextField("备用线路（选填，多条用逗号隔开）", text: $backupRoutesText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                HStack {
                    Button {
                        Task { await probeServer() }
                    } label: {
                        Label("测速检查", systemImage: "speedometer")
                    }
                    .disabled(isLoading || mainRoute.trimmingCharacters(in: .whitespaces).isEmpty)

                    Spacer()

                    if let probeStatus {
                        Text(probeStatus)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("账号登录") {
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)

                SecureField("密码", text: $password)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .onSubmit {
                        if !isLoading && !mainRoute.isEmpty && !username.isEmpty {
                            Task { await signIn() }
                        }
                    }
            }

            if let errorText {
                Section {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }

            Section {
                Button {
                    Task { await signIn() }
                } label: {
                    HStack {
                        Spacer()
                        if isLoading {
                            ProgressView()
                                .tint(.white)
                                .padding(.trailing, 6)
                        }
                        Text(isLoading ? "正在进入片库..." : "进入片库")
                            .font(.headline)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isLoading || mainRoute.isEmpty || username.isEmpty)
            }
        }
        .navigationTitle(isInitialSetup ? AppTheme.brandName : "添加片库")
        .navigationBarTitleDisplayMode(isInitialSetup ? .large : .inline)
        .toolbar {
            if !isInitialSetup {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func probeServer() async {
        errorText = nil
        probeStatus = "测速中..."
        let start = Date()
        do {
            let info = try await appState.client.probePublicInfo(baseURL: mainRoute)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            serverTitle = info.serverName ?? "Emby"
            probeStatus = "\(serverTitle) · \(ms) ms"
        } catch {
            probeStatus = nil
            errorText = error.localizedDescription
        }
    }

    private func signIn() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        let normalizedMain = URLNormalizer.normalizeBaseURL(mainRoute)
        let backups = backupRoutesText
            .split(separator: ",")
            .map { URLNormalizer.normalizeBaseURL(String($0)) }
            .filter { !$0.isEmpty && $0 != normalizedMain }
        let routes = [normalizedMain] + backups
        let deviceId = UUID().uuidString

        do {
            let info = try? await appState.client.probePublicInfo(baseURL: normalizedMain)
            let auth = try await appState.client.authenticateByName(
                baseURL: normalizedMain,
                deviceId: deviceId,
                username: username.trimmingCharacters(in: .whitespaces),
                password: password
            )
            let profile = ServerProfile(
                name: info?.serverName ?? (serverTitle.isEmpty ? "私人片库" : serverTitle),
                routes: routes,
                activeRouteIndex: 0,
                userId: auth.user.id,
                username: auth.user.name,
                serverId: auth.serverId ?? info?.id ?? "",
                deviceId: deviceId
            )
            password = ""
            appState.saveLogin(profile: profile, token: auth.accessToken)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
