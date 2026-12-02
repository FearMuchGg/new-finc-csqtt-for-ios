// AppEntitlements.swift
//
// Reads the entitlements THIS process was actually signed with, by parsing the
// code-signature blob embedded in its own Mach-O executable.
//
// Why this exists
// ---------------
// iOS offers no public API for runtime entitlement access (macOS has
// SecTaskCopyValueForEntitlement; iOS does not). We need it for exactly one
// reason: diagnostics. A large share of our users install a re-signed IPA,
// because an App Store-signed build cannot be installed outside the App Store
// and a NetworkExtension cannot be signed with a free Apple ID. The re-signer
// substitutes its own team, App ID and App Groups — our
// `group.com.vkturnproxy.app` is simply not among them, since an App Group is
// globally unique and owned by the team that registered it. Everything that
// crosses the app↔extension boundary through that container then fails
// silently: no vpn.log, no cred cache, no captured captcha profile. Verified
// on device 2026-07-25 (GitHub issues #7, #8, #59): the OS logs
// `container_create_or_lookup_app_group_path_by_app_group_identifier: client
// is not entitled` and `securityd … is only entitled for ( "4FN8R4RQZT.*",
// "group.f8b3894f16fd4600.1" … )`.
//
// Without this reader the app can only say "the container is unavailable".
// With it, it can say WHO signed the build and WHICH groups it does have —
// which turns an unactionable bug report into a self-diagnosing one.
//
// This is DIAGNOSTIC ONLY. Nothing here changes which container we use; we
// still ask for `group.com.vkturnproxy.app` and degrade when it is absent.
//
// Implementation notes
// --------------------
// Approach borrowed from wiedem/app-entitlements (MIT), reimplemented in ~200
// dependency-free lines. That package is fine, but it pulls in apple/swift-asn1
// to decode the DER flavour of the entitlements blob, and this project has no
// SPM dependencies at all. Empirically both flavours are present in every
// binary we care about — our own App Store build AND the third-party re-signed
// one each carry exactly one `0xfade7171` (XML plist) blob alongside the DER
// one — so reading the plist flavour alone is sufficient and needs no ASN.1.
// If some future signer ever emits DER only, `current.error` is set and the
// diagnosis degrades to what it says today. No private API is used: this reads
// a file inside our own bundle and parses it.
//
// Everything is bounds-checked and returns nil rather than trapping — this runs
// inside a NetworkExtension, where a crash takes the user's VPN down.

import Foundation
import Security

struct AppEntitlements: Sendable {
    /// e.g. "CDMQ33VFQC.com.vkturnproxy.app". The part before the first dot is
    /// the team; the rest must equal the bundle id for NE IPC to be permitted.
    let applicationIdentifier: String?
    let teamIdentifier: String?
    let applicationGroups: [String]
    let keychainAccessGroups: [String]
    /// The modes granted by `com.apple.developer.networking.networkextension`,
    /// e.g. ["packet-tunnel-provider"]. EMPTY on a build whose signature does
    /// not carry the entitlement at all — which is the state this file exists
    /// to name, because iOS then refuses every NEVPNManager /
    /// NETunnelProviderManager operation and the user only sees the framework's
    /// own "permission denied".
    let networkExtensionModes: [String]
    /// nil when parsing succeeded; otherwise why it didn't.
    let error: String?

    /// Parsed once per process, lazily, on first use.
    static let current: AppEntitlements = load()

    func hasAppGroup(_ identifier: String) -> Bool {
        applicationGroups.contains(identifier)
    }

    /// Whether this binary may run a packet tunnel at all.
    ///
    /// The mode string is matched EXACTLY. `com.apple.developer.networking.networkextension`
    /// also grants unrelated modes (app-proxy-provider, content-filter-provider,
    /// dns-proxy-provider …), and a build holding one of those but not ours is
    /// as unable to start the tunnel as one holding none — so "the array is
    /// non-empty" would be the wrong test.
    var hasPacketTunnelProvider: Bool {
        networkExtensionModes.contains("packet-tunnel-provider")
    }

