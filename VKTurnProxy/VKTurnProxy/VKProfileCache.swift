// SPDX-License-Identifier: MIT
//
// VKProfileCache — persists captured-from-real-browser VK fingerprint
// to App Group container so the Go-side auto-PoW solver can substitute
// the user's actual browser_fp + device for the canned generated values.
//
// Background: VK's anti-bot scoring on captchaNotRobot.check labels our
// generated browser_fp as BOT in 94% of attempts (vpn.wifi.0.log analysis
// 2026-05-08: 62/66 fresh-fetch attempts). When the user solves a captcha
// in CaptchaWKWebView, the page's own JS computes a real browser_fp +
// device descriptor and POSTs them to captchaNotRobot.componentDone. Our
// JS hook in ContentView.swift intercepts that request body, extracts the
// values, and calls VKProfileCache.save() with them. Subsequent
// solveCaptchaPoW calls in either main app or extension load
// vk_profile.json via Go-side proxy.loadSavedVKProfile() and substitute
// these captured values, dramatically improving auto-solve success rate.
//
// Captured values are valid as long as VK doesn't rotate the underlying
// fingerprint format — empirically that's weeks-to-months. No expiry
// enforced here; if the captured profile stops working, user solves a
// new captcha manually and the freshest values overwrite. Adapted from
// cacggghp PR #162 commit b9642c6 (Moroka8) — implemented for our
// WKWebView+App Group architecture rather than their HTTP-proxy one.

import Foundation

struct VKProfileEntry: Codable {
    let device: String       // form-encoded device JSON, as VK's JS sent it
    let browser_fp: String   // VK's encoded fingerprint string
    let user_agent: String   // navigator.userAgent at capture time
    let captured_at: TimeInterval
}

enum VKProfileCache {
    private static let filename = "vk_profile.json"

