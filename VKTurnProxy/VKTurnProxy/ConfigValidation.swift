// ConfigValidation.swift
//
// Field-level validation for the connection config, shared by SettingsView
// (inline hints under each field) and ContentView (the Connect-button gate)
// so the two never disagree on what "valid" means.
//
// Pure functions over the raw @AppStorage string values. Two severities:
//   .error   (red)    — a REQUIRED field for the active server mode is empty
//                       or clearly invalid. ContentView blocks Connect on any
//                       .error for the active mode.
//   .warning (orange) — an optional field set to something malformed, or a
//                       value whose format doesn't look right. Informational
//                       only; never blocks Connect.
//
// Deliberately lenient where a strict check could reject a valid-but-unusual
// input: hosts may be IP or hostname (only the port is checked), IPv6 literals
// are accepted loosely (any token containing ":"), and format-shape issues are
// warnings, not errors. The only hard (.error) checks are emptiness of a
// required field, a numeric in-range port, a base64 32-byte WireGuard key, and
// a 64-hex-char WRAP key.

import Foundation

enum ConfigValidation {
    enum Severity { case error, warning }

    struct Issue {
        let severity: Severity
        let message: String
        init(_ severity: Severity, _ message: String) {
            self.severity = severity
            self.message = message
        }
    }

    // MARK: - Primitive shape checks

