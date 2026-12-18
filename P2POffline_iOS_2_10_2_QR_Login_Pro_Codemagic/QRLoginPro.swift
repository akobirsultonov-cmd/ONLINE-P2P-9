import SwiftUI
import AVFoundation
import LocalAuthentication
import Security

// QR Login Pro: approval requests are authenticated with an iPhone-specific
// 192-bit random secret stored in the iOS Keychain, never in a QR image.
private enum QRConfig {
    static let site = URL(string: "https://p2p-admin.online")!
    static let keychainAccount = "qr-login-pro-device-v1"
}

private enum QRKeychain {
    static func load() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "com.unistyle.p2poffline.qrlogin",
                                kSecAttrAccount as String: QRConfig.keychainAccount,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) -> Bool {
        guard let data = token.data(using: .utf8) else { return false }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "com.unistyle.p2poffline.qrlogin",
                                   kSecAttrAccount as String: QRConfig.keychainAccount]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func clear() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: "com.unistyle.p2poffline.qrlogin",
                       kSecAttrAccount as String: QRConfig.keychainAccount] as CFDictionary)
    }
}

private struct QRServerRequest: Decodable {
    let agent: String
    let expiresAt: Int
}

private struct QRPair: Equatable {
    let id: String
    let approval: String

    init(_ text: String) throws {
        guard let url = URL(string: text), url.scheme == "https", url.host == QRConfig.site.host,
              (url.path.isEmpty || url.path == "/") else { throw QRFailure.message("Это не QR-код P2P Offline") }
        let fragment = URLComponents(string: text)?.fragment ?? ""
        guard let value = URLComponents(string: "https://local.invalid/?" + fragment)?
            .queryItems?.first(where: { $0.name == "qrApprove" })?.value else {
            throw QRFailure.message("QR-код не содержит запроса входа")
        }
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              pieces[0].range(of: "^[0-9a-f-]{36}$", options: .regularExpression) != nil,
              pieces[1].range(of: "^[0-9a-f]{48}$", options: .regularExpression) != nil else {
            throw QRFailure.message("Некорректный QR-код")
        }
        id = String(pieces[0]); approval = String(pieces[1])
    }
}

private enum QRFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

@MainActor
private final class QRLoginService: ObservableObject {
    @Published var connected = QRKeychain.load() != nil
    @Published var busy = false
    @Published var message: String?
    @Published var request: QRServerRequest?
    @Published var pair: QRPair?