    /// Team the binary is signed by, preferring the explicit entitlement and
    /// falling back to the application-identifier prefix (re-signers often set
    /// one but not the other).
    var effectiveTeam: String? {
        if let t = teamIdentifier, !t.isEmpty { return t }
        guard let appID = applicationIdentifier,
              let dot = appID.firstIndex(of: ".") else { return nil }
        return String(appID[appID.startIndex..<dot])
    }

    /// Multi-line explanation for the Logs banner and the os_log stream:
    /// states plainly whether this build can reach `required`, and if not, what
    /// it was signed with instead. Kept short enough to paste into an issue.
    static func appGroupDiagnosis(required: String) -> String {
        let e = current
        if let err = e.error {
            return "Could not read this build's entitlements (\(err)). "
                 + "Cannot tell whether \(required) was granted."
        }
        let team = e.effectiveTeam ?? "unknown team"
        let groups = e.applicationGroups.isEmpty
            ? "none" : e.applicationGroups.joined(separator: ", ")
        if e.hasAppGroup(required) {
            return "This build IS entitled to \(required) (team \(team)), "
                 + "so the container should exist — an unexpected state worth reporting."
        }
        return """
        This build is NOT entitled to \(required).
        Signed by team \(team)\(e.applicationIdentifier.map { " (app id \($0))" } ?? "").
        App Groups it does have: \(groups).
        That means the IPA was re-signed by a third party: an App Group belongs to \
        the team that registered it, so a re-signer cannot carry ours over. Shared \
        logging, the TURN credential cache and the captured captcha profile are \
        disabled in this build. Install via TestFlight for a fully working build.
        DELETE THIS APP FIRST: iOS refuses to install an official build over a \
        re-signed one, because the signing identity differs — TestFlight only \
        reports "An error occurred while installing". Deleting the app erases its \
        settings, so export a Full Backup from Settings beforehand and import it \
        into the fresh install.
        """
    }

    /// Compact explanation for a STORAGE action (reset, export, import) rather
    /// than for a refused VPN call: what this build is signed with, and what
    /// that means for files on disk. Shorter than `appGroupDiagnosis`, whose
    /// reinstall instructions matter only when the user is trying to get the
    /// file-backed features back.
    static func appGroupStorageSummary() -> String {
        let e = current
        if let err = e.error {
            return "This build's entitlements could not be read (\(err)), so it is unknown whether its App Group container is available."
        }
        let team = e.effectiveTeam ?? "unknown team"
        let groups = e.applicationGroups.isEmpty
            ? "none" : e.applicationGroups.joined(separator: ", ")
        if e.hasAppGroup(sharedGroup) {
            return "This build IS entitled to \(sharedGroup) (team \(team)), so the container should exist — an unexpected state worth reporting."
        }
        return "This build is not entitled to \(sharedGroup): it was signed by team "
             + "\(team) with App Groups \(groups). The TURN credential cache and the "
             + "captured browser profile live in that container, so this build never "
             + "writes them to disk."
    }

