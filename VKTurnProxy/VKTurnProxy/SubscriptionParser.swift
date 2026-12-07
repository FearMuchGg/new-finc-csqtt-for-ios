//
//  SubscriptionParser.swift
//  CSQTT iOS
//
//  Turns whatever a subscription URL answers into a list of servers.
//
//  Three shapes exist in practice:
//
//   1. CSQTT's own endpoints (`/api/sub/<uuid>`, `/<uuid>/json`) — JSON, one
//      object for a client or an array for a group.
//   2. A plain list (or a base64 blob of one) of `csqtt://` / `wdtt://` links —
//      the format most panels use.
//   3. An HTML landing page — turnplus.xyz is one: the page carries a "Серверы
//      и ключи" section with `wdtt://host:ports:password:hash` links, each
//      preceded by its display name.
//
//  The parser is Foundation-only and deterministic: the same bytes always give
//  the same servers, so the merge in ServerStore can rely on `remoteKey`.
//

import Foundation

enum SubscriptionParser {

    /// Метаданные подписки TURNPLUS, которые лежат рядом с серверами.
    ///
    /// 🎯 `credsUrl`/`token`/`credsKey` — ОПЦИОНАЛЬНЫ: панель может отдать
    /// подписку вообще без удалённого минтера (например, при выключенной
    /// выдаче v2), оставив только legacy-поле `hashes`. Это не делает ответ
    /// «не TURNPLUS» — формат распознаётся по структуре профилей.
    struct TurnplusMeta {
        var credsUrl: String
        var token: String
        /// Ключ минтера (Android пишет `credsKey`/`creds_key`); в iOS не
        /// используется, но сохраняется, чтобы не терялся при разборе.
        var credsKey: String = ""
        /// Имя подписки из ответа (`subscriptionName`/`groupName`).
        var name: String = ""
        /// true — панель прислала рабочий адрес минтера.
        var hasRemoteCreds: Bool { !credsUrl.isEmpty }
    }

    /// Достаёт метаданные подписки TURNPLUS из ответа сервиса.
    ///
    /// 🚨 Токен НЕ пишется в логи и НЕ возвращается в UI: вызывающий кладёт
    /// его в Keychain через TurnplusTokenStore. Здесь он только передаётся.
    ///
    /// 🎯 Главное правило: наличие `credsUrl`/`credsToken` НЕ является условием
    /// распознавания TURNPLUS. Формат определяется по структуре ответа, а
    /// минтер — необязательная деталь. Иначе подписка без v2-выдачи читалась
    /// как «обычная», UI терял блок кредов, а движок шёл по мёртвой ссылке.
    static func turnplusMeta(_ data: Data) -> TurnplusMeta? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        // Профили лежат либо в корневом объекте, либо корневым массивом.
        let root: [String: Any]
        let profiles: [[String: Any]]
        if let dict = object as? [String: Any] {
            if let list = dict["profiles"] as? [[String: Any]] { profiles = list; root = dict }
            else if let list = dict["servers"] as? [[String: Any]] { profiles = list; root = dict }
            else { return nil }
        } else if let array = object as? [[String: Any]] {
            // Корневой массив профилей — метаданных в корне нет.
            profiles = array
            root = [:]
        } else {
            return nil
        }
        // 🎯 Признак TURNPLUS — структура профиля: peer (адрес+порт) и пароль.
        // Всё остальное (credsUrl, hashes, csqtt-флаг) вторично.
        // 🚨 Исключаем csqtt-профили (явный флаг csqtt: true или csqttGeneration).
        let wdttProfiles = profiles.filter { profile in
            (profile["csqtt"] as? Bool) != true && string(profile, ["csqttGeneration", "csqtt_generation"]) == nil
        }
        let hasWdttProfile = wdttProfiles.contains { profile in
            string(profile, ["peer"]) != nil && string(profile, ["password", "pass"]) != nil
        }
        guard hasWdttProfile else { return nil }

        // 🎯 Дополнительный признак TURNPLUS: подписка должна иметь либо
        // минтер, либо legacy-хеши (ok.ru/joincall), либо workersPerHash, либо
        // имя с "turnplus". Иначе это обычная WDTT-подписка панели, и помечать
        // её TURNPLUS нельзя — иначе UI покажет кнопки кредов, а движок пойдёт
        // минтить через VK Teams без нужды (и заблокирует добавление второй
        // обычной подписки проверкой «одна TURNPLUS»).
        let hasRemoteCreds = wdttProfiles.contains { profile in
            string(profile, ["credsUrl", "credsurl", "creds_url", "creds"]) != nil
        } || root["credsUrl"] != nil || root["credsurl"] != nil || root["creds_url"] != nil || root["creds"] != nil
        let hasOkHashes = wdttProfiles.contains { profile in
            let h = string(profile, ["hashes", "vkHashes"]) ?? ""
            return h.contains("ok.ru/joincall") || h.contains("ok.ru/join")
        }
        let hasWorkers = wdttProfiles.contains { profile in
            (profile["workersPerHash"] as? Int) != nil || (profile["workers_per_hash"] as? Int) != nil
        }
        let nameLower = (string(root, ["subscriptionName", "groupName", "name"]) ?? "").lowercased()
        let hasTurnplusName = nameLower.contains("turnplus")
        guard hasRemoteCreds || hasOkHashes || hasWorkers || hasTurnplusName else { return nil }

