//
//  DIONAuthorizationView.swift
//  CSQTT iOS
//
//  Вход в DION (создатель комнат) в отдельном листе.
//
//  🎯 Отдельный паспорт DION (`/auth/`), а не видео-клиент: у паспорта нет
//  проверки «мобильное приложение» и WebRTC-гейта. Токены забираем из
//  ответов auth-путей (JS-хук) и/или из доверенных cookie.
//

import SwiftUI
import WebKit

/// Результат сессии входа в DION.
enum DIONAuthResult {
    /// Запись получена и (в вызывающем коде) сохранена в Keychain.
    case harvested(DIONAuthorizationRecord)
    /// Пользователь закрыл лист, не завершив вход.
    case cancelled
}

struct DIONAuthorizationView: View {
    let onResult: (DIONAuthResult) -> Void

    @State private var finished = false
    @State private var statusText = "Войдите в аккаунт DION — он создаёт временные комнаты для VPN."

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Вход в DION").font(.headline)
                Spacer()
                Button("Отмена") { onResult(.cancelled) }
                    .font(.headline)
            }
            .padding()

            DIONAuthWKWebView(
                onTokens: { record in
                    guard !finished else { return }
                    finished = true
                    onResult(.harvested(record))
                },
                onStatus: { statusText = $0 }
            )

            Text(statusText)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(8)
        }
    }
}

/// WKWebView паспорта DION: JS-хук на auth-ответы + чтение доверенных cookie.
struct DIONAuthWKWebView: UIViewRepresentable {
    let onTokens: (DIONAuthorizationRecord) -> Void
    let onStatus: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTokens: onTokens, onStatus: onStatus)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Неперсистентное хранилище: каждый вход начинается с чистых cookie,
        // чтобы старая сессия не подменила новую.
        config.websiteDataStore = WKWebsiteDataStore.nonPersistent()
        config.userContentController.add(context.coordinator, name: DIONAuthorizationCapture.messageName)
        config.userContentController.addUserScript(WKUserScript(
            source: DIONAuthorizationCapture.tokenCaptureScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = DIONAuthorizationCapture.desktopUserAgent
        context.coordinator.webView = webView
        webView.load(URLRequest(url: DIONAuthorizationCapture.signInURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(
            forName: DIONAuthorizationCapture.messageName)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onTokens: (DIONAuthorizationRecord) -> Void
        let onStatus: (String) -> Void
        weak var webView: WKWebView?
        private var captured: DIONAuthorizationCapture.Tokens?
        private var delivered = false

        init(onTokens: @escaping (DIONAuthorizationRecord) -> Void, onStatus: @escaping (String) -> Void) {
            self.onTokens = onTokens
            self.onStatus = onStatus
        }

        // MARK: - JS → Swift

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == DIONAuthorizationCapture.messageName,
                  let body = message.body as? [String: Any],
                  let tokens = DIONAuthorizationCapture.tokens(from: body) else { return }
            captured = tokens
            onStatus("Токены получены — проверяю сессию…")
            finish()
        }

        // MARK: - Навигация

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url, let host = url.host,
                  DIONAuthorizationCapture.trustedHost(host) else { return }
            // Любая страница паспорта после auth может уже иметь cookie —
            // пробуем собрать запись и без перехвата тела ответа.
            finish()
        }

        /// Не выпускаем пользователя за пределы домена DION: вход должен
        /// происходить только на доверенных хостах.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if let host = url.host, DIONAuthorizationCapture.trustedHost(host) {
                decisionHandler(.allow)
            } else if url.scheme == "https" {
                onStatus("Переход вне DION заблокирован: \(url.host ?? "?")")
                decisionHandler(.cancel)
            } else {
                decisionHandler(.cancel)
            }
        }

        // MARK: - Сборка записи

        private func finish() {
            guard !delivered, let webView else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.delivered else { return }
                guard let candidate = DIONAuthorizationCapture.candidate(cookies: cookies, captured: self.captured),
                      let record = DIONAuthorizationCapture.record(from: candidate) else {
                    self.onStatus("Войдите в аккаунт DION — токены ещё не получены.")
                    return
                }
                self.delivered = true
                self.onStatus("Сессия DION получена.")
                self.onTokens(record)
            }
        }
    }
}