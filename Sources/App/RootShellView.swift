import SwiftUI
import EmbyCore

public enum SidebarDestination: Hashable {
    case home
    case library(MediaItem)
    case search
    case favorites
    case downloads
    case settings
}

public struct RootShellView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var selectedTab: Int = 0
    @State private var sidebarSelection: SidebarDestination? = .home

    public init() {}

    public var body: some View {
        @Bindable var state = appState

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
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(radius: 8)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28), value: appState.toastMessage)
        .sheet(isPresented: $state.showLoginSheet) {
            NavigationStack {
                ServerLoginView(isInitialSetup: false)
            }
        }
        .fullScreenCover(item: $state.activePlayback) { request in
            PlayerScreenView(request: request)
                .environment(appState)
        }
    }

    // MARK: - iPhone Layout (Compact)

    private var iPhoneShell: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                HomeView()
            }
            .tabItem { Label("首页", systemImage: "film.stack") }
            .tag(0)

            NavigationStack {
                LibrariesOverviewView()
            }
            .tabItem { Label("媒体库", systemImage: "square.grid.2x2") }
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
            .tabItem { Label("设置", systemImage: "gearshape") }
            .tag(4)
        }
    }

    // MARK: - iPad Layout (Regular / Split View / Stage Manager)

    private var iPadShell: some View {
        NavigationSplitView {
            List(selection: $sidebarSelection) {
                Section("浏览") {
                    NavigationLink(value: SidebarDestination.home) {
                        Label("首页", systemImage: "film.stack")
                    }
                    NavigationLink(value: SidebarDestination.search) {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    NavigationLink(value: SidebarDestination.favorites) {
                        Label("收藏", systemImage: "heart")
                    }
                    NavigationLink(value: SidebarDestination.downloads) {
                        Label("离线缓存", systemImage: "arrow.down.circle")
                    }
                }

                if !appState.views.isEmpty {
                    Section("我的媒体库") {
                        ForEach(appState.views) { view in
                            NavigationLink(value: SidebarDestination.library(view)) {
                                Label(view.name, systemImage: libraryIcon(for: view.collectionType))
                            }
                        }
                    }
                }

                Section("系统") {
                    NavigationLink(value: SidebarDestination.settings) {
                        Label("设置与调试", systemImage: "gearshape")
                    }
                }
            }
            .navigationTitle(appState.activeServer?.name ?? "EmbyFlow")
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
                case .library(let view):
                    LibraryGridView(library: view)
                case .search:
                    SearchView()
                case .favorites:
                    FavoritesView()
                case .downloads:
                    DownloadsView()
                case .settings:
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
    @Environment(AppState.self) private var appState

    public var body: some View {
        Menu {
            if let server = appState.activeServer, server.routes.count > 1 {
                Section("切换当前账号线路") {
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
                Section("切换服务器") {
                    ForEach(appState.servers) { srv in
                        Button {
                            appState.switchServer(to: srv.id)
                        } label: {
                            if srv.id == appState.activeServer?.id {
                                Label("\(srv.name) (\(srv.username))", systemImage: "checkmark")
                            } else {
                                Text("\(srv.name) (\(srv.username))")
                            }
                        }
                    }
                }
            }

            Button {
                appState.showLoginSheet = true
            } label: {
                Label("添加服务器 / 重新登录", systemImage: "plus.circle")
            }
        } label: {
            Label(appState.activeServer?.name ?? "线路", systemImage: "server.rack")
                .labelStyle(.iconOnly)
        }
    }
}