        // Метаданные минтера ищем в ДВУХ местах: сначала в корне ответа, затем
        // в первом профиле (исторический формат клал их туда).
        let first = wdttProfiles.first ?? [:]
        func pick(_ keys: [String]) -> String {
            string(root, keys) ?? string(first, keys) ?? ""
        }
        return TurnplusMeta(
            credsUrl: pick(["credsUrl", "credsurl", "creds_url", "creds"]),
            token: pick(["credsToken", "credstoken", "creds_token"]),
            credsKey: pick(["credsKey", "credskey", "creds_key"]),
            name: string(root, ["subscriptionName", "groupName", "name"]) ?? "")
    }

    static func parse(data: Data,
                      contentType: String?,
                      baseURL: URL) throws -> [SubscriptionServer] {
        let ct = (contentType ?? "").lowercased()

        if ct.contains("json") || looksLikeJSON(data) {
            if let servers = try? parseJSON(data), !servers.isEmpty {
                return dedupe(servers)
            }
        }

        if let text = String(data: data, encoding: .utf8) {
            // HTML FIRST: a page carries display names ("Швеция #1") next to
            // each link. Trying the generic text pass first would return the
            // same links named by host and never reach the nicer names.
            let looksHTML = ct.contains("html")
                || text.contains("<html") || text.contains("<div")
            if looksHTML {
                let fromHTML = parseHTML(text)
                if !fromHTML.isEmpty { return dedupe(fromHTML) }
            }

            let direct = parseText(text)
            if !direct.isEmpty { return dedupe(direct) }

            if let decoded = decodeBase64(text),
               let plain = String(data: decoded, encoding: .utf8) {
                let fromBase64 = parseText(plain)
                if !fromBase64.isEmpty { return dedupe(fromBase64) }
            }

            let fromHTML = parseHTML(text)
            if !fromHTML.isEmpty { return dedupe(fromHTML) }
        }

        // Some panels answer a raw base64 body without a text content type.
        if let decoded = decodeBase64(data.base64EncodedString()),
           let plain = String(data: decoded, encoding: .utf8) {
            let servers = parseText(plain)
            if !servers.isEmpty { return dedupe(servers) }
        }

        throw SubscriptionError.malformed("no server links found at \(baseURL.host ?? "the subscription")")
    }

    // MARK: - JSON

    private static func looksLikeJSON(_ data: Data) -> Bool {
        guard let first = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).first else { return false }
        return first == "{" || first == "["
    }

    private static func parseJSON(_ data: Data) throws -> [SubscriptionServer] {
        let object = try JSONSerialization.jsonObject(with: data)
        return servers(fromJSON: object)
    }

    private static func servers(fromJSON object: Any) -> [SubscriptionServer] {
        if let string = object as? String { return parseText(string) }
        if let array = object as? [Any] { return array.flatMap { servers(fromJSON: $0) } }
        guard let dict = object as? [String: Any] else { return [] }

        // TURNPLUS (и его Android-собрат) отвечает JSON-документом:
        //   { "subscriptionName": …, "profiles": [
        //       { "name", "peer", "pass"/"password", "vkHashes"/"hashes",
        //         "workers", "port"/"listenPort", "raw", "direct",
        //         "credsUrl", "credsToken", "credsKey" } ] }
        //
        // 🚨 `hashes` теперь ОПЦИОНАЛЬНЫ: старые ссылки на звонки ОК из
        // подписки убраны, креды отдаёт минтер, а хеш нужен только режиму
        // «свои данные». Жёсткое требование хеша отбрасывало каждый профиль —
        // именно так серверы подписки и «перестали парситься».
        for key in ["profiles", "servers"] {
            guard let list = dict[key] as? [[String: Any]] else { continue }
            let parsed = list.compactMap { profile -> SubscriptionServer? in
                guard let peerRaw = string(profile, ["peer"]) else { return nil }
                // 🎯 Порт: новый формат кладёт его в `peer` (рандомные порты у
                // серверов), но если его там нет — берём dtls_port/server_port,
                // иначе 56000. Так делает Android: explicitPeerPort(peer) ?: 56000.
                // Требовать двоеточие в peer нельзя: профиль без порта тогда
                // молча отбрасывался бы, хотя сервер рабочий.
                let peer: String
                if peerRaw.contains(":") {
                    peer = peerRaw
                } else {
                    let dtls = intField(profile, ["dtls_port", "server_port", "dtlsPort"], 56000)
                    peer = "\(peerRaw):\(dtls)"
                }
                guard let password = string(profile, ["password", "pass"]),
                      !password.isEmpty
                else { return nil }
                let hashes = hashesField(profile, ["hashes", "vkHashes"])
                let listen = intField(profile, ["listenPort", "port"], 9000)
                let name = string(profile, ["name", "displayName"]) ?? host(from: peer)
                // 🎯 csqtt-профиль. Признак — ТОЛЬКО явный флаг `csqtt: true`
                // (или поколение в явном поле csqttGeneration/csqtt_generation).
                // Поле `version`/`generation` само по себе признаком быть не
                // может: сервис может положить туда версию подписки, и тогда
                // все серверы молча стали бы csqtt.
                //
                // Почему это нужно: JSON-профиль даёт только peer и password,
                // без режима. Без этой ветки csqtt-сервер собрался бы как
                // `wdtt://` → WRAP-A и не подключился бы.
                let generationText = string(profile, ["csqttGeneration", "csqtt_generation"])
                let explicitCsqtt = (profile["csqtt"] as? Bool) == true
                if explicitCsqtt || generationText != nil {
                    guard let (csqttHost, csqttPort) = splitHostPort(peer) else { return nil }
                    var comps = URLComponents()
                    comps.scheme = "csqtt"
                    comps.host = "connect"
                    var items = [
                        URLQueryItem(name: "v", value: "2"),
                        URLQueryItem(name: "host", value: csqttHost),
                        URLQueryItem(name: "peer", value: String(csqttPort)),
                        URLQueryItem(name: "password", value: password),
                    ]
                    if let g = generationText, CsqttGeneration.isKnown(g) {
                        items.append(URLQueryItem(name: "generation", value: g))
                    }
                    if let device = string(profile, ["device", "csqttDevice", "csqtt_device"]) {
                        items.append(URLQueryItem(name: "device", value: device))
                    }
                    comps.queryItems = items
                    guard let link = comps.string else { return nil }
                    return SubscriptionServer(name: name, link: link)
                }
                // wdtt://host:dtlsPort:wgPort:localPeerPort:password:hashes —
                // порт уже внутри peer (новый формат отдаёт рандомные порты),
                // wgPort и localPeerPort разбор игнорирует. Пустой хвост хешей
                // допустим: parseWdttLink больше не требует VK-хеш.
                let link = "wdtt://\(peer):0:\(listen):\(password):\(hashes)"
                return SubscriptionServer(name: name, link: link)
            }
            if !parsed.isEmpty { return parsed }
        }

        for key in ["servers", "data", "items", "list"] {
            if let array = dict[key] as? [Any] {
                let nested = array.flatMap { servers(fromJSON: $0) }
                if !nested.isEmpty { return nested }
            }
        }
        if let link = dict["link"] as? String, !link.isEmpty {
            let rawName = (dict["name"] as? String) ?? ""
            return [SubscriptionServer(name: rawName.isEmpty ? host(from: link) : rawName, link: link)]
        }
        return []
    }

    // MARK: - Алиасы полей подписки

    /// Первое непустое строковое значение по списку ключей-алиасов.
    ///
    /// 🚨 Новый формат подписки пишет поля по-разному (`password`/`pass`,
    /// `vkHashes`/`hashes`, `credsurl`/`credsUrl`), поэтому разбор идёт через
    /// списки имён, а не через жёсткий ключ.
    private static func string(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            guard let raw = dict[key] as? String else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Целое число по списку ключей-алиасов (числом или строкой).
    private static func intField(_ dict: [String: Any], _ keys: [String], _ fallback: Int) -> Int {
        for key in keys {
            if let n = dict[key] as? Int { return n }
            if let s = dict[key] as? String, let n = Int(s) { return n }
        }
        return fallback
    }

    /// Хеши в любом виде: строка (через запятую) или массив; пусто допустимо.
    private static func hashesField(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let s = dict[key] as? String {
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let list = dict[key] as? [String] {
                return list.joined(separator: ",")
            }
        }
        return ""
    }

    /// `host:port` → (host, port); IPv6 в скобках тоже поддерживается.
    private static func splitHostPort(_ peer: String) -> (String, Int)? {
        let trimmed = peer.trimmingCharacters(in: .whitespaces)
        let hostPart: String
        let portPart: String
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            hostPart = String(trimmed[trimmed.startIndex...close])
            let after = trimmed[trimmed.index(after: close)...]
            guard after.hasPrefix(":") else { return nil }
            portPart = String(after.dropFirst())
        } else {
            guard let colon = trimmed.lastIndex(of: ":") else { return nil }
            hostPart = String(trimmed[..<colon])
            portPart = String(trimmed[trimmed.index(after: colon)...])
        }
        guard !hostPart.isEmpty, let port = Int(portPart), (1...65535).contains(port) else { return nil }
        return (hostPart, port)
    }

    // MARK: - Text / HTML

    /// Схемы, которые встречаются в подписках: `qwdtt://config?…` — новый
    /// формат TURNPLUS, `wdtt://` — его legacy-вид, `csqtt://` — серверы
    /// csqtt (2.1.9 и 2.5), плюс совместимые схемы старых панелей.
    private static let linkPattern = #"(?i)(qwdtt|wdtt|csqtt|vkturnproxy|freeturn)://[^\s"'<>\\]+"#

    private static func parseText(_ text: String) -> [SubscriptionServer] {
        extractLinks(text).map { SubscriptionServer(name: host(from: $0), link: $0) }
    }

    private static func parseHTML(_ html: String) -> [SubscriptionServer] {
        let decoded = html.replacingOccurrences(of: "&amp;", with: "&")
        guard let regex = try? NSRegularExpression(pattern: linkPattern) else { return [] }
        let ns = decoded as NSString
        let matches = regex.matches(in: decoded, range: NSRange(location: 0, length: ns.length))
        var out: [SubscriptionServer] = []
        for match in matches {
            let link = cleanLink(ns.substring(with: match.range))
            guard !link.isEmpty else { continue }
            let name = name(before: match.range.location, in: decoded) ?? host(from: link)
            out.append(SubscriptionServer(name: name, link: link))
        }
        return out
    }

    static func extractLinks(_ text: String) -> [String] {
        let decoded = text.replacingOccurrences(of: "&amp;", with: "&")
        guard let regex = try? NSRegularExpression(pattern: linkPattern) else { return [] }
        let ns = decoded as NSString
        return regex.matches(in: decoded, range: NSRange(location: 0, length: ns.length))
            .map { cleanLink(ns.substring(with: $0.range)) }
            .filter { !$0.isEmpty }
    }

    private static func cleanLink(_ raw: String) -> String {
        var link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = link.last, ".,);]}\"'".contains(last) {
            link.removeLast()
        }
        return link
    }

    /// The display name turnplus puts in a `<div>` right before each link.
    /// The nearest `>text<` is often the "Копировать" button, so known chrome
    /// words are skipped and the search continues backwards.
    private static func name(before location: Int, in text: String) -> String? {
        let ns = text as NSString
        let start = max(0, location - 800)
        guard location > start else { return nil }
        let prefix = ns.substring(with: NSRange(location: start, length: location - start))
        guard let regex = try? NSRegularExpression(pattern: #">([^<>]{2,60})<"#) else { return nil }
        let matches = regex.matches(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length))
        let junk: Set<String> = [
            "Копировать", "Скопировать", "Серверы и ключи", "Ссылка подписки",
            "Скачать", "Подписка", "Тариф", "Трафик", "Устройства", "Как подключить",
            "Android", "iPhone", "ПК", "Работает", "Скопировать QR-код",
        ]
        for match in matches.reversed() {
            let candidate = (prefix as NSString)
                .substring(with: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty || junk.contains(candidate) { continue }
            if candidate.contains("://") || candidate.count > 50 { continue }
            return candidate
        }
        return nil
    }

    private static func host(from link: String) -> String {
        if let url = URL(string: link), let host = url.host, !host.isEmpty { return host }
        guard let schemeEnd = link.range(of: "://") else { return link }
        let rest = link[schemeEnd.upperBound...]
        return String(rest.split(separator: ":").first ?? "Server")
    }

    private static func decodeBase64(_ raw: String) -> Data? {
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard !cleaned.isEmpty else { return nil }
        var padded = cleaned
        while padded.count % 4 != 0 { padded += "=" }
        return Data(base64Encoded: padded)
    }

    private static func dedupe(_ servers: [SubscriptionServer]) -> [SubscriptionServer] {
        var seen = Set<String>()
        var out: [SubscriptionServer] = []
        for server in servers where seen.insert(server.remoteKey).inserted {
            out.append(server)
        }
        return out
    }
}
