//
//  Subscription.swift
//  CSQTT iOS
//
//  The model of one subscription: where it lives, when it was last refreshed,
//  and what went wrong last time. The SERVERS it produced are ordinary
//  ServerProfile values with `subscriptionId` set — they live in ServerStore
//  with everything else, so connect(), the picker and the tunnel need no new
//  code paths.
//
//  The URL is a bearer token (anyone holding it can pull the keys), so it is
//  never logged and is masked in the UI. It is stored in UserDefaults for now;
//  moving it to the Keychain is a separate change because the app must stay
//  readable before first unlock only in the ways it already is.
//

import Foundation
import Security

struct Subscription: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String = ""
    var url: String = ""
    var lastUpdated: Date? = nil
    var lastError: String? = nil
    var enabled: Bool = true

    // MARK: - TURNPLUS (единственный формат, который выдаёт готовые креды)
    //
    // Поля ниже заполняются парсером для подписки TURNPLUS и пусты для
    // обычных списков серверов. `kind == "turnplus"` — признак, по которому
    // UI показывает раздел TURNPLUS и разрешает запрос кредов.

    /// "turnplus" для подписки TURNPLUS, nil для обычной.
    var kind: String? = nil

    /// Адрес сервиса кредов из самой подписки (обычно …/creds/v1/creds).
    /// НЕ токен: токен живёт в Keychain (TurnplusTokenStore).
    var credsUrl: String? = nil

    /// Ключ минтера (Android пишет `credsKey`/`creds_key`). В iOS не
    /// используется напрямую, но хранится рядом с credsUrl/credsToken, чтобы
    /// при обновлении подписки тройка не распадалась (документ §3).
    var credsKey: String? = nil

    // 🚨 Полей комнаты Cups.online здесь больше нет (cupsRoom / credsTransport /
    // cupsScope / primaryFetched): канал так и не был подключён, и UI держал
    // переключатель, который мог ответить только «не подключено». Креды
    // TURNPLUS берутся прямым запросом к credsUrl с токеном из Keychain.
    // Старые сохранения с этими ключами читаются как обычно: Codable
    // игнорирует незнакомые поля.

    var isTurnplus: Bool { kind == Turnplus.kind }

    /// THE device identity for this whole subscription. Every server it
    /// produces carries this value, so a provider that binds an account to one
    /// device sees one device even when the subscription lists five servers.
    /// Optional so a store written before the field existed decodes.
    var deviceID: String? = nil

    /// Connections ("conn") applied to EVERY server this subscription
    /// produces. `nil` is the "Auto" state: the subscription does not touch a
    /// server's own value (the profile default, or whatever the panel's link
    /// carried), so importing a subscription never silently rewrites a number
    /// the user set elsewhere. A number here wins on every refresh, which is
    /// what a provider that ships one link per server expects: the person
    /// tunes connections once, for the whole subscription.
    ///
    /// Stored on the SUBSCRIPTION, not on each profile, for the same reason
    /// `deviceID` is: a refresh replaces the profiles, and a per-profile value
    /// would be lost the next time the subscription is pulled.
    var numConnections: Int? = nil

    /// Число подключений, заданное пользователем для КОНКРЕТНОГО сервера
    /// подписки. Ключ — `remoteKey` (нормализованная ссылка). Хранится на
    /// подписке, потому что обновление пересоздаёт профили, и значение,
    /// записанное только в профиль, исчезло бы при первом же refresh.
    var connOverrides: [String: Int]? = nil

    /// Nil — «Авто»: сервер остаётся со своим значением.
    func connections(for remoteKey: String) -> Int? {
        connOverrides?[remoteKey]
    }

    var shortIdentity: String {
        String((deviceID ?? "").prefix(8))
    }

    /// Host shown in the UI — never the full URL, which carries the token.
    var hostLabel: String {
        guard let host = URL(string: url)?.host else { return "—" }
        return host
    }

    var isStale: Bool {
        guard let lastUpdated else { return true }
        return Date().timeIntervalSince(lastUpdated) > 6 * 60 * 60
    }

    var ageLabel: String {
        guard let lastUpdated else { return "never" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: lastUpdated, relativeTo: Date())
    }
}