    /// host:port with a non-empty host and an all-digit port in 1...65535.
    /// Host left lenient (IP or hostname). Splits on the LAST colon so an
    /// IPv4:port parses; a bare IPv6 without brackets won't pass (acceptable —
    /// the TURN/proxy endpoints here are IPv4/hostname in practice).
    static func isHostPort(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject interior control characters / whitespace: a value like
        // "host\nendpoint=evil:1" would otherwise pass (split on the LAST colon)
        // yet inject extra wireguard-go UAPI directives in buildUAPIConfig.
        guard !t.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }) else { return false }
        guard let colon = t.lastIndex(of: ":") else { return false }
        let host = String(t[..<colon])
        let port = String(t[t.index(after: colon)...])
        guard !host.isEmpty, !port.isEmpty, port.allSatisfy(\.isNumber),
              let p = Int(port), (1...65535).contains(p) else { return false }
        return true
    }

    /// base64 (standard or url-safe, padded or not) decoding to exactly 32
    /// bytes — a WireGuard Curve25519 key.
    static func isWgKey(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        var b64 = t.replacingOccurrences(of: "-", with: "+")
                   .replacingOccurrences(of: "_", with: "/")
        let pad = (4 - b64.count % 4) % 4
        b64 += String(repeating: "=", count: pad)
        guard let d = Data(base64Encoded: b64) else { return false }
        return d.count == 32
    }

    /// Exactly 64 hex chars (32 bytes) — the WRAP key.
    static func isHex64(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count == 64 && t.allSatisfy(\.isHexDigit)
    }

    /// Strict dotted-quad IPv4.
    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { p in
            !p.isEmpty && p.allSatisfy(\.isNumber) && (Int(p).map { (0...255).contains($0) } ?? false)
        }
    }

    /// Loose "looks like an IP": exact IPv4, or any token containing ":"
    /// (assumed IPv6 — we don't nag IPv6 users with a strict parser).
    static func looksLikeIP(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return isIPv4(t) || t.contains(":")
    }

    /// Loose "looks like ip/prefix": IPv4-or-IPv6-ish host + numeric prefix 0...128.
    static func looksLikeCIDR(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let slash = t.lastIndex(of: "/") else { return false }
        let ip = String(t[..<slash])
        let pfx = String(t[t.index(after: slash)...])
        guard let n = Int(pfx), (0...128).contains(n) else { return false }
        return isIPv4(ip) || ip.contains(":")
    }

    // MARK: - Field validators (return the first issue, or nil if OK)

    static func vkLink(_ s: String) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return Issue(.error, "VK call link is required.") }
        let token = t.split(separator: "/").last.map(String.init) ?? ""
        if token.isEmpty || token == "REPLACE_ME" {
            return Issue(.warning, "Doesn't look like a VK call link / token.")
        }
        return nil
    }

    static func peerAddress(_ s: String) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return Issue(.error, "Proxy server is required (host:port).") }
        if !isHostPort(t) { return Issue(.error, "Must be host:port with a numeric port.") }
        return nil
    }

    /// turnServersVK: the word in the TURN override list that stands for VK's
    /// own relays — the addresses the credential came with — in its place
    /// (GitHub #105 (2), 2026-10-29): `myrelay.example:19302,$vkurls` dials the
    /// user's relay while it answers and VK's when it does not. Alone it is no
    /// override. Go's proxy.TURNServersVK is the same word.
    static let turnServersVK = "$vkurls"

    /// turnOverrideQuota: the optional third field of an entry — host:port:quota
    /// (2026-10-30): the relay's limit of allocations per identity; 0 = the
    /// relay has no quota (the user's own relay: every connection is seated on
    /// it while it answers, in both modes). Returns the host:port part and the
    /// quota, or nil when the entry is not host:port:digits.
    static func turnOverrideQuota(_ s: String) -> (hostPort: String, quota: Int)? {
        // Through the ONE strict parser (TurnOverrideEntry) — the user's review
        // of 7271aef: isHostPort on the remainder split on the LAST colon and
        // took host:port:10 for a host.
        guard let e = TurnOverrideEntry.parse(s), let q = e.quota else { return nil }
        return (e.hostPort, q)
    }

    /// turnOverridePace: the optional fourth field — host:port:quota:pace
    /// (2026-11-07): the pace of this relay's connections in KiB/s, in both
    /// directions (the uplink bucket on the phone, the server's downlink pacer
    /// by the client's declaration); 0 = no pacer (the user's own relay has no
    /// policer). It rides on the quota field. Returns the host:port part and
    /// both numbers, or nil when the entry is not host:port:digits:digits.
    static func turnOverridePace(_ s: String) -> (hostPort: String, quota: Int, pace: Int)? {
        guard let e = TurnOverrideEntry.parse(s), let q = e.quota, let p = e.pace else { return nil }
        return (e.hostPort, q, p)
    }

    /// isTurnOverrideEntry: what one entry of the TURN override list may be —
    /// host:port, host:port:quota, host:port:quota:pace, or the word for VK's
    /// relays (any case).
    static func isTurnOverrideEntry(_ s: String) -> Bool {
        TurnOverrideEntry.parse(s) != nil || s.lowercased() == turnServersVK
    }

    /// Optional override. Empty = OK (use VK's relay). A non-empty value must be
    /// host:port[:quota[:pace]] entries (or $vkurls), else a warning (the config layer
    /// silently ignores it).
    static func turnOverride(_ s: String) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        // A list since 2026-10-19: host:port entries separated by commas (or
        // semicolons, spaces, newlines), tried in order; `$vkurls` among them
        // stands for VK's own relays (2026-10-29). An invalid entry is ignored
        // by the parser (TunnelManager.parseTurnServers).
        let parts = t.split(whereSeparator: { ",; \n\t\r".contains($0) }).map(String.init)
        let bad = parts.filter { !isTurnOverrideEntry($0) }
        if bad.count == parts.count {
            return Issue(.warning, "Not a valid list of host:port[:quota[:pace]] entries (or \(turnServersVK)) — it will be ignored (VK's relays are used).")
        }
        if !bad.isEmpty {
            return Issue(.warning, "Ignored (not host:port[:quota[:pace]], nor \(turnServersVK)): \(bad.joined(separator: ", ")). The valid entries are used in order.")
        }
        return nil
    }

    /// Only meaningful in SRTP+WRAP mode.
    static func wrapKeyHex(_ s: String) -> Issue? {
        if !isHex64(s) { return Issue(.error, "WRAP key must be 64 hex characters (server -gen-wrap-key).") }
        return nil
    }

    /// Only meaningful in csqtt mode: the one secret, HKDF input for the wire
    /// key and GETCONF authentication (a wrong one is answered with silence).
    static func csqttPassword(_ s: String) -> Issue? {
        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Issue(.error, "Server password is required — it is the tunnel's only key.")
        }
        return nil
    }

    /// csqtt: the profile must SAY which protocol its server speaks — 2.1.9
    /// and 2.5 are different protocols and a server answers the wrong one
    /// with silence, so a wrong or missing choice shows only as a tunnel that
    /// never comes up. Empty (a server made by hand, not yet told) blocks
    /// Connect; so does a name this build does not know (a backup from a
    /// newer build).
    static func csqttGeneration(_ s: String) -> Issue? {
        if s.isEmpty {
            return Issue(.error, "Choose the server's csqtt version in its settings — 2.1.9 and 2.5 are different protocols, and a server answers the wrong one with silence.")
        }
        if !CsqttGeneration.isKnown(s) {
            return Issue(.error, "This build does not know csqtt version \(s). Choose 2.1.9 or 2.5 in the server's settings.")
        }
        return nil
    }

    /// csqtt: the server binds the password to ONE device id, so the id the
    /// user can SEE is the one that must go out — never a hidden fallback
    /// (2026-09-06: a cleared field connected with an invisible UUID and was
    /// DENIED:device_mismatch with nothing to correct on screen). Empty blocks
    /// Connect; the edit screen fills an empty field with a visible one.
    ///
    /// `onEditScreen` picks the wording: the edit screen can say "open this
    /// screen again" because that is where an empty field gets filled; the
    /// main screen cannot (it generates nothing) and points to Settings
    /// instead — the same text on both read wrong on the main screen
    /// (§60 audit item 11, 2026-09-08).
    static func csqttDeviceID(_ s: String, onEditScreen: Bool = false) -> Issue? {
        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if onEditScreen {
                return Issue(.error, "Device ID is required — the server binds the password to it. Use the one registered on the server, or open this screen again to generate one.")
            }
            return Issue(.error, "Device ID is required — the server binds the password to it. Open the server in Settings and use the id registered on the server; the edit screen fills an empty field with a new one.")
        }
        return nil
    }

    /// Only meaningful in SRTP-WRAP-A mode.
    static func wrapAPassword(_ s: String) -> Issue? {
        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Issue(.error, "Server password is required — derives the obfuscation key and authenticates GETCONF.")
        }
        return nil
    }

    /// WireGuard key field. `required` true → empty/invalid is an error;
    /// false (preshared key) → empty is OK, non-empty-invalid is a warning.
    static func wgKey(_ s: String, label: String, required: Bool) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            return required ? Issue(.error, "\(label) is required (base64 32-byte key).") : nil
        }
        if !isWgKey(t) {
            return Issue(required ? .error : .warning, "\(label) must be a base64 32-byte WireGuard key.")
        }
        return nil
    }

    /// Required in non-WRAP-A modes. Empty is an error; a non-empty value that
    /// doesn't look like ip/prefix is a (non-blocking) warning.
    static func tunnelAddress(_ s: String) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return Issue(.error, "Tunnel address is required (e.g. 192.168.102.3/24).") }
        if !looksLikeCIDR(t) { return Issue(.warning, "Should look like ip/prefix (e.g. 192.168.102.3/24).") }
        return nil
    }

    static func dnsServers(_ s: String) -> Issue? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        let parts = t.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        if parts.contains(where: { !looksLikeIP($0) }) {
            return Issue(.warning, "Should be IP address(es), comma-separated (e.g. 1.1.1.1).")
        }
        return nil
    }

    // allowedIPs validator removed 2026-06-11 with the UI field — allowedIPs is
    // pinned to 0.0.0.0/0 (WireGuard cryptokey routing must be full under
    // includeAllNetworks=true) and is no longer user-editable, so there's
    // nothing to validate. looksLikeCIDR is still used by tunnelAddress above.

    /// Приглашения ОК (гостевой вход в звонки Одноклассников).
    ///
    /// Формат каждого — `https://ok.ru/joincall/<token>`, по одному в строке.
    /// Проверка нарочно мягкая: строгий разбор делает Go (parseOKCallLink), и
    /// расхождение двух парсеров означало бы список, который UI считает
    /// правильным, а туннель — нет.
    ///
    /// `required` true (транспорт ОК включён) → отсутствие ХОТЯ БЫ ОДНОЙ
    /// валидной ссылки это .error и Connect заблокирован. Иначе поле
    /// необязательно, и мусор в нём — только .warning.
    ///
    /// 🎯 Считаются именно ВАЛИДНЫЕ строки, а не строки вообще: пул получит
    /// только их (newOKLinkPool отбрасывает остальное), поэтому «5 строк, из
    /// которых 4 мусор» — это одна квота, и обещать пользователю больше нельзя.
    static func okCallLinks(_ multiline: String, required: Bool) -> Issue? {
        let valid = InviteLink.canonicalOKList(multiline)
        if valid.isEmpty {
            let anyText = !multiline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !anyText {
                return required
                    ? Issue(.error, "At least one OK call link is required while the OK transport is on.")
                    : nil
            }
            return Issue(required ? .error : .warning,
                         "No valid OK invite in the list — each line must be https://ok.ru/joincall/<token>.")
        }
        return nil
    }
}