    private func perform<T: Decodable>(_ path: String, body: [String: String], token: String? = nil) async throws -> T {
        let url = QRConfig.site.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let token { req.setValue("QRDevice \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw QRFailure.message("Нет ответа сервера") }
        guard (200...299).contains(http.statusCode) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let detail = (json?["error"] as? String) ?? (json?["detail"] as? String)
            throw QRFailure.message(detail ?? "Ошибка сервера HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct Acknowledgement: Decodable { let ok: Bool }

    func enroll(password: String, name: String) async {
        guard !busy else { return }
        busy = true; message = nil
        defer { busy = false }
        guard !password.isEmpty else { message = "Введите пароль администратора"; return }
        var data = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, data.count, &data) == errSecSuccess else {
            message = "Не удалось создать защищённый ключ устройства"; return
        }
        let token = data.map { String(format: "%02x", $0) }.joined()
        do {
            let _: Acknowledgement = try await perform("api/qr/native/register", body: ["password": password, "name": name, "token": token])
            guard QRKeychain.save(token) else {
                // Server-side device exists but cannot be used. User can enroll again after fixing Keychain.
                message = "Сервер добавил устройство, но не удалось сохранить ключ в Keychain. Не используйте QR-вход на этом устройстве."
                return
            }
            connected = true
            message = "iPhone подключён. Теперь можно сканировать QR-код на компьютере."
        } catch { message = error.localizedDescription }
    }

    func check(_ text: String) async {
        guard !busy else { return }
        busy = true; message = nil; request = nil; pair = nil
        defer { busy = false }
        do {
            let p = try QRPair(text)
            guard let token = QRKeychain.load() else { throw QRFailure.message("Сначала подключите этот iPhone") }
            let r: QRServerRequest = try await perform("api/qr/native/request", body: ["id": p.id, "approval": p.approval], token: token)
            guard r.expiresAt > Int(Date().timeIntervalSince1970) else { throw QRFailure.message("QR-код уже истёк") }
            pair = p; request = r
        } catch { message = error.localizedDescription }
    }

    func decide(approve: Bool) async {
        guard !busy, let pair, let token = QRKeychain.load() else { return }
        busy = true; message = nil
        defer { busy = false }
        do {
            if approve {
                let context = LAContext()
                var error: NSError?
                guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
                    throw QRFailure.message("Для разрешения входа включите код-пароль iPhone")
                }
                let success = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
                    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Подтвердить вход в P2P Offline на компьютере") { success, error in
                        if let error { c.resume(throwing: error) } else { c.resume(returning: success) }
                    }
                }
                guard success else { throw QRFailure.message("Подтверждение отменено") }
            }
            let _: Acknowledgement = try await perform("api/qr/native/approval", body: ["id": pair.id, "approval": pair.approval, "action": approve ? "approve" : "deny"], token: token)
            request = nil; self.pair = nil
            message = approve ? "Вход на компьютере разрешён" : "Вход отклонён"
        } catch { message = error.localizedDescription }
    }

    func disconnect() async {
        guard !busy, let token = QRKeychain.load() else { return }
        busy = true; message = nil
        defer { busy = false }
        do {
            let _: Acknowledgement = try await perform("api/qr/native/revoke", body: [:], token: token)
            QRKeychain.clear(); connected = false; request = nil; pair = nil
            message = "Доверенный iPhone отключён"
        } catch { message = error.localizedDescription }
    }
}

private final class QRScannerCoordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var didScan: (String) -> Void
    var handled = false
    init(_ didScan: @escaping (String) -> Void) { self.didScan = didScan }
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !handled, let code = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = code.stringValue else { return }
        handled = true
        DispatchQueue.main.async { self.didScan(value) }
    }
}

private struct QRScanner: UIViewRepresentable {
    let onScan: (String) -> Void
    func makeCoordinator() -> QRScannerCoordinator { QRScannerCoordinator(onScan) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .black
        let session = AVCaptureSession()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return view }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return view }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = UIScreen.main.bounds
        view.layer.addSublayer(layer)
        // Do not block SwiftUI rendering with camera startup.
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        QRScannerSessions.store(session, for: view)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView.layer.sublayers?.first as? AVCaptureVideoPreviewLayer)?.frame = uiView.bounds
    }
    static func dismantleUIView(_ uiView: UIView, coordinator: QRScannerCoordinator) {
        if let session = QRScannerSessions.remove(for: uiView) {
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        }
    }
}

private enum QRScannerSessions {
    // Keep capture session alive while its preview is presented.
    static var sessions: [ObjectIdentifier: AVCaptureSession] = [:]
    static func store(_ session: AVCaptureSession, for view: UIView) { sessions[ObjectIdentifier(view)] = session }
    static func remove(for view: UIView) -> AVCaptureSession? { sessions.removeValue(forKey: ObjectIdentifier(view)) }
}

struct QRLoginProView: View {
    @StateObject private var qr = QRLoginService()
    @State private var deviceName = "Мой iPhone"
    @State private var password = ""
    @State private var showScanner = false
    @State private var cameraAuthorized = false
    @State private var showDisconnect = false
    @State private var manualLink = ""
    @State private var showManualInput = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(AppTheme.green)
                        .frame(width: 55, height: 55)
                        .background(AppTheme.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
                    VStack(alignment: .leading, spacing: 5) {
                        Text("QR Login Pro").font(.headline)
                        Text("Вход на компьютере с подтверждением на iPhone")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 8)
            }