    /// Why a VPN-configuration call was refused — read off THIS binary's own
    /// signature rather than guessed from the error.
    ///
    /// NetworkExtension answers every preferences operation on an unentitled
    /// build with its own `configurationPermissionDenied`, whose localized
    /// description is the bare words "permission denied". That string is the
    /// whole message a user gets today, and it names neither the cause nor
    /// anything they can act on — while the cause is sitting in the code
    /// signature we can already read.
    ///
    /// 🚨 The entitled branch must NOT accuse the signature. If the entitlement
    /// IS present the refusal came from somewhere else entirely (a leftover VPN
    /// profile owned by a different signing identity, a supervised/MDM device,
    /// or a prompt the user answered with "Don't Allow"), and telling that user
    /// to re-sign would send them to rebuild a thing that is already correct.
    func vpnPermissionDiagnosis() -> String {
        if let err = error {
            return "Could not read this build's entitlements (\(err)), so this "
                 + "cannot say whether the VPN entitlement is present. "
                 + "Please report the model and iOS version."
        }
        let team = effectiveTeam ?? "unknown team"
        let signer = "Signed by team \(team)"
                   + (applicationIdentifier.map { " (app id \($0))" } ?? "") + "."
        guard hasPacketTunnelProvider else {
            let modes = networkExtensionModes.isEmpty
                ? "none" : networkExtensionModes.joined(separator: ", ")
            return """
            This build CANNOT create a VPN configuration: its signature does not \
            carry com.apple.developer.networking.networkextension = \
            packet-tunnel-provider. Network Extension modes it does have: \(modes).
            \(signer)
            iOS refuses every VPN-configuration call on such a build, which is why \
            no "would like to add VPN configurations" prompt ever appears and every \
            attempt ends in "permission denied". Nothing in the app can work around \
            this — the entitlement is granted by the provisioning profile the IPA \
            was signed with, and only a paid Apple Developer account can enable \
            Network Extensions on an App ID. A free Apple ID signature (Personal \
            Team — what 3uTools, AltStore and Sideloadly produce by default) cannot.
            Install via TestFlight, or re-sign with a paid developer account.
            DELETE THIS APP FIRST: iOS refuses to install a differently-signed \
            build over this one and only reports "An error occurred while \
            installing". Export a Full Backup from Settings beforehand.
            """
        }
        // 🚨 NOT lowercased. A team identifier is case-significant and is exactly
        // what a reader compares against a provisioning profile — "cdmq33vfqc"
        // matches nothing and reads as a different team.
        return """
        This build IS entitled to run a packet tunnel. \(signer)
        So the refusal did NOT come from how the IPA was signed, and re-signing \
        it will not help.
        Worth checking instead: a leftover "VK Turn Proxy" entry under Settings › \
        General › VPN & Device Management left by an earlier, differently-signed \
        install (delete it, then reinstall); whether the device is supervised or \
        managed by an MDM profile that forbids creating VPN configurations; and \
        whether a previous "would like to add VPN configurations" prompt was \
        answered with "Don't Allow".
        """
    }

    /// The narrower lead for `NEVPNError.configurationInvalid`.
    ///
    /// That code is the image of five internal ones, among them "configuration
    /// owner application is wrong" — a VPN profile left behind by a
    /// differently-signed install, which is the first lead the entitled branch
    /// gives. So it must not be suppressed. But the other four internal sources
    /// are ordinary corruption, so it must not talk about entitlements, MDM or
    /// re-signing either: the system rejected a SAVED configuration, and that is
    /// all this can honestly say.
    func savedConfigurationDiagnosis() -> String {
        """
        iOS rejected the saved VPN configuration itself, not this app's right to \
        create one.
        The usual cause is a "VK Turn Proxy" entry under Settings › General › \
        VPN & Device Management left behind by an earlier install signed with a \
        different certificate — iOS will not let this build touch it. Delete that \
        entry and connect again.
        """
    }

    func savedConfigurationHeadline() -> String {
        "iOS rejected the saved VPN configuration — see Logs."
    }

    /// One line for the main screen; the full text above goes to the log.
    ///
    /// The status area is a centered `.caption` under the connection circle —
    /// eight lines of red there is what a user crops OUT of the screenshot they
    /// attach to an issue. So the screen states the cause and points at the
    /// Logs screen, which is copyable and is where the pasteable version lives.
    func vpnPermissionHeadline() -> String {
        if error != nil {
            return "VPN config refused; this build's entitlements are unreadable — see Logs."
        }
        return hasPacketTunnelProvider
            ? "VPN config refused, though this build IS entitled to a tunnel — see Logs."
            : "This build was signed without the VPN entitlement, so it cannot create a VPN configuration — see Logs."
    }

