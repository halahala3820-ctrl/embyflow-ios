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
                VStack(alignment: .leading, spacing: 6) {
                    Label("连接 Emby 媒体服务器", systemImage: "play.tv.fill")
                        .font(.title3.bold())
                    Text("默认已预填主线路地址，登录后仅在系统钥匙串中加密保存访问令牌（不保存明文密码）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("线路配置") {
                TextField("主线路地址（如 https://v1.uhdnow.com）", text: $mainRoute)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                TextField("备用线路（可选，多条用逗号分隔）", text: $backupRoutesText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                HStack {
                    Button("测试主线路连通性") {
                        Task { await probeServer() }
                    }
                    .disabled(isLoading || mainRoute.trimmingCharacters(in: .whitespaces).isEmpty)

                    Spacer()

                    if let probeStatus {
                        Text(probeStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("账号凭据") {
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)

                SecureField("密码", text: $password)
                    .textContentType(.password)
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
                                .padding(.trailing, 6)
                        }
                        Text(isLoading ? "正在连接..." : "登录并进入片库")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .disabled(isLoading || mainRoute.isEmpty || username.isEmpty)
            }
        }
        .navigationTitle(isInitialSetup ? "EmbyFlow" : "添加 / 登录服务器")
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
            probeStatus = "\(serverTitle) v\(info.version ?? "?") · \(ms)ms"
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
                name: info?.serverName ?? (serverTitle.isEmpty ? "UHD Emby" : serverTitle),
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
