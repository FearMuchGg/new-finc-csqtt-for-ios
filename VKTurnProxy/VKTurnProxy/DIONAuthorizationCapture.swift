//
//  DIONAuthorizationCapture.swift
//  CSQTT iOS
//
//  Перехват токенов при входе в DION.
//
//  🎯 DION отдаёт access/refresh-токены в ответах своего passport-а, а не в
//  URL. Поэтому мы (а) читаем доверенные cookie `vc-access-token` /
//  `vc-refresh-token` и (б) наблюдаем успешные auth-ответы через JS-хук на
//  fetch/XHR — БЕЗ чтения паролей, тел запросов и произвольного хранилища.
//

import Foundation

enum DIONAuthorizationCapture {
    /// Десктопный UA: passport DION открывает форму только «обычному»
    /// браузеру, а WKWebView на iPhone представляется мобильным клиентом.
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// Отдельный паспорт, а не видео-клиент: у него нет гейта по мобильному
    /// приложению и WebRTC.
    static let signInURL = URL(string: "https://dion.vc/auth/?referrer=https%3A%2F%2Fdion.vc%2F")!

    /// Имя message handler, которым JS присылает токены в Swift.
    static let messageName = "dionAuthorization"

    private static let trustedHosts: Set<String> = ["dion.vc", "api.dion.vc", "api-clients.dion.vc", "auth.dion.vc"]

    static func trustedHost(_ host: String) -> Bool {
        trustedHosts.contains(host.lowercased())
    }

    /// Только эти пути считаются выдачей сессии.
    private static let authPaths: Set<String> = [
        "/v2/users/login/web", "/platform/v1/auth/refresh/web",
        "/platform/v1/auth/login/qr-code/hash", "/platform/v2/auth/auth-providers/dion/login/password",
        "/platform/v1/auth/auth-providers/dion/login", "/platform/v1/auth/auth-providers/dion/login/hash",
        "/platform/v2/auth/auth-providers/dion/login",
        "/platform/v2/auth/auth-providers/dion/login/hash", "/platform/v2/auth/login/hash/mobile",
    ]

    static func authEndpoint(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host, trustedHost(host) else { return false }
        return authPaths.contains(url.path)
    }

    struct Tokens: Equatable {
        let access: String
        let refresh: String?
    }

    struct Candidate: Equatable {
        let access: String
        let refresh: String
        let refreshExpiresAt: Double?
    }