    /// Convenience over the running process. The rules themselves live on the
    /// value above so they can be tested without a real signature.
    static func vpnPermissionDiagnosis() -> String {
        current.vpnPermissionDiagnosis()
    }

    static func vpnPermissionHeadline() -> String {
        current.vpnPermissionHeadline()
    }

    // MARK: - Parsing

    // Both initialisers are internal, not private, so the swiftcheck harness can
    // drive `vpnPermissionDiagnosis()` with fixtures. The diagnosis is the part
    // that must be right — it is what a user pastes into an issue — and a rule
    // reachable only through the live process signature could not be exercised
    // at all. Same reasoning as SpeedTestPathTrace: put the rule on the TYPE.
    init(dict: [String: Any]) {
        applicationIdentifier = dict["application-identifier"] as? String
        teamIdentifier = dict["com.apple.developer.team-identifier"] as? String
        applicationGroups = (dict["com.apple.security.application-groups"] as? [String]) ?? []
        keychainAccessGroups = (dict["keychain-access-groups"] as? [String]) ?? []
        networkExtensionModes =
            (dict["com.apple.developer.networking.networkextension"] as? [String]) ?? []
        error = nil
    }

    init(error: String) {
        applicationIdentifier = nil
        teamIdentifier = nil
        applicationGroups = []
        keychainAccessGroups = []
        networkExtensionModes = []
        self.error = error
    }

    private static func load() -> AppEntitlements {
        // Bundle.main is the .app in the host process and the .appex in the
        // extension process, so each side reads its OWN signature — which is
        // the point: they can disagree, and that disagreement is a finding.
        guard let url = Bundle.main.executableURL else {
            return AppEntitlements(error: "no executable URL")
        }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else {
            return AppEntitlements(error: "executable unreadable")
        }
        guard let plist = entitlementsPlist(in: data) else {
            return AppEntitlements(error: "no XML entitlements blob in code signature")
        }
        guard let obj = try? PropertyListSerialization.propertyList(
                from: plist, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            return AppEntitlements(error: "entitlements blob is not a plist dictionary")
        }
        return AppEntitlements(dict: dict)
    }

    // MARK: - Mach-O / code signature walk
    //
    // Header fields are in the file's own byte order (little-endian on every
    // Apple ARM/Intel target, byte-swapped for the CIGAM magics). The code
    // signature is ALWAYS big-endian regardless of the host — a detail that is
    // easy to get wrong and produces silent garbage rather than an error.

    private static let fatMagic: UInt32       = 0xcafe_babe
    private static let fatCigam: UInt32       = 0xbeba_feca
    private static let machMagic64: UInt32    = 0xfeed_facf
    private static let machCigam64: UInt32    = 0xcffa_edfe
    private static let machMagic32: UInt32    = 0xfeed_face
    private static let machCigam32: UInt32    = 0xcefa_edfe
    private static let lcCodeSignature: UInt32 = 0x1d
    private static let csSuperBlob: UInt32    = 0xfade_0cc0
    private static let csEntitlements: UInt32 = 0xfade_7171

    /// Bounds-checked big-endian / little-endian 32-bit read.
    private static func u32(_ d: Data, _ offset: Int, swapped: Bool) -> UInt32? {
        guard offset >= 0, offset &+ 4 > offset, d.count >= offset &+ 4 else { return nil }
        let i = d.startIndex &+ offset
        let raw = UInt32(d[i]) << 24 | UInt32(d[i &+ 1]) << 16
                | UInt32(d[i &+ 2]) << 8 | UInt32(d[i &+ 3])
        // `raw` is assembled big-endian; swap when the field is little-endian.
        return swapped ? raw.byteSwapped : raw
    }