/// One parsed server from a subscription, before it becomes a ServerProfile.
struct SubscriptionServer: Equatable {
    var name: String
    var link: String
    /// Stable identity inside the subscription: the normalized link. A provider
    /// that re-issues the same server with a new password IS a new server —
    /// merging it with the old one would silently rewrite a live profile.
    var remoteKey: String

    init(name: String, link: String) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.link = link.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remoteKey = Self.remoteKey(for: link)
    }

    static func remoteKey(for link: String) -> String {
        link.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum SubscriptionError: LocalizedError {
    case badURL
    case insecureURL
    case http(Int)
    case empty
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "The subscription link is not a valid URL."
        case .insecureURL: return "The subscription must use HTTPS."
        case .http(let code): return "The subscription server answered HTTP \(code)."
        case .empty: return "The subscription contains no servers."
        case .malformed(let why): return "The subscription could not be read: \(why)"
        }
    }
}

// MARK: - TURNPLUS format

enum Turnplus {
    /// Значение `Subscription.kind` для подписки TURNPLUS.
    static let kind = "turnplus"

    /// Ключ UserDefaults: источник кредов на главном экране.
    /// "turnplus" — из подписки, "own" — свои данные (VK/OK + свои звонки).
    static let sourceKey = "credsSource"
    static let sourceTurnplus = "turnplus"
    static let sourceOwn = "own"
}

/// Один сервер из подписки TURNPLUS (поле `profiles[]`).
struct TurnplusProfile: Equatable {
    var name: String
    var peer: String          // host:port
    var password: String
    var hashes: [String]      // ссылки на звонки; для TURNPLUS это ОК
    var workersPerHash: Int
    var listenPort: Int
}

/// Одна пара TURN-кредов из ответа сервиса.
struct TurnplusCred: Codable, Equatable {
    var u: String             // username, "<exp>:<id>"
    var p: String             // credential
    var urls: [String]        // turn:host:port
    var exp: Int64            // Unix, срок
    /// Ссылка на звонок, к которому относятся креды (`ok.ru/joincall/…`).
    ///
    /// Приходит ТОЛЬКО от VK Teams fallback (поле `join_link`): минтер отдаёт
    /// креды уже готовыми и ссылку не возвращает. Хранится рядом с кредами,
    /// потому что живёт и умирает вместе с ними: пока звонок жив, по этой
    /// ссылке можно перезапросить креды; когда он завершён — нужен новый.
    var join: String? = nil

    var addresses: [String] {
        urls.map { url in
            let clean = url.split(separator: "?").first.map(String.init) ?? url
            return clean.replacingOccurrences(of: "turn:", with: "")
                        .replacingOccurrences(of: "turns:", with: "")
        }.filter { !$0.isEmpty }
    }
}

/// Ответ `GET …/creds/v1/creds`.
struct TurnplusCredsFile: Codable {
    var version: Int?
    var generated_at: Int64?
    var hashes: [String: TurnplusCred]
}

/// Кэш кредов подписки: общий для всех её серверов и переживающий перезапуск.
///
/// 🚨 Лежит в App Group, чтобы расширение и приложение видели один набор;
/// 🚨 НЕ попадает в бэкап и НЕ логируется: это доступ к трафику.
struct TurnplusCredsCache: Codable {
    var version: Int = 1
    var subscriptionID: UUID?
    var source: String            // "direct" (единственный путь запроса кредов)
    var fetchedAt: Int64
    var creds: [String: TurnplusCred]

    /// Самая ранняя точка истечения среди кредов — то, что UI показывает
    /// строкой «действительны до…».
    var earliestExpiry: Int64? {
        creds.values.map(\.exp).min()
    }

    /// Сколько секунд осталось до истечения самого раннего креда.
    var remaining: TimeInterval? {
        guard let exp = earliestExpiry else { return nil }
        return Double(exp) - Date().timeIntervalSince1970
    }

    /// Есть ли хотя бы один кред с адресом релея.
    ///
    /// 🚨 Без этой проверки набор с пустыми `urls` выглядел бы годным (срок
    /// есть), гейт Connect пропустил бы его, а `writeTurnplusPool` молча ничего
    /// не записал бы — и пул пошёл бы минтить креды старым путём. Срок без
    /// адреса — это не кред, а строка.
    var hasAddressableCred: Bool {
        creds.values.contains { !$0.addresses.isEmpty }
    }