            if !qr.connected {
                Section("Подключить доверенный iPhone") {
                    TextField("Название устройства", text: $deviceName)
                    SecureField("Пароль администратора сайта", text: $password)
                        .textContentType(.password)
                    Button {
                        let pass = password
                        password = ""
                        Task { await qr.enroll(password: pass, name: deviceName) }
                    } label: {
                        Label("Подключить iPhone", systemImage: "checkmark.shield.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(qr.busy || password.isEmpty || deviceName.trimmingCharacters(in: .whitespaces).isEmpty)
                    Text("Введите пароль от p2p-admin.online один раз. Уникальный ключ этого iPhone будет сохранён в Keychain, а не в финансовой базе приложения.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section("Ваше устройство") {
                    Label("Подключено для подтверждения QR-входов", systemImage: "checkmark.shield.fill")
                        .foregroundStyle(AppTheme.green)
                    Button {
                        Task { await requestCamera() }
                    } label: {
                        Label("Сканировать QR с компьютера", systemImage: "qrcode.viewfinder")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .disabled(qr.busy)
                    Button("Вставить QR-ссылку вручную") { showManualInput = true }
                    Button(role: .destructive) { showDisconnect = true } label: {
                        Label("Отключить этот iPhone", systemImage: "iphone.slash")
                    }
                }
                if let request = qr.request {
                    Section("Запрос на вход") {
                        Label("Подтверждайте только свой вход", systemImage: "exclamationmark.shield")
                            .foregroundStyle(.orange)
                        LabeledContent("Компьютер", value: request.agent)
                        LabeledContent("Действителен до", value: Date(timeIntervalSince1970: TimeInterval(request.expiresAt)).formatted(date: .omitted, time: .shortened))
                        Button {
                            Task { await qr.decide(approve: true) }
                        } label: {
                            Label("Разрешить вход", systemImage: "checkmark.shield.fill")
                                .frame(maxWidth: .infinity)
                        }.disabled(qr.busy)
                        Button(role: .destructive) {
                            Task { await qr.decide(approve: false) }
                        } label: {
                            Label("Отклонить", systemImage: "xmark.shield")
                                .frame(maxWidth: .infinity)
                        }.disabled(qr.busy)
                    }
                }
            }

            if qr.busy { Section { HStack { ProgressView(); Text("Проверка…").foregroundStyle(.secondary) } } }
            if let message = qr.message {
                Section { Text(message).font(.subheadline).foregroundStyle(qr.request == nil && qr.connected ? AppTheme.green : .primary) }
            }
            Section {
                Text("QR-код обновляется на компьютере каждые 5 минут. Сканирование само по себе не разрешает вход — требуется подтверждение Face ID или кодом iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("QR Login Pro")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showScanner) {
            NavigationStack {
                QRScanner { value in
                    showScanner = false
                    Task { await qr.check(value) }
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Сканировать QR")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Закрыть") { showScanner = false } } }
            }
        }
        .alert("Отключить устройство?", isPresented: $showDisconnect) {
            Button("Отключить", role: .destructive) { Task { await qr.disconnect() } }
            Button("Отмена", role: .cancel) {}
        } message: { Text("После отключения подтверждать новые QR-входы с этого iPhone будет нельзя.") }
        .alert("Вставить QR-ссылку", isPresented: $showManualInput) {
            TextField("https://p2p-admin.online/#qrApprove=...", text: $manualLink)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Проверить") { Task { await qr.check(manualLink) }; manualLink = "" }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Используйте ссылку только с вашего компьютера.") }
    }

    @MainActor private func requestCamera() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized { showScanner = true; return }
        if status == .notDetermined {
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            if allowed { showScanner = true }
            else { qr.message = "Разрешите доступ к камере в настройках iPhone" }
        } else { qr.message = "Разрешите доступ к камере для P2P Offline в настройках iPhone" }
    }
}
