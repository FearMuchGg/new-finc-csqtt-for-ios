import Foundation
import Security

/// VKCookieStore — Keychain-backed storage for the logged-in VK session cookie
/// used by the non-anonymous "VKAuth" cred path (see pkg/proxy/creds_vkcookie.go).
///
/// Stored in a SHARED keychain access group so BOTH the main app (Settings
/// login + pre-bootstrap probe) and the PacketTunnel extension (startTunnel)
/// can read it. A cookie is a credential, so it lives in the Keychain
/// (encrypted) — NEVER in UserDefaults, the backup JSON, or the VPN
/// providerConfiguration.
///
/// What's stored: the raw `Cookie:` header we send to VK ("remixsid=…; p=…")
/// plus the pair's expiry (the min of the harvested cookies' expiresDate). When
/// the cookie is past expiry — or VK rejects it server-side — the app
/// re-harvests via the WKWebView login (VKAuthWebView). The toggle that turns
/// VKAuth on/off is a separate UserDefaults flag ("VKAuth"); disabling it does
/// NOT delete the cookie — only `delete()` (the Settings button / sign-out) does.
enum VKCookieStore {
    /// The suffix every shared keychain group ends with. The team prefix in
    /// front of it is whatever the signing profile grants — NOT a constant in
    /// source: `DEVELOPMENT_TEAM` and the entitlements can drift apart (they
    /// did: the entitlements named TD7NS5K83C while the project signed as
    /// CDMQ33VFQC), and a re-signed IPA carries its own team as well. Naming a
    /// group this binary is not entitled to makes every SecItem call fail with
    /// errSecMissingEntitlement (-34018).
    private static let sharedSuffix = ".com.vkturnproxy.shared"

    /// The group to scope the item to, or **nil for this process's default
    /// group** — resolved once from the entitlements the build was actually
    /// signed with.
    ///
    /// Preferring the group the signature GRANTS over a hardcoded one keeps
    /// VKAuth working on every signature: our own profile, a re-signer's
    /// (`4FN8R4RQZT.*` …), and one whose team differs from `project.yml`.
    /// When no shared group is granted, the item goes to the process default
    /// instead; a re-signer stamps identical entitlements onto the app and the
    /// appex, so both resolve the same default (all VKAuth needs).
    private static let accessGroup: String? = {
        let e = AppEntitlements.current
        guard e.error == nil else {
            // Unreadable signature: do not guess a group we may not own.
            return nil
        }
        if let group = e.keychainAccessGroups.first(where: { $0.hasSuffix(sharedSuffix) }) {
            return group
        }
        SharedLogger.logDiagnostic(
            "no \(sharedSuffix) keychain group in this build's entitlements "
          + "(granted: \(e.keychainAccessGroups.joined(separator: ", "))) — "
          + "storing the VK cookie in the process default group instead.",
            category: "Keychain")
        return nil
    }()

    private static let service = "com.vkturnproxy.vkauth"
    private static let account = "cookie"

    /// The persisted record.
    struct Stored: Codable {
        let cookieHeader: String
        let expiry: Date
        let savedAt: Date
    }

    /// Save (upsert) the cookie header + expiry. Overwrites any existing item.
    /// Returns false if the Keychain write fails.
    @discardableResult
    static func save(cookieHeader: String, expiry: Date) -> Bool {
        let stored = Stored(cookieHeader: cookieHeader, expiry: expiry, savedAt: Date())
        guard let data = try? JSONEncoder().encode(stored) else { return false }

        // Delete-then-add is the simplest correct upsert (avoids attribute-merge
        // surprises across iOS versions).
        SecItemDelete(baseQuery() as CFDictionary)

        var add = baseQuery()
        add[kSecValueData as String] = data
        // AfterFirstUnlock (NOT WhenUnlocked): the extension must read this in
        // the background, possibly while the screen is locked, after the user
        // has unlocked the device at least once since boot.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        return status == errSecSuccess
    }

    /// Load the stored cookie, or nil if absent / unreadable.
    static func load() -> Stored? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    /// Delete the stored cookie (the "Delete saved cookies" button / sign-out).
    @discardableResult
    static func delete() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// True when a cookie is stored AND not past its expiry.
    static func isValid(now: Date = Date()) -> Bool {
        guard let s = load() else { return false }
        return s.expiry > now
    }

    /// The Cookie header to send, only when currently (locally) valid; else nil.
    static func validCookieHeader(now: Date = Date()) -> String? {
        guard let s = load(), s.expiry > now else { return nil }
        return s.cookieHeader
    }

    private static func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // Absent (not empty) when we aren't entitled to the group — see
        // `accessGroup`. An empty string here would NOT mean "default", it
        // would name a group nobody has.
        if let group = accessGroup {
            q[kSecAttrAccessGroup as String] = group
        }
        return q
    }
}