    /// Запас, при котором креды ещё МОЖНО отдать туннелю.
    ///
    /// Три минуты, а не одна: iOS может выгрузить расширение и поднять его
    /// заново (jetsam, смена сети, блокировка экрана), и старту пула нужно
    /// время — до тридцати соединений, DNS-relay, DTLS. Минута оставляла окно,
    /// в котором кред истекал прямо во время установки.
    static let usableMargin: TimeInterval = 180

    /// Порог «пора получить новые креды» — 30 минут остатка.
    ///
    /// 🎯 Число взято из android-open (`vkTeamsBgFallbackThreshold = 30 min`):
    /// там это остаток, ниже которого креды считаются «на исходе».
    ///
    /// 🍎 Специфика iOS, под которую оно подогнано:
    ///  1. Фонового опроса раз в 5 минут здесь нет и быть не должно:
    ///     приложение подписывается сторонним сертификатом, его может выгрузить
    ///     система или отозвать подпись, а фоновый таймер будил бы сеть ради
    ///     восьми пар строк. Триггер поэтому привязан к точкам входа —
    ///     Connect, «Update subscription», «Request credentials».
    ///  2. Минус в том, что между запусками креды не обновляются. 30 минут —
    ///     запас как раз на это: если человек открыл приложение и сразу нажал
    ///     Connect, креды не должны оказаться «на последней минуте».
    ///  3. Каждый запрос стоит ресурса на стороне сервиса (новый звонок при
    ///     fallback), поэтому порог не опускается: частые переподключения не
    ///     должны превращаться в очередь запросов.
    static let refreshMargin: TimeInterval = 30 * 60

    /// Креды годны прямо сейчас.
    var isUsable: Bool {
        // Срок есть И хотя бы один кред имеет адрес релея: набор без адресов
        // бесполезен, даже если формально не истёк.
        guard hasAddressableCred, let remaining else { return false }
        return remaining > Self.usableMargin
    }

    /// Креды пора обновить: истекли, срок неизвестен или остаток меньше
    /// `refreshMargin`. Отдельно от `isUsable`, потому что «можно
    /// использовать» и «стоит обновить заранее» — разные вопросы: при остатке
    /// в 20 минут кредом ещё можно ходить, но начинать с него новую сессию
    /// уже не стоит.
    var needsRefresh: Bool {
        guard let remaining else { return true }
        return remaining < Self.refreshMargin
    }

    /// Порог «устаревший набор для автообновления при входе» — 15 минут с момента
    /// загрузки. Свежий по сроку (expiry) набор может лежать часами, но релеи в
    /// нём могут быть мёртвыми — при входе мы всё равно тянем свежий пул, если
    /// набор старше этого порога, чтобы не оставлять устаревший кэш.
    static let autoRefreshMaxAge: TimeInterval = 15 * 60

    /// Набор устарел для автообновления при входе: нет кэша, чужая подписка
    /// или загружен больше `autoRefreshMaxAge` назад.
    var isStaleForAutoRefresh: Bool {
        let age = Date().timeIntervalSince1970 - Double(fetchedAt)
        return age > Self.autoRefreshMaxAge
    }

    static var fileURL: URL? {
        AppGroup.containerURL?.appendingPathComponent("turnplus-creds.json")
    }

    static func load() -> TurnplusCredsCache? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TurnplusCredsCache.self, from: data)
    }

    func save() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Токен подписки TURNPLUS — в Keychain, как cookie VK/OK.
