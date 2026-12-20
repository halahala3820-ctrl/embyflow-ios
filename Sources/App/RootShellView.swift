import SwiftUI
import EmbyCore

public enum SidebarDestination: Hashable {
    case home
    case libraries
    case library(MediaItem)
    case search
    case favorites
    case downloads
    case mine
}

public struct RootShellView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var selectedTab: Int = 0
    @State private var sidebarSelection: SidebarDestination? = .home

    public init() {}

    public var body: some View {
        Group {
            if !appState.isSignedIn {
                NavigationStack {
                    ServerLoginView(isInitialSetup: true)
                }
            } else if sizeClass == .regular {
                iPadShell
            } else {
                iPhoneShell
            }
        }
        .overlay(alignment: .top) {
            if let toast = appState.toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: appState.toastMessage)
        .sheet(isPresented: $appState.showLoginSheet) {
            NavigationStack {
                ServerLoginView(isInitialSetup: false)
            }
        }
        .fullScreenCover(item: $appState.activePlayback) { request in
            PlayerScreenView(request: request)
                .environmentObject(appState)
        }
    }

    // MARK: - iPhone Classic 5-Tab Layout (首页 / 片库 / 搜索 / 收藏 / 我的)

    private var iPhoneShell: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                HomeView()
            }
            .tabItem { Label("首页", systemImage: "play.rectangle.on.rectangle") }
            .tag(0)

            NavigationStack {
                LibrariesOverviewView()
            }
            .tabItem { Label("片库", systemImage: "square.grid.2x2") }
            .tag(1)

            NavigationStack {
                SearchView()
            }
            .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            .tag(2)

            NavigationStack {
                FavoritesView()
            }
            .tabItem { Label("收藏", systemImage: "heart") }
            .tag(3)

            NavigationStack {
                SettingsView()
            }
            .tabItem { Label("我的", systemImage: "person.crop.circle") }
            .tag(4)
        }
    }

    // MARK: - iPad Apple TV+ Split View Sidebar

    private var iPadShell: some View {
        NavigationSplitView {
            List(selection: $sidebarSelection) {
                Section("发现") {
                    NavigationLink(value: SidebarDestination.home) {
                        Label("首页", systemImage: "play.rectangle.on.rectangle")
                    }
                    NavigationLink(value: SidebarDestination.libraries) {
                        Label("片库", systemImage: "square.grid.2x2")
                    }
                    NavigationLink(value: SidebarDestination.search) {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    NavigationLink(value: SidebarDestination.favorites) {
                        Label("收藏", systemImage: "heart")
                    }
                }

                if !appState.views.isEmpty {
                    Section("全部片库") {
                        ForEach(appState.views) { view in
                            NavigationLink(value: SidebarDestination.library(view)) {
                                Label(view.name, systemImage: libraryIcon(for: view.collectionType))
                            }
                        }
                    }
                }

                Section("个人中心") {
                    NavigationLink(value: SidebarDestination.downloads) {
                        Label("离线下载", systemImage: "arrow.down.circle")
                    }
                    NavigationLink(value: SidebarDestination.mine) {
                        Label("我的", systemImage: "person.crop.circle")
                    }
                }
            }
            .navigationTitle(AppTheme.brandName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    RouteQuickMenu()
                }
            }
        } detail: {
            NavigationStack {
                switch sidebarSelection ?? .home {
                case .home:
                    HomeView()
                case .libraries:
                    LibrariesOverviewView()
                case .library(let view):
                    LibraryGridView(library: view)
                case .search:
                    SearchView()
                case .favorites:
                    FavoritesView()
                case .downloads:
                    DownloadsView()
                case .mine:
                    SettingsView()
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func libraryIcon(for collectionType: String?) -> String {
        switch (collectionType ?? "").lowercased() {
        case "movies": return "film"
        case "tvshows": return "tv"
        case "boxsets": return "rectangle.stack"
        default: return "folder"
        }
    }
}

public struct RouteQuickMenu: View {
    @EnvironmentObject private var appState: AppState

    public var body: some View {
        Menu {
            if let server = appState.activeServer, server.routes.count > 1 {
                Section("切换当前线路") {
                    ForEach(Array(server.routes.enumerated()), id: \.offset) { idx, route in
                        Button {
                            appState.switchRoute(serverId: server.id, routeIndex: idx)
                        } label: {
                            if idx == server.activeRouteIndex {
                                Label(route, systemImage: "checkmark")
                            } else {
                                Text(route)
                            }
                        }
                    }
                }
            }

            if appState.servers.count > 1 {
                Section("切换片库服务器") {
                    ForEach(appState.servers) { srv in
                        Button {
                            appState.switchServer(to: srv.id)
                        } label: {
                            if srv.id == appState.activeServer?.id {
                                Label("\(srv.name) · \(srv.username)", systemImage: "checkmark")
                            } else {
                                Text("\(srv.name) · \(srv.username)")
                            }
                        }
                    }
                }
            }

            Button {
                appState.showLoginSheet = true
            } label: {
                Label("添加片库 / 切换账号", systemImage: "plus.circle")
            }
        } label: {
            Label(appState.activeServer?.name ?? "切换线路", systemImage: "antenna.radiowaves.left.and.right")
                .labelStyle(.iconOnly)
        }
    }
}