/// Приглашение в звонок — VK-хеш или полная ОК-ссылка.
///
/// Один резолвер на весь Swift-слой: и главный экран, и настройки, и
/// TunnelManager спрашивают здесь, а не каждый по-своему. Уже был случай, когда
/// две реализации одного правила разошлись (stripVkUrl vs серверное
/// представление), и цена — соединение по конфигу, который UI считал валидным.
enum InviteLink {
    /// Хосты ОК, которые принимает Go-сторона (creds_okcalls.go: parseOKCallLink).
    private static let okHosts: Set<String> = ["ok.ru", "www.ok.ru", "m.ok.ru"]
    private static let okPathSegment = "/joincall/"

    /// Канонический вид ОК-ссылки (`https://ok.ru/joincall/<token>`) или nil,
    /// если строка не является приглашением ОК.
    ///
    /// Нормализация нужна как ключ кэша кредов: две ссылки, отличающиеся
    /// utm-метками, должны дать один и тот же ключ, иначе пул сходит за
    /// кредами дважды.
    static func canonicalOK(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'"))
        guard !s.isEmpty else { return nil }

        // Схема — только http/https; без схемы считаем, что строка с хоста.
        //
        // 🚨 Индекс берётся из `s`, а не из его lowercased-копии: String.Index
        // привязан к КОНКРЕТНОЙ строке, и индекс одной строки, применённый к
        // другой, — неопределённое поведение (на практике падение). Регистр
        // снимается уже с выделенной подстроки.
        if let r = s.range(of: "://", options: .caseInsensitive) {
            let scheme = String(s[s.startIndex..<r.lowerBound]).lowercased()
            guard scheme == "http" || scheme == "https" else { return nil }
            s = String(s[r.upperBound...])
        }

        guard let hostEnd = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) else {
            return nil
        }
        var host = String(s[s.startIndex..<hostEnd]).lowercased()
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        if host.hasSuffix(".") { host.removeLast() }
        guard okHosts.contains(host) else { return nil }