///
/// 🚨 Ссылка подписки и токен — это ключ ко всему трафику: они не пишутся ни
/// в UserDefaults, ни в бэкап, ни в лог. Хранилище по образцу VKCookieStore.
/// Запрос и применение кредов TURNPLUS.
///
/// Один запрос отдаёт набор на все серверы подписки — креды привязаны к
/// звонкам/релеям, а не к серверам, поэтому кэш общий.
/// Сериализатор запросов кредов TURNPLUS.
///
/// 🚨 Один запрос обслуживает всех, кто попросил в этот момент: ожидающие
/// получают тот же результат, а не второй запрос. Без него вход в приложение,
/// нажатый Connect и «Update subscription» могли сходить к сервису трижды —
/// тройной расход и три записи пула подряд, между которыми пул успевает
/// увидеть новый набор посреди старта.
actor TurnplusRefreshGate {
    static let shared = TurnplusRefreshGate()
    private var task: Task<TurnplusCredsCache, Error>?

    func run(_ start: @escaping () async throws -> TurnplusCredsCache) async throws -> TurnplusCredsCache {
        if let task { return try await task.value }
        let t = Task { try await start() }
        task = t
        defer { task = nil }
        return try await t.value
    }
}

enum TurnplusCredsService {

    enum Failure: LocalizedError {
        case noToken
        case noCredsURL
        case http(Int)
        case badBody
        /// Автономный fallback VK Teams не удался: минтер недоступен, а гостевая
        /// сессия вернула ошибку. Это отдельный случай, чтобы UI не смешивал
        /// «подписка отозвана» и «канал VK Teams не работает».
        case fallback(String)

        var errorDescription: String? {
            switch self {
            case .noToken: return "Токен подписки не найден или недоступен в Keychain. Удалите и добавьте подписку заново."
            case .noCredsURL: return "В подписке нет адреса сервиса кредов."
            case .http(let code): return "Сервис кредов ответил HTTP \(code)."
            case .badBody: return "Ответ сервиса кредов не разбирается."
            case .fallback(let reason): return "Сервис кредов недоступен, VK Teams тоже: \(reason)"
            }
        }
    }

    /// Разрешён ли автономный fallback VK Teams для этой ошибки минтера.
    ///
    /// 🎯 Инварианты из android-open (`isAutonomousFallbackAllowed`):
    ///  401/403/404/400 — подписка отозвана или неверна, fallback не поможет
    ///  и только создаст лишний звонок;
    ///  `bad payload` — ответ минтера не разобрался, локальная добыча не поможет;
    ///  всё сетевое (TLS, таймаут, обрыв, 5xx, 429) — разрешено.
    ///
    /// 🍎 Специфика iOS: `.noCredsURL` — НЕ ошибка подписки, а её штатное
    /// состояние, когда панель отдала JSON без выдачи v2 (только legacy
    /// `hashes`). Удалённого минтера просто нет, и единственный источник
    /// кредов здесь — локальная добыча через VK Teams. Отказ от fallback
    /// оставлял бы кнопку «Request credentials» нерабочей.
    static func allowsVKTeamsFallback(_ error: Error) -> Bool {
        if let failure = error as? Failure {
            switch failure {
            case .noToken, .badBody:
                return false
            // Нет адреса минтера — работаем локально: VK Teams умеет добыть
            // креды без панели. Это и есть режим «локальных автокредов».
            case .noCredsURL:
                return true
            case .http(let code):
                return !(code == 400 || code == 401 || code == 403 || code == 404)
            case .fallback:
                return false
            }
        }
        // URLError и прочие сетевые сбои — разрешены.
        return true
    }

    /// Прямой запрос к `credsUrl` с токеном из Keychain.
    ///
    /// Токен идёт и заголовком, и параметром: сервис принимает оба способа,
    /// а заголовок надёжнее в сетях, где query режут по сигнатурам.
    static func fetchDirect(subscription: Subscription) async throws -> TurnplusCredsCache {
        guard let token = TurnplusTokenStore.load(), !token.isEmpty else { throw Failure.noToken }
        guard let raw = subscription.credsUrl, var comps = URLComponents(string: raw),
              comps.url != nil else { throw Failure.noCredsURL }
        comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { throw Failure.noCredsURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.badBody }
        guard (200..<300).contains(http.statusCode) else { throw Failure.http(http.statusCode) }
        guard let file = try? JSONDecoder().decode(TurnplusCredsFile.self, from: data),
              !file.hashes.isEmpty else { throw Failure.badBody }

        let now = Int64(Date().timeIntervalSince1970)
        let cache = TurnplusCredsCache(
            version: 1,
            subscriptionID: subscription.id,
            source: "direct",
            fetchedAt: now,
            creds: file.hashes)
        SharedLogger.shared.log("[AppDebug] TURNPLUS: получено \(file.hashes.count) кредов напрямую"
            + (file.generated_at.map { ", generated_at=\($0)" } ?? ""))
        return cache
    }

