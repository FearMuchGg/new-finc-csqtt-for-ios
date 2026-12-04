// ServerEditView.swift
//
// Edit screen for a single named ServerProfile (M2). Reached from SettingsView
// via a NavigationLink. It edits a local `draft` copy and persists every change
// through ServerStore.update() (which projects onto the flat @AppStorage keys
// when the edited server is the active one). New / Copy / Delete manage the set;
// the last remaining server cannot be deleted.
//
// vkLink and VK account auth are GLOBAL (edited on SettingsView), not here.

import SwiftUI

struct ServerEditView: View {
    @ObservedObject private var store = ServerStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ServerProfile
    /// «Включено, но подписки нет» — предупреждение рядом с тумблером кредов.
    /// Не в `draft`: это производное от состояния хранилища, а не настройка.
    @State private var credsWarning: String?

    /// Включён ли режим кредов из подписки ГЛОБАЛЬНО (тумблер на главном).
    ///
    /// 🚨 Нужен только для честности подписи: `TunnelConfig.make` считает режим
    /// как `глобальный || пер-серверный`, поэтому при включённом глобальном
    /// тумблере выключение в этой карточке ничего не меняет — и человек должен
    /// это видеть, а не гадать, почему сервер всё равно берёт креды из подписки.
    @AppStorage(Turnplus.sourceKey) private var credsSource = Turnplus.sourceOwn

    private var credsForcedGlobally: Bool { credsSource == Turnplus.sourceTurnplus }

    /// Пересчёт предупреждения «включено, а подписки нет».
    private func refreshCredsWarning() {
        if draft.useSubscriptionCreds && SubscriptionStore.shared.turnplusSubscription == nil {
            credsWarning = "TURNPLUS-подписка не добавлена. Добавьте её в Настройках → Subscriptions."
        } else {
            credsWarning = nil
        }
    }

    // Global (not per-server) — read only to compute the cookie-mode conn cap.
    @AppStorage("vkLink") private var vkLink = ""
    @AppStorage("VKAuth") private var vkAuthEnabled = false

    init(serverId: UUID) {
        let s = ServerStore.shared.servers.first { $0.id == serverId }
                ?? ServerStore.shared.activeServer
        _draft = State(initialValue: s)
    }

    // Mode <-> draft flags, mutually exclusive (mirrors serverModeBinding).
    private var mode: Binding<ServerMode> {
        Binding(
            get: {
                if draft.useCsqtt { return .csqtt }
                if draft.useWrapS { return .srtpWrapS }
                if draft.useWrapA { return .srtpWrapA }
                if draft.useSrtp { return .srtp }
                if draft.useWrap { return .srtpWrap }
                return .legacy
            },
            set: { m in
                draft.useCsqtt = (m == .csqtt)
                draft.useWrapS = (m == .srtpWrapS)
                draft.useWrapA = (m == .srtpWrapA)
                draft.useSrtp  = (m == .srtp)
                draft.useWrap  = (m == .srtpWrap)
                // csqtt binds the password to ONE device identity: mint it the
                // first time the mode is chosen and keep it from then on.
                if m == .csqtt && draft.csqttDeviceID.isEmpty {
                    draft.csqttDeviceID = UUID().uuidString
                }
                if m == .srtpWrapS && draft.clientID.isEmpty {
                    draft.clientID = UUID().uuidString
                }
                // Same idea for SRTP-WRAP-A's device ID, except a server
                // switched into WRAP-A on build ≤180 would have connected with
                // this install's single hidden App-Group ID — so adopt that one
                // while it is still unclaimed (keeps the WireGuard peer the
                // server already minted) and mint a fresh one otherwise.
                if m == .srtpWrapA && draft.deviceID.isEmpty {
                    draft.deviceID = store.unclaimedLegacyWrapADeviceID() ?? UUID().uuidString
                }
            }
        )
    }

