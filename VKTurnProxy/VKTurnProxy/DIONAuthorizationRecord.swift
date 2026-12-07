//
//  DIONAuthorizationRecord.swift
//  CSQTT iOS
//
//  Запись авторизации создателя комнат DION.
//
//  🚨 Это секрет: access/refresh-токены дают право создавать комнаты от
//  имени аккаунта. Хранится ТОЛЬКО в Keychain, не попадает ни в UserDefaults,
//  ни в бэкап, ни в providerConfiguration, ни в логи.
//

import Foundation

/// Одна сохранённая сессия DION.
///
/// Поля совпадают с Go-структурой `proxy.DIONAuthorization` один в один:
/// запись передаётся в мост JSON-строкой, поэтому имена обязаны совпадать.
struct DIONAuthorizationRecord: Codable, Equatable {
    /// Стабильный идентификатор записи: по нему Go понимает, что сессию
    /// сменили, а Swift — что нужно отозвать старую.
    var authorizationID: String
    var accessToken: String
    var refreshToken: String
    /// Unix-время истечения refresh-токена; nil/0 — «неизвестно».
    var refreshExpiresAt: Double?

    /// 🚨 Имена — snake_case, как у Go-структуры `proxy.DIONAuthorization`.
    /// Запись уходит в мост JSON-строкой, и camelCase давал ПУСТУЮ запись:
    /// `Valid()` в Go возвращал false, SetDIONAuthorization отклонял её, и
    /// Connect падал с «DION: войдите в DION», хотя вход был выполнен.
    enum CodingKeys: String, CodingKey {
        case authorizationID = "authorization_id"
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case refreshExpiresAt = "refresh_expires_at"
    }

    /// Ключи записей, сохранённых до исправления (camelCase в Keychain) —
    /// только для чтения, чтобы пользователю не пришлось входить заново.
    private enum LegacyKeys: String, CodingKey {
        case authorizationID, accessToken, refreshToken, refreshExpiresAt
    }

    init(authorizationID: String, accessToken: String, refreshToken: String, refreshExpiresAt: Double?) {
        self.authorizationID = authorizationID
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
    }

    init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self),
           let id = try? c.decode(String.self, forKey: .authorizationID) {
            authorizationID = id
            accessToken = try c.decode(String.self, forKey: .accessToken)
            refreshToken = try c.decode(String.self, forKey: .refreshToken)
            refreshExpiresAt = try c.decodeIfPresent(Double.self, forKey: .refreshExpiresAt)
            return
        }
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        authorizationID = try legacy.decode(String.self, forKey: .authorizationID)
        accessToken = try legacy.decode(String.self, forKey: .accessToken)
        refreshToken = try legacy.decode(String.self, forKey: .refreshToken)
        refreshExpiresAt = try legacy.decodeIfPresent(Double.self, forKey: .refreshExpiresAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(authorizationID, forKey: .authorizationID)
        try c.encode(accessToken, forKey: .accessToken)
        try c.encode(refreshToken, forKey: .refreshToken)
        try c.encodeIfPresent(refreshExpiresAt, forKey: .refreshExpiresAt)
    }

    /// Форма записи: пустые токены и управляющие символы недопустимы.
    var isWellFormed: Bool {
        Self.token(authorizationID, limit: 256)
            && Self.token(accessToken, limit: 65536)
            && Self.token(refreshToken, limit: 65536)
    }

    /// Форма + срок: просроченный refresh означает «войдите заново».
    var isValid: Bool {
        guard isWellFormed else { return false }
        // 0/nil = срок не объявлен: доверяем форме, refresh всё равно
        // проверится первым же запросом к DION.
        guard let expiry = refreshExpiresAt, expiry > 0 else { return true }
        return expiry > Date().timeIntervalSince1970
    }

    /// JSON-строка для `wgSetDIONAuthorization`.
    var json: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Копия с новыми токенами (её возвращает Go после refresh).
    func replacing(access: String, refresh: String?, refreshExpiresAt: Double?) -> DIONAuthorizationRecord {
        var next = self
        next.accessToken = access
        if let refresh, !refresh.isEmpty { next.refreshToken = refresh }
        next.refreshExpiresAt = refreshExpiresAt
        return next
    }

    private static func token(_ value: String, limit: Int) -> Bool {
        !value.isEmpty
            && value.utf8.count <= limit
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}