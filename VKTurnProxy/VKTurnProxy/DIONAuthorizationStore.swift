//
//  DIONAuthorizationStore.swift
//  CSQTT iOS
//
//  Keychain-хранилище сессии создателя комнат DION.
//
//  🚨 Те же правила, что у VKCookieStore: общая группа Keychain, чтобы
//  приложение (вход + предстартовая проверка) и расширение (startTunnel)
//  видели одну запись; никаких UserDefaults, бэкапа и providerConfiguration.
//

import Foundation
import Security

enum DIONAuthorizationStore {
    /// Та же группа, что у VK-cookie: одна подпись — одна группа. Если
    /// сборка переподписана и группы нет, `VKCookieStore.sharedAccessGroup`
    /// вернёт nil, и элемент ляжет в группу процесса по умолчанию — этого
    /// достаточно, чтобы приложение и расширение (подписанные одинаково)
    /// видели запись.
    private static var accessGroup: String? { VKCookieStore.sharedAccessGroup }

    private static let service = "com.vkturnproxy.dionauth"
    private static let account = "creator"

    private static func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group = accessGroup { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    /// Загружает запись. nil — не входили, запись битая или просрочена.
    static func load() -> DIONAuthorizationRecord? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let record = try? JSONDecoder().decode(DIONAuthorizationRecord.self, from: data),
              record.isWellFormed
        else { return nil }
        return record
    }

    /// Upsert. Возвращает false, если Keychain отказал (например, -34018 на
    /// переподписанной сборке без нужного entitlement).
    @discardableResult
    static func save(_ record: DIONAuthorizationRecord) -> Bool {
        guard record.isWellFormed, let data = try? JSONEncoder().encode(record) else { return false }
        SecItemDelete(baseQuery() as CFDictionary)
        var add = baseQuery()
        add[kSecValueData as String] = data
        // AfterFirstUnlock: расширение поднимается и до разблокировки
        // (перезапуск туннеля после jetsam).
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Строка для секции настроек.
    static func statusText() -> String {
        guard let record = load() else { return "Не выполнен вход в DION" }
        guard record.isValid else { return "Сессия DION истекла — войдите заново" }
        return "Сессия DION сохранена"
    }

    /// JSON для передачи в Go-рантайм (`wgSetDIONAuthorization`).
    static func jsonForBridge() -> String? {
        guard let record = load(), record.isValid else { return nil }
        return record.json
    }
}

/// C-callback, которым Go возвращает обновлённую (после refresh) запись.
///
/// 🚨 Это глобальная константа: cgo требует настоящий указатель на функцию,
/// а не замыкание с контекстом.
let dionAuthorizationSaveCallback: @convention(c) (UnsafePointer<CChar>?) -> Int32 = { raw in
    guard let raw,
          let text = String(validatingUTF8: raw),
          let data = text.data(using: .utf8),
          let record = try? JSONDecoder().decode(DIONAuthorizationRecord.self, from: data),
          record.isWellFormed
    else { return 0 }
    return DIONAuthorizationStore.save(record) ? 1 : 0
}

/// Указатель для передачи в `wgSetDIONAuthorization` (второй аргумент).
var dionAuthorizationSavePointer: UnsafeMutableRawPointer {
    unsafeBitCast(dionAuthorizationSaveCallback, to: UnsafeMutableRawPointer.self)
}