    @ViewBuilder
    private func hint(_ issue: ConfigValidation.Issue?) -> some View {
        if let issue {
            Text(issue.message)
                .font(.caption)
                .foregroundColor(issue.severity == .error ? .red : .orange)
        }
    }

    // Cookie-mode connection cap (mirrors SettingsView), from the same helper
    // connect() clamps with, so the label always states what really happens.
    private var vkLinkLines: [String] {
        vkLink.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
    private var cookieConnCap: Int { TunnelConfig.cookieConnCap(callLinks: vkLinkLines.count) }
    private var connectionsUpperBound: Int {
        vkAuthEnabled ? max(cookieConnCap, draft.numConnections) : max(TunnelConfig.anonConnCap, draft.numConnections)
    }
    private var connectionsLabel: String {
        if vkAuthEnabled && draft.numConnections > cookieConnCap {
            return "Connections: \(draft.numConnections) → \(cookieConnCap) (add call links)"
        }
        if vkAuthEnabled { return "Connections: \(draft.numConnections) (max \(cookieConnCap))" }
        return "Connections: \(draft.numConnections)"
    }

    var body: some View {
        Form {
            Section("Server name") {
                TextField("Server name", text: $draft.serverName)
                    .disableAutocorrection(true)
            }

            Section("Transport") {
                // Proxy Server (peerAddress) applies to ALL modes — incl.
                // SRTP-WRAP-A, where it is the amurcanov DTLS server address
                // (only the WireGuard-keys section below is hidden in WRAP-A,
                // since those are minted server-side via GETCONF).
                TextField("Proxy Server (host:port)", text: $draft.peerAddress)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                hint(ConfigValidation.peerAddress(draft.peerAddress))

                TextField("TURN servers (host:port[:quota[:pace]] or $vkurls, comma-separated, optional)", text: $draft.turnServerOverride)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.numbersAndPunctuation)
                hint(ConfigValidation.turnOverride(draft.turnServerOverride))

                Picker("Server mode", selection: mode) {
                    ForEach(ServerMode.allCases) { m in Text(m.label).tag(m) }
                }

                // Mode-specific fields, grouped so the section stays under the
                // ViewBuilder 10-child limit.
                Group {
                    if mode.wrappedValue == .srtpWrap {
                        SecureField("WRAP key (64 hex chars)", text: $draft.wrapKeyHex)
                            .autocapitalization(.none).disableAutocorrection(true)
                        hint(ConfigValidation.wrapKeyHex(draft.wrapKeyHex))
                    }
                    if mode.wrappedValue == .srtpWrapA {
                        SecureField("Server password", text: $draft.wrapAPassword)
                            .autocapitalization(.none).disableAutocorrection(true)
                        hint(ConfigValidation.wrapAPassword(draft.wrapAPassword))
                        // The server keys the WireGuard peer it mints on this
                        // value, so changing it gets you a NEW tunnel IP.
                        TextField("Device ID", text: $draft.deviceID)
                            .autocapitalization(.none).disableAutocorrection(true)
                    }
                    if mode.wrappedValue == .csqtt {
                        // WHICH protocol the server speaks (CsqttGeneration). For a server
                        // made by hand no segment is selected until the user says: nothing
                        // can be found out at Connect — a server answers the wrong protocol
                        // with silence — so the profile has to carry the answer.
                        Picker("Server version", selection: $draft.csqttGeneration) {
                            Text("csqtt 2.1.9").tag(CsqttGeneration.v219)
                            Text("csqtt 2.5").tag(CsqttGeneration.v25)
                        }
                        .pickerStyle(.segmented)
                        hint(ConfigValidation.csqttGeneration(draft.csqttGeneration))
                        Text("2.1.9 and 2.5 are different protocols: a server answers the wrong one with silence, so a tunnel that never comes up is what a wrong choice here looks like.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        SecureField("Server password", text: $draft.csqttPassword)
                            .autocapitalization(.none).disableAutocorrection(true)
                        hint(ConfigValidation.csqttPassword(draft.csqttPassword))
                        if draft.csqttGeneration != CsqttGeneration.v25 {
                            // The server binds an unbound password to this value;
                            // a second device on the same password is refused.
                            // Empty blocks Connect (ConfigValidation) — the id that
                            // goes out must be the one on screen, never a hidden
                            // fallback; onAppear below fills an empty one.
                            TextField("Device ID", text: $draft.csqttDeviceID)
                                .autocapitalization(.none).disableAutocorrection(true)
                            hint(ConfigValidation.csqttDeviceID(draft.csqttDeviceID, onEditScreen: true))
                            Text("csqtt has no key exchange: the password is the tunnel's only key, so traffic recorded today can be decrypted by anyone who learns it later (no forward secrecy). The other modes do not have this property.")
                                .font(.caption)
                                .foregroundColor(.orange)
                            // Build 438: the bounded relay write (pkg/csqtt/stall.go).
                            // Off is the write path of every build before it.
                            Toggle("Bounded relay writes", isOn: $draft.csqttBoundedWrites)
                            Text("A relay that stops taking bytes is restarted after a second instead of holding every connection's traffic until the liveness rule restarts it (35–60 s). Off: a write waits as long as the relay makes it (the behaviour before build 438).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            // 2.5 has no device identity and, for now, no write bound of its own.
                            Text("csqtt 2.5 has no devices: the tunnel address belongs to the password, and one password serves one device at a time. Its keys come from a DTLS handshake with the server; if the server answers none, from the password alone — and then, as with 2.1.9, traffic recorded today can be decrypted by anyone who learns the password later.")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                    if mode.wrappedValue == .srtpWrapS {
                        SecureField("WRAP key (64 hex chars)", text: $draft.wrapKeyHex)
                            .autocapitalization(.none).disableAutocorrection(true)
                        hint(ConfigValidation.wrapKeyHex(draft.wrapKeyHex))
                        Picker("Obfuscation profile", selection: $draft.obfProfile) {
                            Text("rtpopus").tag("rtpopus")
                            Text("rtpopus2").tag("rtpopus2")
                            Text("rtpopus3").tag("rtpopus3")
                        }
                        TextField("Client ID", text: $draft.clientID)
                            .autocapitalization(.none).disableAutocorrection(true)
                    }
                }

                Toggle("Use UDP transport to TURN", isOn: $draft.useUDP)
                Stepper(connectionsLabel, value: $draft.numConnections, in: 1...connectionsUpperBound)
                Stepper("Cred pool cooldown: \(draft.credPoolCooldownSeconds) s",
                        value: $draft.credPoolCooldownSeconds, in: 30...600, step: 30)
            }

            // Источник TURN-кредов: свои данные (VK-ссылка / VK-аккаунт /
            // ОК-ссылки — всё это глобальные поля Настроек) либо готовый набор
            // из подписки TURNPLUS.
            //
            // 🎯 Флаг ПЕР-СЕРВЕРНЫЙ, а набор кредов — ОДИН на приложение:
            // подписка одна (SubscriptionStore.add не даёт добавить вторую),
            // поэтому сервер не выбирает, КАКУЮ подписку взять, а только
            // «брать ли готовое из неё». Выключен — сервер работает на своих
            // данных ровно так, как до появления поля.
            //
            // Почему здесь, а не в Transport: Transport отвечает на вопрос
            // «куда идёт туннель», а этот переключатель — «откуда берутся
            // креды для TURN». Разные вопросы, и лимит ViewBuilder у Transport
            // уже выбран (10 детей).
            Section {
                Toggle("Take credentials from subscription", isOn: $draft.useSubscriptionCreds)
                    // Однопараметрическая форма onChange: deployment target 15/16,
                    // а форма с двумя аргументами объявлена только в iOS 17.
                    .onChange(of: draft.useSubscriptionCreds) { _ in refreshCredsWarning() }
                // Предупреждение живёт рядом с тумблером: включённый режим без
                // подписки — это состояние, из которого Connect не выйдет.
                if let credsWarning {
                    Text(credsWarning)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                // Фактическое состояние важнее положения тумблера: глобальный
                // тумблер включающий, поэтому здесь «off» может ничего не значить.
                if credsForcedGlobally {
                    Text("The global switch on the main screen is on, so every server takes credentials from the subscription — turning this off here will not change that.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("TURN credentials")
            } footer: {
                Text("On: the tunnel takes its TURN credentials from the TURNPLUS subscription (all its servers share one set). VK link, VK account and OK links are not used in this mode. Off: the server mints credentials from its own data, as before.")
            }

            // WireGuard keys/address are user-entered for Legacy / SRTP /
            // SRTP+WRAP / SRTP-WRAP-S. In SRTP-WRAP-A they are minted by the
            // server via GETCONF, and csqtt has no WireGuard at all (the server
            // hands out the tunnel IP and DNS), so hide the section in both.
            if mode.wrappedValue != .srtpWrapA && mode.wrappedValue != .csqtt {
                Section("WireGuard") {
                    SecureField("Private Key (base64)", text: $draft.privateKey)
                        .autocapitalization(.none).disableAutocorrection(true)
                    hint(ConfigValidation.wgKey(draft.privateKey, label: "Private key", required: true))
                    TextField("Peer Public Key (base64)", text: $draft.peerPublicKey)
                        .autocapitalization(.none).disableAutocorrection(true)
                    hint(ConfigValidation.wgKey(draft.peerPublicKey, label: "Peer public key", required: true))
                    SecureField("Preshared Key (base64)", text: $draft.presharedKey)
                        .autocapitalization(.none).disableAutocorrection(true)
                    hint(ConfigValidation.wgKey(draft.presharedKey, label: "Preshared key", required: false))
                    TextField("Tunnel Address", text: $draft.tunnelAddress)
                        .autocapitalization(.none)
                    hint(ConfigValidation.tunnelAddress(draft.tunnelAddress))
                    TextField("DNS Servers", text: $draft.dnsServers)
                        .autocapitalization(.none)
                    hint(ConfigValidation.dnsServers(draft.dnsServers))
                }
            }

            Section {
                Button {
                    draft = store.addNew()
                } label: { Label("New server", systemImage: "plus") }

                Button {
                    if let c = store.copy(draft.id) { draft = c }
                } label: { Label("Copy server", systemImage: "doc.on.doc") }

                Button(role: .destructive) {
                    store.delete(draft.id)
                    dismiss()
                } label: { Label("Delete server", systemImage: "trash") }
                    .disabled(store.servers.count <= 1)
            } footer: {
                Text("New creates a server with default settings. Copy duplicates this one. The last server can't be deleted. vkLink and VK account auth are global (Settings screen), not per-server.")
            }
        }
        .dismissKeyboardOnDrag()
        // A csqtt server without a Device ID (a restored backup, an older
        // blob) gets a VISIBLE one here, so what connects is what is shown.
        // Cleared by hand it stays empty — and Connect stays blocked — until
        // this screen is opened again.
        .onAppear {
            if draft.useCsqtt && draft.csqttDeviceID.isEmpty {
                draft.csqttDeviceID = UUID().uuidString
            }
            // Предупреждение пересчитываем при каждом входе: подписку могли
            // удалить, пока экран был закрыт, и тогда «зелёный» тумблер врал бы
            // — Connect упирался бы в отсутствие подписки.
            refreshCredsWarning()
        }
        .navigationTitle(draft.serverName.isEmpty ? "Server" : draft.serverName)
        .navigationBarTitleDisplayMode(.inline)
        // Persist every edit through the store (projects onto the flat keys when
        // this is the active server). onChange does not fire on first render.
        .onChange(of: draft) { store.update($0) }
    }
}
