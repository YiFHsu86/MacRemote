#if os(iOS)
import RemoteKit
import SwiftUI

struct AppSwitcherView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [AppEntry] {
        query.isEmpty ? session.apps : session.apps.filter { $0.name.localizedCaseInsensitiveContains(query) || ($0.bundleID ?? "").localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if session.appsLoading {
                    ProgressView("正在读取 Mac 上的应用…").padding(.top, 60)
                }
                let running = filtered.filter(\.running), others = filtered.filter { !$0.running }
                if !running.isEmpty { grid("正在运行", running) }
                if !others.isEmpty { grid("全部应用", others) }
            }
            .searchable(text: $query, prompt: "搜索应用")
            .navigationTitle("应用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { Button("刷新", systemImage: "arrow.clockwise") { session.requestApps() } }
            }
            .onAppear { session.requestApps() }
        }
    }

    private func grid(_ title: String, _ apps: [AppEntry]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], spacing: 16) {
                ForEach(apps) { app in
                    Button {
                        session.openApp(app)
                        dismiss()
                    } label: {
                        VStack(spacing: 6) {
                            AppIcon(data: app.icon).frame(width: 52, height: 52)
                                .overlay(alignment: .bottom) {
                                    if app.running { Circle().fill(app.active ? Color.green : Color.secondary).frame(width: 5, height: 5).offset(y: 6) }
                                }
                            Text(app.name).font(.caption2).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 8)
    }
}

struct AppIcon: View {
    let data: Data?

    var body: some View {
        if let data, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().interpolation(.high)
        } else {
            RoundedRectangle(cornerRadius: 12).fill(.gray.opacity(0.3)).overlay(Image(systemName: "app").foregroundStyle(.secondary))
        }
    }
}
#endif