    static func token(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 65_536 &&
            !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Разбор сообщения JS: `{endpoint, access_token[, refresh_token]}`.
    static func tokens(from body: [String: Any]) -> Tokens? {
        guard let source = body["endpoint"] as? String, let url = URL(string: source), authEndpoint(url),
              let access = body["access_token"] as? String, token(access) else { return nil }
        let refresh = body["refresh_token"] as? String
        if let refresh, !token(refresh) { return nil }
        return Tokens(access: access, refresh: refresh)
    }

    /// Итог входа: приоритет — перехваченный ответ, затем cookie.
    static func candidate(cookies: [HTTPCookie], captured: Tokens?, now: Date = Date()) -> Candidate? {
        let trusted = trustedCookies(cookies, now: now)
        let refreshCookie = trusted.first { $0.name == "vc-refresh-token" }
        guard let access = captured?.access ?? trusted.first(where: { $0.name == "vc-access-token" })?.value,
              let refresh = captured?.refresh ?? refreshCookie?.value else { return nil }
        return Candidate(access: access, refresh: refresh,
                         refreshExpiresAt: refreshCookie?.value == refresh ? refreshCookie?.expiresDate?.timeIntervalSince1970 : nil)
    }

    /// Собирает запись из результата входа.
    static func record(from candidate: Candidate) -> DIONAuthorizationRecord? {
        // Идентификатор записи — хэш access-токена: при повторном входе он
        // меняется, и Go понимает, что сессию сменили.
        let identifier = String(abs(candidate.access.hashValue))
        let record = DIONAuthorizationRecord(
            authorizationID: identifier,
            accessToken: candidate.access,
            refreshToken: candidate.refresh,
            refreshExpiresAt: candidate.refreshExpiresAt)
        return record.isWellFormed ? record : nil
    }

    /// Cookie-обновитель сессии.
    ///
    /// 🎯 DION отдаёт `vc-access-token` не всегда сразу: после входа в cookie
    /// может лежать ТОЛЬКО `vc-refresh-token`. Именно по нему мы добываем
    /// access нативным запросом (см. DIONAuthorizationView.refresh), поэтому
    /// этот поиск — отдельная функция, а не часть candidate.
    static func refreshCookie(_ cookies: [HTTPCookie], now: Date = Date()) -> HTTPCookie? {
        trustedCookies(cookies, now: now).first { $0.name == "vc-refresh-token" }
    }

    private static func trustedCookies(_ cookies: [HTTPCookie], now: Date = Date()) -> [HTTPCookie] {
        cookies.filter {
            trustedHost($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) &&
                ($0.expiresDate.map { $0 > now } ?? true) && token($0.value)
        }.sorted {
            $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).count <
                $1.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).count
        }
    }

    /// JS-хук: наблюдает успешные auth-ответы и отдаёт токены в Swift.
    ///
    /// 🚨 Не читает пароли, не меняет запросы, не сканирует storage:
    /// перехватываются только тела ответов на известные auth-пути DION.
    static let tokenCaptureScript = #"""
    (() => {
      if (window.__csqttDIONAuthCapture) return;
      window.__csqttDIONAuthCapture = true;
      const hosts = new Set(['dion.vc', 'api.dion.vc', 'api-clients.dion.vc', 'auth.dion.vc']);
      if (!hosts.has(location.hostname)) return;
      // DION проверяет platform/maxTouchPoints при детекте iOS/iPadOS.
      // Держим сигналы согласованными с десктопным content mode WKWebView.
      try { Object.defineProperty(navigator, 'platform', {get: () => 'MacIntel', configurable: true}); } catch (_) {}
      try { Object.defineProperty(navigator, 'maxTouchPoints', {get: () => 0, configurable: true}); } catch (_) {}
      const paths = new Set(['/v2/users/login/web', '/platform/v1/auth/refresh/web',
        '/platform/v1/auth/login/qr-code/hash', '/platform/v2/auth/auth-providers/dion/login/password',
        '/platform/v1/auth/auth-providers/dion/login', '/platform/v1/auth/auth-providers/dion/login/hash',
        '/platform/v2/auth/auth-providers/dion/login',
        '/platform/v2/auth/auth-providers/dion/login/hash', '/platform/v2/auth/login/hash/mobile']);
      function allowed(source) {
        try {
          const u = new URL(source, location.href);
          return u.protocol === 'https:' && !u.username && !u.password &&
            (!u.port || u.port === '443') && hosts.has(u.hostname) && paths.has(u.pathname);
        } catch (_) { return false; }
      }
      function capture(source, body) {
        if (!allowed(source) || !body || typeof body.access_token !== 'string' || !body.access_token) return;
        const result = {endpoint: source, access_token: body.access_token};
        if (typeof body.refresh_token === 'string' && body.refresh_token) result.refresh_token = body.refresh_token;
        try { window.webkit.messageHandlers.dionAuthorization.postMessage(result); } catch (_) {}
      }
      if (typeof window.fetch === 'function') {
        const original = window.fetch;
        window.fetch = function() {
          return original.apply(this, arguments).then(response => {
            if (response.ok && allowed(response.url)) {
              response.clone().json().then(body => capture(response.url, body)).catch(() => {});
            }
            return response;
          });
        };
      }
      if (typeof XMLHttpRequest !== 'undefined') {
        const send = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function() {
          this.addEventListener('load', () => {
            if (this.status < 200 || this.status >= 300 || !allowed(this.responseURL)) return;
            try {
              const body = this.responseType === 'json' ? this.response :
                (!this.responseType || this.responseType === 'text') ? JSON.parse(this.responseText) : null;
              capture(this.responseURL, body);
            } catch (_) {}
          }, {once: true});
          return send.apply(this, arguments);
        };
      }
    })();
    """#
}