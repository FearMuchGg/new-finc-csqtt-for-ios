//
//  DIONAuthorizationView.swift
//  CSQTT iOS
//
//  Вход в DION (создатель комнат) по образцу VBridge.
//
//  🎯 Почему это не «просто WKWebView, который ждёт didFinish»: DION — SPA,
//  она входит через XHR/fetch и отдаёт сессию cookie-файлами. Access-токена
//  в cookie может не быть вовсе — только `vc-refresh-token`. Поэтому:
//   1. опрос cookie-хранилища каждые 1.2 с (а не только на didFinish);
//   2. кнопка «Сохранить сессию» — ручной сбор;
//   3. если есть только refresh — SPA замораживается и токены добываются
//      нативным `POST /platform/v1/auth/refresh/web`;
//   4. результат проверяется `GET /platform/v1/whoami` (`is_authorized` и
//      НЕ гость), иначе сохранять нельзя — комната создастся гостем.
//

import SwiftUI
import WebKit

/// Результат сессии входа в DION.
enum DIONAuthResult {
    /// Запись получена (вызывающий сохраняет её в Keychain).
    case harvested(DIONAuthorizationRecord)
    /// Пользователь закрыл лист, не завершив вход.
    case cancelled
}

struct DIONAuthorizationView: View {
    let onResult: (DIONAuthResult) -> Void

    @State private var status = "Войдите в аккаунт DION — он создаёт временные комнаты для VPN."
    @State private var error: String?
    @State private var captureRequest = 0
    @State private var isSaving = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Вход в DION").font(.headline)
                Spacer()
                if isSaving { ProgressView().padding(.trailing, 6) }
                Button(isSaving ? "Сохранение…" : "Сохранить сессию") {
                    captureRequest += 1
                }
                .disabled(isSaving)
                .padding(.trailing, 8)
                Button("Отмена") { onResult(.cancelled) }
                    .font(.headline)
            }
            .padding()

            DIONAuthWKWebView(
                captureRequest: captureRequest,
                onSession: { record in
                    onResult(.harvested(record))
                    return true
                },
                onStatus: { status = $0 },
                onError: { error = $0 },
                onBusy: { isSaving = $0 }
            )

            Text(status)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(8)
        }
        .alert("DION Authorization", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }
}

