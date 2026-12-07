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