    /// Нужны ли новые креды: нет кэша, он от другой подписки или истёк.
    ///
    /// 🎯 Главный паттерн обновления: «Обновить подписку» НЕ означает
    /// «перезапросить креды». Пока креды свежие, запрос к минтеру тратил бы
    /// квоту и создавал новый звонок на ровном месте.
    static func needsCreds(_ cache: TurnplusCredsCache?, subscriptionID: UUID) -> Bool {
        guard let cache, cache.subscriptionID == subscriptionID else { return true }
        // 🎯 Обновляем заранее (остаток < refreshMargin), а не в последние
        // пять минут: кред, которому жить меньше получаса, всё ещё рабочий,
        // но начинать с ним туннель — значит гарантированно упереться в его
        // истечение на первой же смене слота.
        return cache.needsRefresh
    }

    /// Нужно ли обновлять набор при входе в приложение: нет кэша, чужая
    /// подписка, истечение срока или набор старше autoRefreshMaxAge (устаревший
    /// пул релеев). В отличие от needsCreds, срабатывает и по возрасту кэша,
    /// а не только по сроку кредов — чтобы автоматика тянула свежий пул, а не
    /// держала старый.
    static func needsAutoRefresh(_ cache: TurnplusCredsCache?, subscriptionID: UUID) -> Bool {
        guard let cache, cache.subscriptionID == subscriptionID else { return true }
        if cache.needsRefresh { return true }
        return cache.isStaleForAutoRefresh
    }

    /// Метка последней НЕУДАЧНОЙ попытки (UserDefaults — переживает перезапуск).
    private static let failureKey = "turnplusCredsFailureAt"

    /// Пауза между попытками после неудачи.
    static let failureCooldown: TimeInterval = 60

    /// Сколько секунд назад провалилась последняя попытка (nil — не было).
    static var lastFailureAge: TimeInterval? {
        let ts = UserDefaults.standard.double(forKey: failureKey)
        guard ts > 0 else { return nil }
        return Date().timeIntervalSince1970 - ts
    }

