//
//  SubscriptionsView.swift
//  CSQTT iOS
//
//  Management screen: add a subscription URL, see when it was refreshed, how
//  many servers it carries, and the ONE device identity shared by all of them.
//
//  The URL is a bearer token; it is shown masked (host only) and never logged.
//

import SwiftUI

struct SubscriptionsView: View {
    @ObservedObject private var store = SubscriptionStore.shared
    /// Серверы подписки лежат в общем хранилище профилей.
    @ObservedObject private var servers = ServerStore.shared
    @State private var showAdd = false
    @State private var url = ""
    @State private var name = ""
    /// Chosen "conn" for the subscription being added. nil = Auto.
    @State private var connections: Int? = nil
    @State private var busy = false
    @State private var error: String?
    /// Итог «Обновить подписку»: что сделано и до какого времени креды.
    @State private var info: String?

    /// The offered values. Dense at the low end (where a phone actually lives)
    /// and stopping at TunnelConfig.anonConnCap, so no menu entry can promise a
    /// number the tunnel will refuse.
    private var connChoices: [Int] {
        [1, 2, 3, 4, 6, 8, 10, 12, 16, 20, 24, 30, 40, 50, TunnelConfig.anonConnCap]
            .filter { $0 <= TunnelConfig.anonConnCap }
    }

