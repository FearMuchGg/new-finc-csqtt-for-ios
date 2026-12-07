//
//  DIONCredsSummary.swift
//  CSQTT iOS
//
//  Состояние DION-кредов для главного экрана.
//
//  🎯 Читаем ОБА пула DION (нативный и csqtt), но никогда не трогаем
//  VK/Teams-файлы: у DION своя жизнь и свой срок.
//

import Foundation

enum DIONCredsSummary {
    /// Отдельные файлы DION. Имена зафиксированы и на Go-стороне
    /// (bridge.go / csqtt_bridge.go) и в TurnCacheFiles.
    static let nativeFile = "creds-pool-dion.json"
    static let csqttFile = "creds-pool-dion-csqtt.json"

    struct Snapshot {
        var count: Int
        /// Самая ранняя точка истечения среди записей; nil — не определена.
        var expiry: Date?
    }

    enum State { case none, ready, expiring, expired }

    /// Суммарный снимок по обоим файлам; nil — файлов нет.
    static func load() -> Snapshot? {
        guard let dir = AppGroup.containerURL else { return nil }
        var count = 0
        var expiry: Date?
        var sawFile = false
        for name in [nativeFile, csqttFile] {
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let file = try? JSONDecoder().decode(CredCacheFile.self, from: data) else { continue }
            sawFile = true
            for entry in file.creds {
                count += 1
                if let exp = expiryDate(for: entry, savedAt: file.saved_at) {
                    expiry = expiry.map { min($0, exp) } ?? exp
                }
            }
        }
        guard sawFile else { return nil }
        return Snapshot(count: count, expiry: expiry)
    }

    static func state() -> State {
        guard let snapshot = load(), snapshot.count > 0 else { return .none }
        guard let expiry = snapshot.expiry else { return .ready }
        let remaining = expiry.timeIntervalSinceNow
        if remaining <= 0 { return .expired }
        // 30 минут — тот же порог, что у VK/Teams-пула: кред жив, но новую
        // сессию начинать на нём уже не стоит.
        return remaining < 30 * 60 ? .expiring : .ready
    }

    static func text() -> String {
        switch state() {
        case .none:
            return "DION: кредов нет — Connect получит их автоматически."
        case .ready, .expiring, .expired:
            guard let snapshot = load() else { return "DION: кредов нет." }
            let until = snapshot.expiry.map { Self.hhmm.string(from: $0) } ?? "—"
            switch state() {
            case .expired: return "DION: креды истекли (\(snapshot.count)) — Connect обновит их."
            case .expiring: return "DION: \(snapshot.count) кред(ов) · скоро обновятся · до \(until)"
            default: return "DION: \(snapshot.count) кред(ов) · до \(until)"
            }
        }
    }

    /// Срок записи: `<unix_exp>:<id>` в username, иначе saved_at + 5 минут
    /// (консервативный TTL DION, см. dionTURNCreds).
    private static func expiryDate(for entry: CredCacheEntry, savedAt: Int64) -> Date? {
        if let colon = entry.username.firstIndex(of: ":"),
           let seconds = Int64(entry.username[entry.username.startIndex..<colon]), seconds > 0 {
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        guard savedAt > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(savedAt) + 5 * 60)
    }

    private static let hhmm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}