        let rest = String(s[hostEnd...])
        guard rest.lowercased().hasPrefix(okPathSegment) else { return nil }
        var token = String(rest.dropFirst(okPathSegment.count))
        if let cut = token.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            token = String(token[..<cut])
        }
        token = token.trimmingCharacters(in: .whitespaces)
        guard isValidToken(token) else { return nil }
        return "https://ok.ru/joincall/" + token
    }

    /// Все валидные ОК-приглашения из многострочного поля: порядок ввода
    /// сохраняется, дубликаты и невалидные строки отбрасываются.
    ///
    /// 🎯 Именно этот список уходит в туннель и именно его размер определяет,
    /// сколько независимых квот аллокаций получит пул. Оставлять в нём мусор
    /// нельзя: Go-пул (newOKLinkPool) всё равно его выбросит, но пользователь
    /// увидел бы «5 ссылок» там, где реально работает 1.
    static func canonicalOKList(_ multiline: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in multiline.split(whereSeparator: { $0.isNewline }) {
            let raw = String(line).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, let canonical = canonicalOK(raw), !seen.contains(canonical) else {
                continue
            }
            seen.insert(canonical)
            out.append(canonical)
        }
        return out
    }

    /// Токен ОК-приглашения: URL-safe сегмент, не короче 4 символов.
    /// Копирует правило Go-стороны (isValidOKCallToken) — расхождение здесь
    /// дало бы ссылку, которую UI пропустил, а туннель отверг.
    private static func isValidToken(_ token: String) -> Bool {
        guard (4...512).contains(token.count) else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~=")
        return token.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// То, что уходит в Go как «ссылка звонка».
    ///
    /// 🚨 Для ОК — ВСЯ ссылка, для VK — последний сегмент. Это не симметрия
    /// ради симметрии: Go различает транспорты именно по виду ссылки
    /// (isOKCallLink), а токен ОК без хоста неотличим от VK-хеша — и запрос
    /// ушёл бы к закрытому анонимному VK-API.
    static func tokenForGo(_ raw: String) -> String {
        if let canonical = canonicalOK(raw) { return canonical }
        // 🚨 VK WorkSpace — ЦЕЛИКОМ, как ОК: Go различает фронт по хосту
        // calls.myteam.mail.ru, а один код ушёл бы в VK как id звонка — и
        // VK ответил бы «anonymous calls are disabled» (тот самый отказ,
        // что видел пользователь при WorkSpace-ссылке).
        if CallListRules.isWorkspaceLink(raw) {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return URL(string: raw)?.lastPathComponent ?? raw
    }
}