    var body: some View {
        List {
            if store.subscriptions.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No subscriptions yet")
                            .font(.headline)
                        Text("Add a subscription URL to keep its servers in sync. One subscription uses one device for all of its servers.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            ForEach(store.subscriptions) { sub in
                Section {
                    HStack {
                        Text(sub.name)
                        Spacer()
                        Text("\(store.serversCount(sub.id))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text(sub.hostLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    // ── TURNPLUS: источник кредов ────────────────────────
                    // Креды общие на всю подписку (привязаны к звонкам), поэтому
                    // настройки живут здесь, а не в карточке каждого сервера.
                    if sub.isTurnplus {
                        Toggle("Get credentials via Cups.online", isOn: Binding(
                            get: { (sub.credsTransport ?? "direct") == "cups" },
                            set: { on in
                                var s = sub
                                s.credsTransport = on ? "cups" : "direct"
                                store.replace(s)
                            }))

                        if (sub.credsTransport ?? "direct") == "cups" {
                            Toggle("Only initial credentials via room", isOn: Binding(
                                get: { (sub.cupsScope ?? "all") == "initial" },
                                set: { on in
                                    var s = sub
                                    s.cupsScope = on ? "initial" : "all"
                                    store.replace(s)
                                }))

                            TextField("Cups.online room link", text: Binding(
                                get: { sub.cupsRoom ?? "" },
                                set: { value in
                                    var s = sub
                                    s.cupsRoom = value
                                    store.replace(s)
                                }))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption)
                        }

                        Button {
                            Task { await requestTurnplusCreds(sub) }
                        } label: {
                            Label(busy ? "Requesting…" : "Request credentials",
                                  systemImage: "key.horizontal")
                        }
                        .disabled(busy)

                        // «Обновить подписку» — не то же самое, что «запросить
                        // креды»: список серверов обновляется всегда, а креды
                        // только если истекли (иначе тратится квота и
                        // создаётся лишний звонок).
                        Button {
                            Task { await refreshTurnplus(sub) }
                        } label: {
                            Label(busy ? "Updating…" : "Update subscription",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(busy)

                        if let cache = TurnplusCredsCache.load(),
                           cache.subscriptionID == sub.id,
                           let exp = cache.earliestExpiry {
                            Text("Valid until \(Self.hhmm(exp)) · \(cache.creds.count) relays · \(cache.source)")
                                .font(.caption2)
                                .foregroundStyle(cache.isUsable ? Color.green : Color.orange)
                        }
                    }

                    HStack {
                        Text("Device")
                            .font(.caption)
                        Spacer()
                        Text(sub.shortIdentity)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    // По одному пункту на каждый сервер подписки: число
                    // подключений задаётся для конкретного сервера, а не для
                    // всей подписки. Значение применяется сразу и переживает
                    // обновление — оно хранится на подписке по remoteKey.
                    ForEach(servers.servers(for: sub.id)) { server in
                        Menu {
                            Button("Auto") {
                                if let key = server.remoteKey {
                                    store.setConnections(sub.id, remoteKey: key, value: nil)
                                }
                            }
                            ForEach(connChoices, id: \.self) { n in
                                Button("\(n)") {
                                    if let key = server.remoteKey {
                                        store.setConnections(sub.id, remoteKey: key, value: n)
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Text(server.serverName)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(server.numConnections)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }

                    if let failure = sub.lastError {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button {
                        Task { await store.refresh(sub.id) }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.refreshing.contains(sub.id))

                    Button(role: .destructive) {
                        store.resetDevice(sub.id)
                    } label: {
                        Label("Reset device", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Button(role: .destructive) {
                        store.remove(sub.id)
                    } label: {
                        Label("Delete subscription", systemImage: "trash")
                    }
                } header: {
                    Text(sub.name)
                } footer: {
                    Text("Updated \(sub.ageLabel)")
                }
            }
        }
        .navigationTitle("Subscriptions")
        .toolbar {
            Button {
                error = nil
                showAdd = true
            } label: {
                Label("Add", systemImage: "plus")
            }
        }
        .sheet(isPresented: $showAdd) {
            addSheet
        }
    }

    private var addSheet: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Subscription URL", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Name (optional)", text: $name)
                        .textInputAutocapitalization(.never)

                    // Chosen BEFORE the URL is fetched, then stamped onto every
                    // server the subscription produces and stored on the
                    // subscription itself, so refreshing it later keeps the
                    // number instead of losing it with the old profiles.
                    Menu {
                        Button("Auto") { connections = nil }
                        ForEach(connChoices, id: \.self) { n in
                            Button("\(n)") { connections = n }
                        }
                    } label: {
                        HStack {
                            Text("Connections")
                            Spacer()
                            if let value = connections {
                                Text("\(value)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            } else {
                                Text("Auto")
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } footer: {
                    Text("The URL is a secret: anyone holding it can pull the servers. It is never logged.")
                    Text("Applies to every server of this subscription. Auto keeps each server's own value.")
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let info {
                    Section {
                        Text(info)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        Task { await addSubscription() }
                    } label: {
                        if busy {
                            HStack {
                                ProgressView()
                                Text("Checking…")
                            }
                        } else {
                            Text("Check and add")
                        }
                    }
                    .disabled(busy || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("Add subscription")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAdd = false }
                }
            }
        }
    }

    private func addSubscription() async {
        busy = true
        error = nil
        do {
            _ = try await store.add(url: url, name: name, numConnections: connections)
            url = ""
            name = ""
            connections = nil
            showAdd = false
        } catch {
            self.error = error.localizedDescription
        }
        busy = false
    }

    /// Запрос кредов TURNPLUS и раскладка их по пулу.
    ///
    /// Режим `direct` работает сразу. Режим `cups` требует серверного моста,
    /// которого в этой сборке ещё нет: честно сообщаем об этом, а не ходим
    /// напрямую в нарушение выбранного режима.
    @MainActor
    private func requestTurnplusCreds(_ sub: Subscription) async {
        busy = true
        error = nil
        defer { busy = false }

        if (sub.credsTransport ?? "direct") == "cups" {
            let room = (sub.cupsRoom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            error = room.isEmpty
                ? "Укажите ссылку на комнату Cups.online."
                : "Канал Cups.online ещё не подключён в этой сборке: запустите серверный мост и обновите приложение. Пока выключите «Get credentials via Cups.online» — тогда креды запрашиваются напрямую."
            return
        }

        do {
            let cache = try await TurnplusCredsService.fetchDirect(subscription: sub)
            TurnplusCredsService.apply(cache)
            var s = sub
            if (sub.cupsScope ?? "all") == "initial" { s.primaryFetched = true }
            store.replace(s)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func hhmm(_ exp: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(exp)))
    }

    /// «Обновить подписку»: серверы — всегда, креды — по состоянию.
    @MainActor
    private func refreshTurnplus(_ sub: Subscription) async {
        busy = true
        error = nil
        defer { busy = false }
        info = await store.refreshTurnplus(forceCreds: false)
    }
}
