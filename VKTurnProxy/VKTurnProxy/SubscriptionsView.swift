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

    /// Какая операция TURNPLUS выполняется прямо сейчас.
    ///
    /// 🚨 Раньше все три подписи зависели от одного `busy`, поэтому нажатие
    /// любой кнопки переключало сразу три: «Requesting…», «Updating…» и
    /// «Refreshing…» появлялись одновременно. Теперь подпись меняется только
    /// у активной кнопки, а блокируются по-прежнему все — иначе можно
    /// запустить две операции над одной подпиской.
    private enum TPAction { case creds, subscription, servers, vkTeams }
    @State private var activeAction: TPAction?

    /// Двойное подтверждение ручного запроса в VK Teams: первый — что это
    /// осознанное действие, второй — что запрос уходит прямо сейчас.
    @State private var confirmVKTeams = false
    @State private var confirmVKTeamsFinal = false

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
                        Button {
                            Task { await requestTurnplusCreds(sub) }
                        } label: {
                            Label(activeAction == .creds ? "Requesting…" : "Request credentials",
                                  systemImage: "key.horizontal")
                        }
                        .disabled(busy || activeAction != nil)

                        // «Обновить подписку» — не то же самое, что «запросить
                        // креды»: список серверов обновляется всегда, а креды
                        // только если истекли (иначе тратится квота и
                        // создаётся лишний звонок).
                        Button {
                            Task { await refreshTurnplus(sub) }
                        } label: {
                            Label(activeAction == .subscription ? "Updating…" : "Update subscription",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(busy || activeAction != nil)

                        // 🎯 Только список серверов: один GET подписки, без
                        // обращения к сервису кредов. Нужно, когда на панели
                        // поменялись серверы (новый порт, новый адрес), а креды
                        // ещё свежие — «Update subscription» в этом случае
                        // сделал бы то же самое, но с проверкой кредов, а
                        // «Request credentials» потратил бы запрос зря.
                        Button {
                            Task { await refreshServersOnly(sub) }
                        } label: {
                            Label(activeAction == .servers ? "Refreshing…" : "Refresh servers only",
                                  systemImage: "arrow.clockwise")
                        }
                        .disabled(busy || activeAction != nil)

                        // 🎯 Ручная проверка канала VK Teams. Нужна, когда домен
                        // подписки в этой сети недоступен (TLS), а креды можно
                        // добыть гостевым входом. Двойное подтверждение: запрос
                        // создаёт новую сессию и заменяет набор кредов.
                        Button {
                            confirmVKTeams = true
                        } label: {
                            Label(activeAction == .vkTeams ? "Проверяю…" : "Получить через VK Teams",
                                  systemImage: "person.badge.key")
                        }
                        .disabled(busy || activeAction != nil)
                        .confirmationDialog("Проверить канал VK Teams?",
                                            isPresented: $confirmVKTeams,
                                            titleVisibility: .visible) {
                            Button("Продолжить") { confirmVKTeamsFinal = true }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Будет создана гостевая сессия VK Teams и получен новый набор TURN-кредов. Текущий набор будет заменён.")
                        }
                        .alert("Подтвердите ещё раз", isPresented: $confirmVKTeamsFinal) {
                            Button("Получить креды", role: .destructive) {
                                Task { await runVKTeamsProbe() }
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Запрос уйдёт в VK Teams сразу после этого нажатия.")
                        }

                        // 🎯 Точное состояние источника кредов VK Teams:
                        // «получены в HH:mm · N relay · до HH:mm» либо
                        // «не получены в HH:mm — причина». Строка появляется,
                        // только если маркер реально записан пулом (значит
                        // fallback действительно отработал), а не «вроде был».
                        if let mark = VKTeamsFallbackMark.load() {
                            // «Получены» показываем только когда маркер ok И срок
                            // ещё не вышел; иначе — точная причина неудачи.
                            Text(mark.isValid ? mark.compactLine : mark.statusLine)
                                .font(.caption2)
                                .foregroundStyle(mark.isValid ? Color.green
                                                 : (mark.status == "ok" ? Color.orange : Color.red))
                        } else {
                            Text("VK Teams ещё не использовался")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if let cache = TurnplusCredsCache.load(),
                           cache.subscriptionID == sub.id,
                           let exp = cache.earliestExpiry {
                            Text("Креды: подписка · \(cache.creds.count) relay · до \(Self.hhmm(exp))")
                                .font(.caption2)
                                // Оранжевый — когда креды уже ПОРА обновлять
                                // (остаток < 30 мин), а не только когда они
                                // формально непригодны. Иначе строка оставалась
                                // зелёной за минуту до истечения.
                                .foregroundStyle(cache.needsRefresh ? Color.orange : Color.green)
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

                    // 🔁 У TURNPLUS-подписки этой кнопки НЕТ: выше, в блоке
                    // TURNPLUS, стоит «Update subscription» — она делает то же
                    // самое (перезапрашивает список серверов) и вдобавок
                    // дотягивает креды, когда они нужны. Две кнопки с почти
                    // одинаковым действием заставляли гадать, какая из них
                    // «настоящая», и обе ходили в один и тот же URL.
                    if !sub.isTurnplus {
                        Button {
                            Task { await store.refresh(sub.id) }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(store.refreshing.contains(sub.id))
                    }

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
    /// 🚨 Здесь ОДИН путь — прямой запрос к сервису кредов с токеном из
    /// Keychain. Канала через комнату Cups.online больше нет: он так и не был
    /// подключён, а держать в UI переключатель, который гарантированно отвечает
    /// «не подключено», — значит обещать функцию, которой нет.
    @MainActor
    private func requestTurnplusCreds(_ sub: Subscription) async {
        activeAction = .creds
        error = nil
        defer { activeAction = nil }

        do {
            let cache = try await TurnplusCredsService.fetchDirect(subscription: sub)
            TurnplusCredsService.apply(cache)
            info = "Получено \(cache.creds.count) кредов."
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Ручная проверка VK Teams после двух подтверждений.
    ///
    /// 🎯 Результат берём из маркера, который пишет Go на любом исходе, поэтому
    /// в карточке сразу появляется точное состояние: получены (N relay, до
    /// HH:mm) или не получены с причиной.
    @MainActor
    private func runVKTeamsProbe() async {
        activeAction = .vkTeams
        error = nil
        info = nil
        defer { activeAction = nil }
        switch await VKTeamsProbe.run() {
        case .ok(let count):
            info = "VK Teams: получено \(count) адрес(ов), записаны в пул."
        case .okNotApplied(let count):
            info = "VK Teams: получено \(count) адрес(ов), но не записано — режим VK-аккаунта."
        case .failed(let reason):
            error = "VK Teams: \(reason)"
        }
    }

    /// «Обновить только список серверов»: один GET подписки, без сервиса кредов.
    ///
    /// 🎯 Отдельное состояние и отдельная ошибка: раньше вызов шёл напрямую в
    /// `store.refresh`, поэтому кнопка не показывала, что работает, а ошибка
    /// обновления терялась (она писалась в подписку, но не в UI).
    @MainActor
    private func refreshServersOnly(_ sub: Subscription) async {
        activeAction = .servers
        error = nil
        info = nil
        defer { activeAction = nil }
        await store.refresh(sub.id)
        if let failure = sub.lastError {
            error = failure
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
        activeAction = .subscription
        error = nil
        info = nil
        defer { activeAction = nil }
        // Результат несёт признак «креды не получены»: тогда это ошибка, а не
        // нейтральная подсказка — иначе человек читает «серверы обновлены» и
        // не замечает, что кредов нет.
        let report = await store.refreshTurnplus(forceCreds: false)
        if report.credsFailed {
            error = report.text
        } else {
            info = report.text
        }
    }
}

/// Ручная проверка канала VK Teams из карточки подписки.
///
/// 🎯 Зачем: в белых списках домен сервиса подписки может быть недоступен, а
/// VK Teams — работать. Кнопка даёт проверить это одним действием и увидеть
/// точный результат, а не искать строки в логах.
///
/// 🚨 Запрос уходит в чужую сеть (гостевая сессия VK Teams) и создаёт новый
/// набор кредов, поэтому в UI он за двумя подтверждениями. Автоматических
/// вызовов здесь нет.
enum VKTeamsProbe {

    enum Outcome {
        /// Успех: число полученных TURN-адресов, набор записан в пул.
        case ok(Int)
        /// Получено, но в пул не записано (cookie-режим VK-аккаунта).
        case okNotApplied(Int)
        /// Неудача с человеческой причиной.
        case failed(String)
    }

    /// Синхронный вызов cgo; запускать только с фонового потока.
    private static func runSync() -> Outcome {
        guard let path = CredCache.cacheURL?.path else {
            return .failed("Нет пути к пулу кредов (App Group недоступен).")
        }
        let n = path.withCString { wgCheckVKTeams($0) }
        if n > 0 {
            return .ok(Int(n))
        }
        if n == 0 {
            // 0 — Go ответил «креды получены, но в пул не записаны»
            // (cookie-режим). Причину берём из маркера.
            if let mark = VKTeamsFallbackMark.load(), mark.status == "ok" {
                return .okNotApplied(mark.addresses?.count ?? 0)
            }
            return .failed("VK Teams не вернул адреса.")
        }
        // <0 — ошибка; причину берём из маркера: Go пишет её на ЛЮБОМ неуспехе,
        // поэтому здесь она точная, а не «что-то пошло не так».
        if let mark = VKTeamsFallbackMark.load(), mark.status != "ok",
           let reason = mark.error, !reason.isEmpty {
            return .failed(reason)
        }
        return .failed("Ошибка запроса к VK Teams.")
    }

    /// Асинхронная обёртка: cgo-вызов ходит в сеть (до 25 с на шаг) и не должен
    /// блокировать главный поток.
    static func run() async -> Outcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync())
            }
        }
    }
}