/// WKWebView паспорта DION: периодический сбор cookie, ручное сохранение,
/// обмен refresh-токена на access и проверка аккаунта.
struct DIONAuthWKWebView: UIViewRepresentable {
    let captureRequest: Int
    let onSession: (DIONAuthorizationRecord) -> Bool
    let onStatus: (String) -> Void
    let onError: (String) -> Void
    let onBusy: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSession: onSession, onStatus: onStatus, onError: onError, onBusy: onBusy)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Неперсистентное хранилище: каждый вход начинается с чистых cookie.
        config.websiteDataStore = .nonPersistent()
        // 🎯 Десктопный режим: паспорт DION не отдаёт форму мобильному клиенту.
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.userContentController.add(context.coordinator, name: DIONAuthorizationCapture.messageName)
        config.userContentController.addUserScript(WKUserScript(
            source: DIONAuthorizationCapture.tokenCaptureScript,
            injectionTime: .atDocumentStart,
            // 🚨 Не только main frame: запросы входа могут уходить из
            // вложенного фрейма (auth.dion.vc).
            forMainFrameOnly: false))

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = DIONAuthorizationCapture.desktopUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.webView = webView
        config.websiteDataStore.httpCookieStore.add(context.coordinator)
        webView.load(URLRequest(url: DIONAuthorizationCapture.signInURL))
        context.coordinator.start()
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.captureRequest != captureRequest {
            context.coordinator.captureRequest = captureRequest
            DispatchQueue.main.async { context.coordinator.harvest(manual: true) }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
        uiView.configuration.userContentController.removeScriptMessageHandler(
            forName: DIONAuthorizationCapture.messageName)
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
                             WKHTTPCookieStoreObserver, WKScriptMessageHandler {
        weak var webView: WKWebView?
        let onSession: (DIONAuthorizationRecord) -> Bool
        let onStatus: (String) -> Void
        let onError: (String) -> Void
        let onBusy: (Bool) -> Void

        var timer: Timer?
        var task: Task<Void, Never>?
        var finished = false
        var stopped = false
        var validating = false
        var pendingManual = false
        var frozen = false
        var captureRequest = 0
        var captured: DIONAuthorizationCapture.Tokens?
        var rejectedToken: String?
        var freezeCompletion: CheckedContinuation<Bool, Never>?
        var freezeID = UUID()

        /// Отдельная эфемерная сессия: cookie не должны утечь в общий URLSession
        /// и не должны дублироваться между запросами.
        let session: URLSession = {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            return URLSession(configuration: config)
        }()

        init(onSession: @escaping (DIONAuthorizationRecord) -> Bool,
             onStatus: @escaping (String) -> Void,
             onError: @escaping (String) -> Void,
             onBusy: @escaping (Bool) -> Void) {
            self.onSession = onSession
            self.onStatus = onStatus
            self.onError = onError
            self.onBusy = onBusy
        }

        func start() {
            // 🎯 Опрос: DION пишет cookie асинхронно после ответа SPA, и
            // didFinish на этом не срабатывает.
            timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                self?.harvest()
            }
        }

        func stop() {
            stopped = true
            timer?.invalidate()
            timer = nil
            task?.cancel()
            freezeCompletion?.resume(returning: false)
            freezeCompletion = nil
            session.invalidateAndCancel()
        }

        // MARK: - Навигация

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let completion = freezeCompletion, webView.url?.absoluteString == "about:blank" {
                freezeCompletion = nil
                completion.resume(returning: true)
            } else {
                harvest()
            }
        }

        /// Паспорт после входа уводит на главную `https://dion.vc/` — это уже
        /// не форма, а видео-клиент с браузерным гейтом. Не грузим его: сбор
        /// сессии и есть финал.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame?.isMainFrame == true,
               let url = navigationAction.request.url, url.scheme == "https",
               url.host == "dion.vc", url.path == "/", url.query == nil {
                decisionHandler(.cancel)
                DispatchQueue.main.async { [weak self] in self?.harvest(manual: true) }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        // MARK: - Сбор сессии

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            DispatchQueue.main.async { [weak self] in self?.harvest() }
        }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard !stopped, !frozen,
                  message.name == DIONAuthorizationCapture.messageName,
                  message.frameInfo.securityOrigin.protocol == "https",
                  [0, 443].contains(message.frameInfo.securityOrigin.port),
                  DIONAuthorizationCapture.trustedHost(message.frameInfo.securityOrigin.host),
                  let body = message.body as? [String: Any],
                  let tokens = DIONAuthorizationCapture.tokens(from: body) else { return }
            captured = tokens
            SharedLogger.shared.log("[AppDebug] DION: auth response captured (refresh: \(tokens.refresh != nil))")
            harvest()
        }

        private enum CaptureError: Error { case message(String) }

        private func report(_ message: String, manual: Bool) {
            onStatus(message)
            if manual { onError(message) }
        }

        private func headers(_ request: inout URLRequest) {
            request.setValue("https://dion.vc", forHTTPHeaderField: "Origin")
            request.setValue("https://dion.vc/", forHTTPHeaderField: "Referer")
            request.setValue(DIONAuthorizationCapture.desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        /// Обмен refresh-cookie на access-токен.
        ///
        /// 🚨 Перед обменом SPA «замораживается»: refresh-токен одноразовый и
        /// ротируется сервисом. Если браузер продолжит свой цикл, он потратит
        /// тот же токен и нативная копия станет недействительной.
        @MainActor
        private func refresh(cookies: [HTTPCookie],
                             store: WKHTTPCookieStore) async throws -> DIONAuthorizationCapture.Candidate {
            guard DIONAuthorizationCapture.refreshCookie(cookies) != nil else {
                throw CaptureError.message("Сессия DION не получена. Завершите вход и нажмите «Сохранить сессию».")
            }
            frozen = true
            if let view = webView {
                let attemptID = UUID()
                freezeID = attemptID
                let blanked = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    freezeCompletion = continuation
                    view.stopLoading()
                    view.loadHTMLString("", baseURL: nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.freezeID == attemptID, let completion = self.freezeCompletion else { return }
                        self.freezeCompletion = nil
                        completion.resume(returning: false)
                    }
                }
                guard blanked else {
                    throw CaptureError.message("Не удалось приостановить вход в DION. Попробуйте ещё раз.")
                }
            }
            try Task.checkCancellation()
            let latest: [HTTPCookie] = await withCheckedContinuation { continuation in
                store.getAllCookies { continuation.resume(returning: $0) }
            }
            guard let refreshCookie = DIONAuthorizationCapture.refreshCookie(latest) else {
                throw CaptureError.message("Сессия DION истекла. Войдите заново.")
            }
            var request = URLRequest(url: URL(string: "https://api.dion.vc/platform/v1/auth/refresh/web")!)
            request.httpMethod = "POST"
            request.httpBody = Data()
            request.timeoutInterval = 15
            var sentCookies = [refreshCookie]
            if let access = latest.first(where: {
                $0.name == "vc-access-token" &&
                DIONAuthorizationCapture.trustedHost($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            }) {
                sentCookies.append(access)
            }
            for (name, value) in HTTPCookie.requestHeaderFields(with: sentCookies) {
                request.setValue(value, forHTTPHeaderField: name)
            }
            headers(&request)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw CaptureError.message("DION не смог продлить сессию. Войдите заново.")
            }
            // Ротированные cookie сохраняем сразу: даже если разбор ниже
            // упадёт, старый refresh уже потрачен.
            let fields = http.allHeaderFields.reduce(into: [String: String]()) { result, item in
                if let name = item.key as? String { result[name] = String(describing: item.value) }
            }
            let returned = HTTPCookie.cookies(withResponseHeaderFields: fields, for: request.url!)
                .filter { DIONAuthorizationCapture.trustedHost($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
            for cookie in returned { await store.setCookie(cookie) }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let access = object?["access_token"] as? String, DIONAuthorizationCapture.token(access) else {
                throw CaptureError.message("DION не вернул access-токен. Войдите заново.")
            }
            let returnedRefresh = DIONAuthorizationCapture.refreshCookie(returned)
            if returned.contains(where: { $0.name == "vc-refresh-token" }), returnedRefresh == nil {
                throw CaptureError.message("Сессия DION истекла. Войдите заново.")
            }
            let refreshValue = returnedRefresh?.value ?? (object?["refresh_token"] as? String) ?? refreshCookie.value
            guard DIONAuthorizationCapture.token(refreshValue) else {
                throw CaptureError.message("DION вернул некорректную сессию. Войдите заново.")
            }
            captured = DIONAuthorizationCapture.Tokens(access: access, refresh: refreshValue)
            // Сохраняем и то, что пришло телом, — на случай, когда Set-Cookie
            // не пришёл вовсе.
            for (name, value) in [("vc-access-token", access), ("vc-refresh-token", refreshValue)] {
                if name == "vc-refresh-token", returnedRefresh != nil { continue }
                if let cookie = HTTPCookie(properties: [
                    .name: name, .value: value, .domain: ".dion.vc", .path: "/", .secure: "TRUE",
                ]) {
                    await store.setCookie(cookie)
                }
            }
            return DIONAuthorizationCapture.Candidate(
                access: access, refresh: refreshValue,
                refreshExpiresAt: returnedRefresh?.expiresDate?.timeIntervalSince1970)
        }

        func harvest(manual: Bool = false) {
            guard !stopped, !finished, let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
            if validating {
                pendingManual = pendingManual || manual
                return
            }
            validating = true
            onBusy(true)
            task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.validating = false
                    self.onBusy(false)
                    if self.pendingManual, !self.stopped {
                        self.pendingManual = false
                        DispatchQueue.main.async { [weak self] in self?.harvest(manual: true) }
                    }
                }
                do {
                    let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                        store.getAllCookies { continuation.resume(returning: $0) }
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    var candidate = DIONAuthorizationCapture.candidate(cookies: cookies, captured: self.captured)
                    if candidate == nil, manual {
                        self.onStatus("Сохраняю сессию DION…")
                        candidate = try await self.refresh(cookies: cookies, store: store)
                    }
                    guard var candidate else {
                        self.onStatus("Завершите вход в DION, затем нажмите «Сохранить сессию».")
                        return
                    }
                    if candidate.access == self.rejectedToken, !manual { return }
                    self.onStatus("Проверяю аккаунт DION…")
                    var request = URLRequest(url: URL(string: "https://api.dion.vc/platform/v1/whoami")!)
                    request.timeoutInterval = 15
                    self.headers(&request)
                    request.setValue("Bearer \(candidate.access)", forHTTPHeaderField: "Authorization")
                    var (data, response) = try await self.session.data(for: request)
                    if (response as? HTTPURLResponse)?.statusCode == 401, manual, !self.frozen {
                        candidate = try await self.refresh(cookies: cookies, store: store)
                        request.setValue("Bearer \(candidate.access)", forHTTPHeaderField: "Authorization")
                        (data, response) = try await self.session.data(for: request)
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let authorized = object["is_authorized"] as? Bool,
                          let guest = object["is_guest"] as? Bool else {
                        throw CaptureError.message("Не удалось проверить DION. Нажмите «Сохранить сессию» ещё раз.")
                    }
                    guard authorized, !guest else {
                        self.rejectedToken = candidate.access
                        throw CaptureError.message("Войдите именно в аккаунт DION: гостевая сессия не может создавать комнаты.")
                    }
                    if !self.frozen {
                        let latest: [HTTPCookie] = await withCheckedContinuation { continuation in
                            store.getAllCookies { continuation.resume(returning: $0) }
                        }
                        guard DIONAuthorizationCapture.candidate(cookies: latest, captured: self.captured) == candidate else {
                            self.pendingManual = self.pendingManual || manual
                            return
                        }
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    let record = DIONAuthorizationRecord(
                        authorizationID: UUID().uuidString,
                        accessToken: candidate.access,
                        refreshToken: candidate.refresh,
                        refreshExpiresAt: candidate.refreshExpiresAt)
                    guard record.isValid else {
                        throw CaptureError.message("Сессия DION истекла. Войдите заново.")
                    }
                    if self.onSession(record) {
                        self.finished = true
                        SharedLogger.shared.log("[AppDebug] DION: session verified and handed over")
                        self.webView?.stopLoading()
                        self.webView?.loadHTMLString("", baseURL: nil)
                        self.stop()
                    }
                } catch {
                    guard !Task.isCancelled, !self.stopped else { return }
                    let message: String
                    if case CaptureError.message(let text) = error { message = text }
                    else { message = "Не удалось сохранить DION. Проверьте сеть и войдите заново." }
                    SharedLogger.shared.log("[AppDebug] DION: \(message)")
                    self.report(message, manual: manual)
                    if self.frozen {
                        self.frozen = false
                        self.captured = nil
                        self.webView?.load(URLRequest(url: DIONAuthorizationCapture.signInURL))
                    }
                }
            }
        }
    }
}