    private static func entitlementsPlist(in data: Data) -> Data? {
        guard let magic = u32(data, 0, swapped: false) else { return nil }

        // Universal binary: try each slice, return the first that yields a blob.
        // Device builds are thin arm64, but a fat file is legal and cheap to handle.
        if magic == fatMagic || magic == fatCigam {
            guard let count = u32(data, 4, swapped: false), count < 64 else { return nil }
            for i in 0..<Int(count) {
                let archOffset = 8 + i * 20
                guard let sliceOffset = u32(data, archOffset + 8, swapped: false),
                      let sliceSize = u32(data, archOffset + 12, swapped: false) else { continue }
                let start = Int(sliceOffset), size = Int(sliceSize)
                guard start >= 0, size > 0, start &+ size <= data.count else { continue }
                let slice = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + size))
                if let found = entitlementsPlist(in: slice) { return found }
            }
            return nil
        }

        let is64: Bool
        let swapped: Bool
        switch magic {
        case machMagic64: is64 = true;  swapped = false
        case machCigam64: is64 = true;  swapped = true
        case machMagic32: is64 = false; swapped = false
        case machCigam32: is64 = false; swapped = true
        default: return nil
        }

        guard let ncmds = u32(data, 16, swapped: swapped), ncmds < 4096 else { return nil }
        var cursor = is64 ? 32 : 28   // sizeof(mach_header_64) / sizeof(mach_header)

        for _ in 0..<Int(ncmds) {
            guard let cmd = u32(data, cursor, swapped: swapped),
                  let cmdSize = u32(data, cursor + 4, swapped: swapped),
                  cmdSize >= 8 else { return nil }
            if cmd == lcCodeSignature {
                // struct linkedit_data_command { cmd, cmdsize, dataoff, datasize }
                guard let dataOff = u32(data, cursor + 8, swapped: swapped),
                      let dataSize = u32(data, cursor + 12, swapped: swapped) else { return nil }
                return entitlementsPlist(inSignature: data,
                                         offset: Int(dataOff), size: Int(dataSize))
            }
            cursor = cursor &+ Int(cmdSize)
            guard cursor > 0, cursor < data.count else { return nil }
        }
        return nil
    }

    /// Walk the CS_SuperBlob index and return the payload of the XML
    /// entitlements blob. All fields here are big-endian by definition.
    private static func entitlementsPlist(inSignature data: Data, offset: Int, size: Int) -> Data? {
        guard offset >= 0, size > 8, offset &+ size <= data.count,
              let magic = u32(data, offset, swapped: false), magic == csSuperBlob,
              let count = u32(data, offset + 8, swapped: false), count < 128 else { return nil }

        for i in 0..<Int(count) {
            // struct CS_BlobIndex { uint32 type; uint32 offset; } — offset is
            // relative to the START of the SuperBlob, not to the file.
            let indexOffset = offset + 12 + i * 8
            guard let blobOffset = u32(data, indexOffset + 4, swapped: false) else { continue }
            let blobStart = offset &+ Int(blobOffset)
            guard blobStart > offset, blobStart &+ 8 <= offset &+ size,
                  let blobMagic = u32(data, blobStart, swapped: false),
                  blobMagic == csEntitlements,
                  let blobLength = u32(data, blobStart + 4, swapped: false),
                  blobLength > 8 else { continue }
            let payloadStart = blobStart &+ 8
            let payloadEnd = blobStart &+ Int(blobLength)
            guard payloadEnd > payloadStart, payloadEnd <= data.count else { continue }
            return data.subdata(in: (data.startIndex + payloadStart)..<(data.startIndex + payloadEnd))
        }
        return nil
    }
}