    /// Directories `vk_profile.json` may live in, best first.
    ///
    /// 🚨 Not a literal `group.com.vkturnproxy.app`. The Go side reads the
    /// profile from `filepath.Dir(logFilePath)`, i.e. from the container this
    /// process was actually configured with — `AppGroup.containerURL`. A
    /// literal identifier answers nil on a re-signed build (its signature
    /// carries a different group), and every caller then behaves as if no
    /// profile existed while the real file sat one container away. That is the
    /// exact shape of "Reset Captured Browser Profile failed — check
    /// entitlements" on a sideloaded IPA.
    ///
    /// `AppGroup.allContainerURLs` is appended because app and extension can be
    /// signed into different grants; a capture written under whichever grant has
    /// the file still has to be found — and deleted — by this process.
    static var directories: [URL] {
        var dirs: [URL] = []
        if let url = AppGroup.containerURL { dirs.append(url) }
        for url in AppGroup.allContainerURLs where !dirs.contains(url) {
            dirs.append(url)
        }
        // The upstream group is normally absent from a re-signed signature, but
        // asking costs nothing and covers a container the ordered resolver left
        // out.
        if let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppGroup.canonical),
           !dirs.contains(url) {
            dirs.append(url)
        }
        return dirs
    }

    /// File URL inside the shared App Group container. Nil only when this build
    /// can reach NO container at all — in which case nothing is stored on disk
    /// and the callers below treat it as "no profile" rather than as an error.
    ///
    /// A directory that already holds a profile is preferred over the
    /// highest-ranked one, so a capture written by the OTHER process's grant is
    /// read, merged and deleted instead of being shadowed by an empty first
    /// candidate.
    private static var fileURL: URL? {
        let candidates = directories
        guard let first = candidates.first else { return nil }
        for dir in candidates {
            let url = dir.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return first.appendingPathComponent(filename)
    }

    /// Persist a captured profile. Atomic write — readers (Go side in the
    /// extension or in the main app's wgProbeVKCreds path) never observe
    /// a half-written file. Overwrites unconditionally; the freshest
    /// captured values are always preferred over older ones.
    static func save(device: String, browserFp: String, userAgent: String) {
        guard !device.isEmpty, !browserFp.isEmpty else {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.save: empty fields, skipping (device=\(device.count)c, browser_fp=\(browserFp.count)c)")
            return
        }
        guard let url = fileURL else {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.save: no App Group container — entitlement missing?")
            return
        }
        let entry = VKProfileEntry(
            device: device,
            browser_fp: browserFp,
            user_agent: userAgent,
            captured_at: Date().timeIntervalSince1970
        )
        do {
            let data = try JSONEncoder().encode(entry)
            try data.write(to: url, options: .atomic)
            SharedLogger.shared.log("[AppDebug] VKProfileCache.save: ok (device=\(device.count)c, browser_fp=\(browserFp.count)c, ua=\(userAgent.count)c) → \(url.path)")
        } catch {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.save: write failed: \(error)")
        }
    }

    /// Merge new fields into the existing profile. Empty input fields
    /// preserve the existing on-disk value (no overwrite-with-empty).
    /// Used when partial captures arrive across multiple requests:
    /// captchaNotRobot.componentDone supplies device, captchaNotRobot.check
    /// supplies browser_fp. Each capture calls update; the file
    /// accumulates a complete profile after both arrive. Atomic write,
    /// safe under concurrent reader (Go-side loadSavedVKProfile).
    static func update(device: String, browserFp: String, userAgent: String) {
        guard let url = fileURL else {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.update: no App Group container — entitlement missing?")
            return
        }
        let existing = load()
        let mergedDevice = device.isEmpty ? (existing?.device ?? "") : device
        let mergedBrowserFp = browserFp.isEmpty ? (existing?.browser_fp ?? "") : browserFp
        let mergedUA = userAgent.isEmpty ? (existing?.user_agent ?? "") : userAgent

        if mergedDevice.isEmpty && mergedBrowserFp.isEmpty {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.update: nothing to merge (no existing, no new fields)")
            return
        }

        let entry = VKProfileEntry(
            device: mergedDevice,
            browser_fp: mergedBrowserFp,
            user_agent: mergedUA,
            captured_at: Date().timeIntervalSince1970
        )
        do {
            let data = try JSONEncoder().encode(entry)
            try data.write(to: url, options: .atomic)
            // Diff-style log shows what changed: a leading "+" means this
            // call supplied a new value, " " means existing preserved.
            let deviceMark = device.isEmpty ? " " : "+"
            let fpMark = browserFp.isEmpty ? " " : "+"
            let uaMark = userAgent.isEmpty ? " " : "+"
            SharedLogger.shared.log("[AppDebug] VKProfileCache.update: ok (\(deviceMark)device=\(mergedDevice.count)c \(fpMark)browser_fp=\(mergedBrowserFp.count)c \(uaMark)ua=\(mergedUA.count)c)")
        } catch {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.update: write failed: \(error)")
        }
    }

    /// Read the captured profile. Used only for diagnostics from Swift —
    /// the actual consumer is Go-side proxy.loadSavedVKProfile() which
    /// reads the same file directly. Returns nil if missing or invalid.
    static func load() -> VKProfileEntry? {
        guard let url = fileURL else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(VKProfileEntry.self, from: data)
    }

    /// Returns true if a captured profile exists and is non-empty. Used
    /// by UI / debug surfaces that want to indicate "profile captured"
    /// state without loading the full content.
    static var hasProfile: Bool {
        guard let entry = load() else { return false }
        return !entry.device.isEmpty && !entry.browser_fp.isEmpty
    }

    /// Write a fully-formed entry verbatim. Used by BackupManager when
    /// restoring a Full Backup — preserves the original captured_at
    /// timestamp instead of resetting it to "now". Atomic write so a
    /// concurrent Go-side reader either sees the old file or the
    /// fully-replaced new one.
    static func applyFromBackup(_ entry: VKProfileEntry) throws {
        guard let url = fileURL else {
            throw BackupError.noContainer
        }
        let data = try JSONEncoder().encode(entry)
        try data.write(to: url, options: .atomic)
        SharedLogger.shared.log("[AppDebug] VKProfileCache.applyFromBackup: ok (device=\(entry.device.count)c, browser_fp=\(entry.browser_fp.count)c, ua=\(entry.user_agent.count)c, captured_at=\(Int64(entry.captured_at)))")
    }

    /// Delete the on-disk profile. Used by the "Reset Captured Browser
    /// Profile" Settings action. Idempotent — succeeds silently if the
    /// file was already absent (post-condition "no vk_profile.json
    /// exists" still holds). Distinct from `save`/`update` doing
    /// nothing on empty input — this proactively removes the file so
    /// Go-side `loadSavedVKProfile` returns nil immediately, forcing
    /// the auto-solver back to generated browser_fp.
    ///
    /// 🚨 Deletes in EVERY reachable container, and treats "no container at
    /// all" as a SUCCESS, not a failure. The post-condition is "no
    /// vk_profile.json anywhere this build could read one from", and a build
    /// whose signature grants no App Group cannot have written one in the first
    /// place — reporting that as "Reset Failed — check entitlements" sent the
    /// user hunting for a broken button when the storage layer was simply off.
    /// The UI says the difference (ContentView.handleResetProfile), because
    /// "nothing is stored" and "the stored one is gone" are different news.
    static func delete() throws {
        let dirs = directories
        guard !dirs.isEmpty else {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.delete: no App Group container in this build — nothing is stored on disk")
            return
        }
        var failures: [String] = []
        var removed = 0
        for dir in dirs {
            let url = dir.appendingPathComponent(filename)
            do {
                try FileManager.default.removeItem(at: url)
                removed += 1
                SharedLogger.shared.log("[AppDebug] VKProfileCache.delete: removed \(url.path)")
            } catch CocoaError.fileNoSuchFile {
                // Already absent here: the post-condition still holds for this
                // directory, and the next one may still hold the file.
            } catch let nsErr as NSError where nsErr.code == NSFileNoSuchFileError {
                // Same ENOENT, Foundation flavour.
            } catch {
                failures.append("\(url.path): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            throw BackupError.writeFailed("delete vk_profile.json: " + failures.joined(separator: "; "))
        }
        if removed == 0 {
            SharedLogger.shared.log("[AppDebug] VKProfileCache.delete: file already absent in all \(dirs.count) container(s)")
        }
    }
}