    static var lastFailureStamp: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: failureKey)
            guard ts > 0 else { return nil }
            return Date(timeIntervalSince1970: ts)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: failureKey)
            } else {
                UserDefaults.standard.removeObject(forKey: failureKey)
            }
        }
    }

    /// Обновляет креды, только если это действительно нужно (или просили явно).
    ///
    /// 🚨 Один запрос за раз и кулдаун после неудачи — см. TurnplusRefreshGate
    /// и lastFailureAge. Серия переподключений в последние полчаса не должна
    /// превращаться в серию запросов к сервису.
    @discardableResult
    static func refresh(subscription: Subscription, forceCreds: Bool) async throws -> TurnplusCredsCache? {
        if !forceCreds,
           let cache = TurnplusCredsCache.load(),
           !needsCreds(cache, subscriptionID: subscription.id) {
            SharedLogger.shared.log("[AppDebug] TURNPLUS: креды свежие — обновление не требуется")
            return nil
        }
        // Кулдаун применяем ТОЛЬКО когда в кэше есть годный набор: иначе
        // подключаться будет нечем, и отказ от попытки лишь ухудшит дело.
        if let age = lastFailureAge, age < failureCooldown,
           TurnplusCredsCache.load()?.isUsable == true {
            SharedLogger.shared.log("[AppDebug] TURNPLUS: прошлая попытка провалилась \(Int(age)) с назад — работаю на годном кэше")
            return nil
        }
        do {
            let cache = try await TurnplusRefreshGate.shared.run {
                try await fetchDirect(subscription: subscription)
            }
            lastFailureStamp = nil
            apply(cache)
            return cache
        } catch {
            lastFailureStamp = Date()
            // 🎯 Паритет с Android: минтер недоступен (не 401/403/404/400) —
            // пробуем автономный VK Teams. Go пишет набор сразу в оба файла
            // пула, поэтому пулу креды доступны; кэш подписки не трогаем, он
            // остаётся прежним. Возвращаем nil: «свежего набора подписки нет».
            guard allowsVKTeamsFallback(error) else { throw error }
            SharedLogger.shared.log("[AppDebug] TURNPLUS: минтер недоступен (\(error.localizedDescription)) — пробую VK Teams")
            switch await VKTeamsProbe.run() {
            case .ok, .okNotApplied:
                // 🎯 Записать полученные креды в кэш подписки, чтобы следующий
                // Connect не просил VK Teams снова. Go уже положил их в
                // creds-pool.json; мы читаем оттуда и сохраняем в
                // turnplus-creds.json (кэш подписки).
                // 🚨 НЕ вызываем apply(): он перезаписал бы creds-pool.json и
                // сбросил бы last_used_at/used_on, что ускорит 486-ошибки.
                if let poolURL = CredCache.cacheURL,
                   let poolData = try? Data(contentsOf: poolURL),
                   let poolFile = try? JSONDecoder().decode(CredCacheFile.self, from: poolData),
                   !poolFile.creds.isEmpty,
                   CredCache.fileIsForMode(poolFile, useCookieAuth: false) {
                    var subCreds: [String: TurnplusCred] = [:]
                    for entry in poolFile.creds {
                        let key = "vkteams-\(entry.slot)"
                        let parts = entry.username.split(separator: ":").map(String.init)
                        let exp: Int64
                        if parts.count >= 2, let expNum = Int64(parts[0]) {
                            exp = expNum
                        } else if let mark = VKTeamsFallbackMark.load(), let markExp = mark.expires_at {
                            exp = markExp
                        } else {
                            exp = Int64(Date().timeIntervalSince1970) + 8 * 3600
                        }
                        let urls = (entry.addresses ?? []).map { "turn:\($0)" }
                        subCreds[key] = TurnplusCred(
                            u: entry.username,
                            p: entry.password,
                            urls: urls,
                            exp: exp,
                            join: nil
                        )
                    }
                    let cache = TurnplusCredsCache(
                        version: 1,
                        subscriptionID: subscription.id,
                        source: "vkteams",
                        fetchedAt: Int64(Date().timeIntervalSince1970),
                        creds: subCreds
                    )
                    cache.save()
                    lastFailureStamp = nil
                    SharedLogger.shared.log("[AppDebug] TURNPLUS: кэш подписки обновлён из VK Teams (\(subCreds.count) кредов)")
                }
                return nil
            case .failed(let reason):
                throw Failure.fallback(reason)
            }
        }
    }

    /// Кладёт набор в кэш приложения и в пул расширения.
    ///
    /// 🚨 Второй шаг — запись `creds-pool.json`: Go-пул читает его при старте,
    /// поэтому креды TURNPLUS попадают в слоты без обращения к VK/ОК.
    static func apply(_ cache: TurnplusCredsCache) {
        cache.save()
        CredCache.writeTurnplusPool(cache)
    }
}

/// След попытки VK Teams fallback — его пишет Go-пул (`vkteams-fallback.json`).
///
/// 🎯 Зачем: приложение должно показывать ТОЧНОЕ состояние источника кредов, а
/// не догадываться. Успех — «получены в HH:mm, N relay, до HH:mm»; неудача —
/// «не получены в HH:mm, причина». Файл лежит в App Group, потому что пишет
/// его другой процесс (расширение), а читает приложение.
struct VKTeamsFallbackMark: Codable {
    /// "ok" | "fail" — состояние попытки, а не «файл есть».
    var status: String
    var at: Int64?
    var expires_at: Int64?
    var addresses: [String]?
    var tool: String?
    var error: String?
    /// Попали ли креды в файл пула (иначе они только «получены»).
    var applied: Bool?
    /// Режим кэша, в котором писали: "anon" | "cookie".
    var mode: String?

    static var fileURL: URL? {
        AppGroup.containerURL?.appendingPathComponent("vkteams-fallback.json")
    }