extension AppEntitlements {
    /// Группа из проверенного профиля; используется, когда подпись её даёт.
    static let preferredAppGroup = "group.e7646f4c0fb134c4.1"
    /// Группа из исходного upstream-профиля.
    static let legacyAppGroup = "group.com.vkturnproxy.app"
    /// Группа для общего контейнера: предпочтительная, если подпись её даёт,
    /// иначе upstream-группа, иначе первая выданная, иначе предпочтительная
    /// (тогда контейнер просто не создастся, как и раньше).
    static var sharedGroup: String { AppGroup.current ?? preferredAppGroup }
}

/// A tiny keychain-backed channel between the app and the tunnel extension.
///
/// It exists for ONE case: a re-signed IPA whose App Group is missing (the
/// re-signer substitutes its own team and groups) and whose providerMessage
/// IPC is refused. Then neither the shared log file nor the stats channel can
/// cross the process boundary, and the app shows empty logs and zeroed
/// counters over a healthy tunnel.
///
/// The keychain item is shared through the keychain-access-group both
/// entitlements already declare: `<team>.com.vkturnproxy.shared`. The team is
/// read from the signature, not hardcoded, so the item lands in the group the
/// profile actually granted.
///
/// Deliberately small: the stats JSON (~1 KB) and the last ~3.5 KB of the log.
enum SharedKeychain {
    private static let service = "com.vkturnproxy.bridge"
    private static let sharedSuffix = ".com.vkturnproxy.shared"

    /// The keychain group to use — chosen from the groups the signature
    /// ACTUALLY grants, never constructed from the team alone. Naming a group
    /// the build is not entitled to makes every SecItem call fail with
    /// -34018, and that is exactly what the first version did.
    ///
    /// Precedence: an explicit grant ending in our suffix; otherwise a team
    /// wildcard (`TEAM.*`) re-prefixed with our suffix (the re-signer's usual
    /// grant); otherwise nil — the bridge is unavailable, and saying so beats
    /// silently writing into each process's DEFAULT group, which differs
    /// between the app and the extension.
    static let accessGroup: String? = {
        let e = AppEntitlements.current
        guard e.error == nil else { return nil }
        let granted = e.keychainAccessGroups
        if let exact = granted.first(where: { $0.hasSuffix(sharedSuffix) }) {
            return exact
        }
        if let wildcard = granted.filter({ $0.hasSuffix(".*") }).sorted().first {
            let prefix = String(wildcard.dropLast(2))
            if !prefix.isEmpty { return prefix + sharedSuffix }
        }
        return nil
    }()

    static var isAvailable: Bool { accessGroup != nil }

    private static let logLock = NSLock()
    private static var logged: Set<String> = []

    private static func note(_ message: String) {
        logLock.lock()
        let first = logged.insert(message).inserted
        logLock.unlock()
        if first {
            SharedLogger.logDiagnostic("keychain: \(message)", category: "Keychain")
        }
    }

    private static func baseQuery(account: String) -> [String: Any]? {
        guard let group = accessGroup else {
            note("no usable keychain group (granted: "
                 + "\(AppEntitlements.current.keychainAccessGroups.joined(separator: ", "))) — bridge disabled")
            return nil
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: group
        ]
    }

