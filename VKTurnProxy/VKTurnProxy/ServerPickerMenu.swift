//
//  ServerPickerMenu.swift
//  CSQTT iOS
//
//  Выпадающее меню выбора сервера на главном экране. Подпись — та же строка,
//  которую даёт SessionServer (имя сервера, с которым РАБОТАЕТ туннель, а не
//  просто выбранного), плюс шеврон: нажатие открывает список.
//
//  Внутри — ручные серверы отдельной секцией и по секции на каждую подписку,
//  затем обновление подписок и переход к управлению ими. Выбор другого
//  сервера при поднятом туннеле идёт через switchAndReconnect — тот же путь,
//  которым пользуется Live Activity, чтобы UI не указывал на сервер, с
//  которым сессия не работает.
//

import SwiftUI

struct ServerPickerMenu: View {
    @ObservedObject var tunnel: TunnelManager
    @ObservedObject private var store = ServerStore.shared
    @ObservedObject private var subscriptions = SubscriptionStore.shared

    /// Строка, которую показывал главный экран до появления меню.
    let caption: String

    @State private var showSubscriptions = false

    init(tunnel: TunnelManager, caption: String) {
        self.tunnel = tunnel
        self.caption = caption
    }

    var body: some View {
        Menu {
            let manual = store.servers.filter { $0.subscriptionId == nil }
            if !manual.isEmpty {
                Section {
                    ForEach(manual) { server in
                        row(server)
                    }
                } header: {
                    Text("Manual")
                }
            }

            ForEach(subscriptions.subscriptions) { sub in
                let list = store.servers(for: sub.id)
                if !list.isEmpty {
                    Section {
                        ForEach(list) { server in
                            row(server)
                        }
                    } header: {
                        Text(sub.name)
                    }
                }
            }

            Section {
                Button {
                    Task { await subscriptions.refreshAll(force: true) }
                } label: {
                    Label(subscriptions.refreshing.isEmpty
                          ? LocalizedStringKey("Refresh subscriptions")
                          : LocalizedStringKey("Refreshing…"),
                          systemImage: "arrow.clockwise")
                }
                .disabled(!subscriptions.refreshing.isEmpty)

                Button {
                    showSubscriptions = true
                } label: {
                    Label("Manage subscriptions…", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showSubscriptions) {
            NavigationView {
                SubscriptionsView()
            }
        }
        .onAppear {
            // Меню, открытое спустя время, — самый дешёвый момент подхватить
            // сервер, который провайдер успел добавить. Троттлинг внутри стора.
            Task { await subscriptions.refreshIfStale() }
        }
    }

    @ViewBuilder
    private func row(_ server: ServerProfile) -> some View {
        Button {
            pick(server.id)
        } label: {
            Label(server.serverName,
                  systemImage: server.id == store.activeServerId
                      ? "checkmark.circle.fill" : "circle")
        }
    }

    private func pick(_ id: UUID) {
        guard id != store.activeServerId else { return }
        store.activate(id)
        if tunnel.status == .connected {
            Task { await tunnel.switchAndReconnect(to: id, because: .userPickedServer) }
        }
    }
}