    static func load() -> VKTeamsFallbackMark? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(VKTeamsFallbackMark.self, from: data)
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var when: String {
        guard let at else { return "?" }
        return Self.clock.string(from: Date(timeIntervalSince1970: TimeInterval(at)))
    }

    private var until: String {
        guard let expires_at else { return "?" }
        return Self.clock.string(from: Date(timeIntervalSince1970: TimeInterval(expires_at)))
    }

    /// Креды из этой попытки ещё действуют.
    var isValid: Bool {
        guard status == "ok", let expires_at else { return false }
        return expires_at > Int64(Date().timeIntervalSince1970)
    }

    /// Время окончания срока в виде HH:mm — для строки источника в карточке.
    var untilText: String { until }

    /// Точная строка для карточки подписки.
    var statusLine: String {
        guard status == "ok" else {
            let reason = (error?.isEmpty == false) ? error! : "причина не записана"
            return "VK Teams: креды не получены в \(when) — \(reason)"
        }
        let relays = addresses?.count ?? 0
        if !isValid {
            return "VK Teams: креды получены в \(when), но истекли в \(until) — нужен новый запрос"
        }
        return "VK Teams: креды получены в \(when) · \(relays) relay · до \(until) · \(appliedText)"
    }

    /// Признак, попали ли креды в пул. «Получены» ≠ «действуют», и это
    /// различие должно быть видно в UI.
    private var appliedText: String {
        if applied == true { return "применены" }
        if mode == "cookie" { return "не применены (режим VK-аккаунта)" }
        return "не применены"
    }

    /// Короткая строка для карточки: без времени попытки, зато с признаком.
    var compactLine: String {
        let relays = addresses?.count ?? 0
        return "Креды: VK Teams · \(relays) relay · до \(until) · \(appliedText)"
    }
}

enum TurnplusTokenStore {
    private static let service = "com.vkturnproxy.turnplus"
    private static let account = "creds-token"

    private static var accessGroup: String? { VKCookieStore.sharedAccessGroup }

    static func save(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        SecItemDelete(baseQuery() as CFDictionary)
        var add = baseQuery()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Маска для UI и логов: `tps2.ab12…` (пример, не настоящий токен).
    static func masked(_ token: String?) -> String {
        guard let token, !token.isEmpty else { return "нет" }
        return String(token.prefix(10)) + "…"
    }

    private static func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group = accessGroup { q[kSecAttrAccessGroup as String] = group }
        return q
    }
}

/// Сводка состояния кредов для одной строки в интерфейсе.
///
/// 🎯 Формулировки в терминах действия, а не содержимого файлов: «Готово к
/// подключению» отвечает на вопрос «можно жать Connect?», а не перечисляет,
/// сколько релеев и до какого часа. Подробности остаются в логах.
///
/// Считается по ОБОИМ источникам: для подключения годится любой — подписка
/// или резерв VK Teams.
enum TurnplusCredsSummary {
    enum State { case none, expired, expiring, valid, busy }

    static func state(busy: Bool = false) -> State {
        if busy { return .busy }
        let cache = TurnplusCredsCache.load()
        let mark = VKTeamsFallbackMark.load()
        let subValid = cache?.isUsable == true
        let vkValid = mark?.isValid == true
        if subValid || vkValid {
            // Жив только резерв VK Teams — обновлять нечего, это «готово».
            if !subValid { return .valid }
            return cache?.needsRefresh == true ? .expiring : .valid
        }
        if cache != nil || mark != nil { return .expired }
        return .none
    }

    static func text(_ state: State) -> String {
        switch state {
        case .busy: return "Обновляю…"
        case .valid: return "Готово к подключению"
        case .expiring: return "Скоро обновятся"
        case .expired: return "Нужны новые креды"
        case .none: return "Кредов нет"
        }
    }
}

/// Автономная добыча кредов через VK Teams — одна точка на все сценарии.
///
/// 🎯 Где вызывается:
///  * автоматически из `TurnplusCredsService.refresh`, когда минтер недоступен
///    по сетевой причине (паритет с Android: `refreshAutonomousFallbackCreds`);
///  * вручную из карточки подписки (кнопка с двойным подтверждением).
///
/// 🚨 Перенесено из UI-файла, чтобы модель не зависела от представления.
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