    @discardableResult
    static func write(_ data: Data, account: String) -> OSStatus {
        guard let query = baseQuery(account: account) else { return errSecMissingEntitlement }
        // Update first: delete+add leaves a window in which the reader sees no
        // item at all and concludes there was no measurement.
        var status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            note("write \(account) failed: \(status) "
                 + (SecCopyErrorMessageString(status, nil) as String? ?? "?"))
        }
        return status
    }

    static func read(account: String) -> Data? {
        guard var query = baseQuery(account: account) else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status != errSecSuccess && status != errSecItemNotFound {
            note("read \(account) failed: \(status) "
                 + (SecCopyErrorMessageString(status, nil) as String? ?? "?"))
        }
        return item as? Data
    }

    static func remove(account: String) {
        guard let query = baseQuery(account: account) else { return }
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - App Group resolution

/// WHICH App Group container this build may actually use, resolved once from
/// the entitlements the build was signed with instead of a literal in source.
///
/// An App Group is owned by the team that registered it, so a build re-signed
/// by another team can never be granted ours. The re-signer substitutes its own
/// groups (the profile used for this build lists
/// `group.e7646f4c0fb134c4.1` … `.5`), all of them usable and none of them
/// ours. Asking "which group do I have?" instead of "do I have OUR group?"
/// turns that whole class of failure into working storage.
///
/// Determinism is the safety property: both processes run this resolver
/// against their own signature, and the order is fixed (preferred group, then
/// canonical, then the granted identifiers sorted) so they cannot pick
/// different containers from the same grant.
enum AppGroup {
    static let canonical = "group.com.vkturnproxy.app"

    static let current: String? = {
        let e = AppEntitlements.current
        let granted = e.error == nil ? e.applicationGroups : []
        if granted.contains(AppEntitlements.preferredAppGroup) {
            return AppEntitlements.preferredAppGroup
        }
        if granted.contains(canonical) { return canonical }
        return granted.sorted().first
    }()

    static var containerURL: URL? {
        guard let id = current else { return nil }
        if let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: id) {
            return url
        }
        // The grant exists but the system did not materialise THAT group; ask
        // about the rest in the same sorted order on both sides.
        let others = (AppEntitlements.current.error == nil
                      ? AppEntitlements.current.applicationGroups : []).sorted()
        for other in others where other != id {
            if let url = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: other) {
                return url
            }
        }
        return nil
    }

    static func defaults() -> UserDefaults? {
        guard let id = current else { return nil }
        return UserDefaults(suiteName: id)
    }

    /// Every container this build is granted, resolved and usable. The two
    /// processes can be signed into DIFFERENT sets (a re-signer registers the
    /// groups per bundle id), so writing a mirror into every one of them — and
    /// reading from all — is the only way to guarantee an intersection without
    /// knowing the other process's grant.
    static var allContainerURLs: [URL] {
        let e = AppEntitlements.current
        guard e.error == nil else { return [] }
        return e.applicationGroups.sorted().compactMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    }
}

// MARK: - Cross-process channel

/// The container(s) the extension should write into so that the APP can read
/// them.
///
/// The app passes its own App Group through `providerConfiguration` on every
/// connect. On a correctly signed build this equals the extension's own group;
/// on a re-signed one the two grants can differ, and a mirror written into the
/// extension's own container is invisible to the app (the exported log shows
/// exactly that: the app's file holds its own lines and none of the
/// extension's). The override makes the extension write into the app's group
/// as well — provided its signature grants it, which is the common case for a
/// single re-signer.
enum SharedChannel {
    static var appGroupOverride: String?

    static var containerURL: URL? {
        if let id = appGroupOverride,
           let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
            return url
        }
        return AppGroup.containerURL
    }

    static var allContainerURLs: [URL] {
        var urls: [URL] = []
        if let id = appGroupOverride,
           let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
            urls.append(url)
        }
        for url in AppGroup.allContainerURLs where !urls.contains(url) {
            urls.append(url)
        }
        return urls
    }
}

// MARK: - Stats mirror

/// A copy of the tunnel's statistics that the extension leaves in the shared
/// App Group, so the app can still show live counters when the NE provider
/// channel is refused (a third-party re-signed build).
///
/// A FILE, not `UserDefaults`: the mirror is written every two seconds and read
/// by the other process, and a suite goes through cfprefsd, which flushes on
/// its own schedule — a just-written snapshot can be invisible across the
/// boundary for a while. An atomic file write is visible the moment it returns.
///
/// The mirror is a fallback, never the source of truth: every read checks the
/// age of the snapshot, so a session that ended hours ago cannot paint its
/// numbers over the current screen.
let statsMirrorFileName = "stats-mirror.json"

struct StatsMirrorSnapshot: Codable, Equatable {
    let writtenAt: Double
    let json: String
}

enum StatsMirror {
    static func fileURL(in container: URL?) -> URL? {
        container?.appendingPathComponent(statsMirrorFileName)
    }

    static func write(json: String, into container: URL?, now: Date = Date()) {
        guard let url = fileURL(in: container) else { return }
        let snapshot = StatsMirrorSnapshot(writtenAt: now.timeIntervalSince1970, json: json)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read(from container: URL?, now: Date = Date(),
                     maxAge: TimeInterval = 10) -> String? {
        guard let url = fileURL(in: container),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(StatsMirrorSnapshot.self, from: data)
        else { return nil }
        let age = now.timeIntervalSince1970 - snapshot.writtenAt
        guard age >= 0, age <= maxAge else { return nil }
        return snapshot.json
    }

    static func clear(from container: URL?) {
        guard let url = fileURL(in: container) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Direct mirror

/// The routing state the extension actually put in force, parked in the shared
/// App Group so the app can confirm a DIRECT switch when the provider channel
/// is closed.
///
/// Why it exists: `setDirectMode` saves the profile, sends `set_direct:`, then
/// waits for the extension to say what the routes really are. That answer
/// arrives over `sendProviderMessage`, which a re-signed build is refused. The
/// switch then lands on `.silent`, and the OFF direction treats "unknown" as
/// "possibly leaking" and RECONNECTS the whole tunnel — the user's report:
/// turning DIRECT off reconnected the VPN even though the tunnel was never in
/// doubt.
///
/// The confirmation therefore has to survive the refused channel, exactly as
/// the counters do. The extension writes what it applied after every settled
/// apply; the app reads it only when the message round trips came back empty.
///
/// A FILE, not UserDefaults, for the same reason as the stats mirror: the
/// write happens inside an apply and the read happens seconds later in the
/// other process, so it must be visible the moment the write returns.
///
/// It is never the REQUESTED state: `direct` is `DirectRouteSync.applied`,
/// set only by an apply that succeeded. A snapshot can confirm an apply; it
/// can never confirm an intent.
let directMirrorFileName = "direct-mirror.json"

struct DirectMirrorSnapshot: Codable, Equatable {
    let writtenAt: Double
    let direct: Bool
}

enum DirectMirror {
    /// How far apart two clocks on the same device may read. Not drift — the
    /// app stamps its question and the extension its answer microseconds apart.
    static let skew: TimeInterval = 1.0

    static func fileURL(in container: URL?) -> URL? {
        container?.appendingPathComponent(directMirrorFileName)
    }

    static func write(direct: Bool, into container: URL?, now: Date = Date()) {
        guard let url = fileURL(in: container) else { return }
        let snapshot = DirectMirrorSnapshot(writtenAt: now.timeIntervalSince1970, direct: direct)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The applied state, or nil when this snapshot does not answer the
    /// question that was asked: never written, unreadable, written before the
    /// app asked, from the future, or older than `maxAge`.
    ///
    /// `notBefore` is the point, not the age limit: DIRECT is a state a user
    /// can sit in for hours, so an old snapshot is not stale — but one written
    /// before the request predates the apply entirely, and answering with it
    /// would report the previous outcome as this one's.
    static func read(from container: URL?, notBefore: Date, now: Date = Date(),
                     maxAge: TimeInterval = 300) -> Bool? {
        guard let url = fileURL(in: container),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(DirectMirrorSnapshot.self, from: data)
        else { return nil }
        let writtenAt = Date(timeIntervalSince1970: snapshot.writtenAt)
        guard writtenAt >= notBefore.addingTimeInterval(-skew) else { return nil }
        guard writtenAt <= now.addingTimeInterval(skew) else { return nil }
        guard now.timeIntervalSince(writtenAt) <= maxAge else { return nil }
        return snapshot.direct
    }

    static func clear(from container: URL?) {
        guard let url = fileURL(in: container) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
