import SwiftUI
import UIKit

/// First-run setup + settings. URL and token go straight to Keychain;
/// the token field never displays the stored value.
struct SettingsView: View {
    @EnvironmentObject private var engine: UploadEngine
    @Environment(\.dismiss) private var dismiss

    @State private var serverURL: String =
        KeychainStore.serverURL ?? "https://rd-kl6g0f.dev-rafi.me"
    @State private var token: String = ""
    @State private var folder: String = KeychainStore.folder
    @State private var testResult: String?
    @State private var isTesting = false
    @State private var savedCount = 0
    @StateObject private var backup = BackupManager.shared

    private var hasStoredToken: Bool { !(KeychainStore.appToken ?? "").isEmpty }
    private var canSave: Bool {
        let urlOK = serverURL.hasPrefix("https://") || serverURL.hasPrefix("http://192.168.")
        return urlOK && (hasStoredToken || !token.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("الخادم") {
                    TextField("رابط الخادم", text: $serverURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    SecureField(hasStoredToken ? "التوكن محفوظ — فارغ للإبقاء" : "التوكن",
                                text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    TextField("المجلد الافتراضي (اختياري)", text: $folder)
                        .autocorrectionDisabled()
                }

                Section {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Label("اختبار الاتصال", systemImage: "wifi")
                            Spacer()
                            if isTesting { ProgressView() }
                        }
                    }
                    .disabled(isTesting || !canSave)
                    if let testResult {
                        Text(testResult)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("يجرّب الشبكة المحلية أولاً، ثم النفق.")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { backup.isEnabled },
                        set: { value in Task { await backup.setEnabled(value) } })) {
                        Label("نسخ الجديد تلقائياً", systemImage: "photo.stack")
                    }
                    if backup.isEnabled {
                        Toggle(isOn: Binding(
                            get: { backup.wifiOnly },
                            set: { backup.setWiFiOnly($0) })) {
                            Label("Wi-Fi فقط", systemImage: "wifi")
                        }
                        Button {
                            Task { await backup.scan() }
                        } label: {
                            HStack {
                                Label("نسخ الجديد الآن", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if backup.isScanning { ProgressView() }
                            }
                        }
                        Button("رفع كل المكتبة") {
                            Task { await backup.backupAll() }
                        }
                        if !backup.statusText.isEmpty {
                            Text(backup.statusText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("النسخ التلقائي")
                } footer: {
                    Text("الجديد فقط عند التفعيل. المكرر يُتخطى بالبصمة.")
                }

                if hasStoredToken {
                    Section {
                        Button("حذف الرابط والتوكن", role: .destructive) {
                            KeychainStore.clearAll()
                            token = ""
                            testResult = nil
                        }
                    }
                }
            }
            .navigationTitle("الإعدادات")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("إلغاء") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("حفظ") { save() }
                        .disabled(!canSave)
                        .fontWeight(.semibold)
                }
            }
            .sensoryFeedback(.success, trigger: savedCount)
            .environment(\.layoutDirection, .rightToLeft)
        }
    }

    private func save() {
        KeychainStore.serverURL = APIClient.normalizedBase(serverURL)
        if !token.isEmpty { KeychainStore.appToken = token }
        KeychainStore.folder = folder
        savedCount += 1
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        Task {
            await engine.refreshConnection()
            engine.resumeQueue()
        }
        dismiss()
    }

    private func testConnection() async {
        isTesting = true
        defer { isTesting = false }
        let effectiveToken = token.isEmpty ? (KeychainStore.appToken ?? "") : token
        let lanOK = await APIClient.ping(base: SharedConstants.lanBaseURL,
                                         token: effectiveToken, timeout: 1.5)
        if lanOK {
            testResult = "المحلي يعمل ✓"
            return
        }
        let tunnelOK = await APIClient.ping(base: serverURL, token: effectiveToken,
                                            timeout: 8)
        testResult = tunnelOK ? "النفق يعمل ✓ (المحلي غير متاح)"
                              : "لا رد — تحقق من الرابط والتوكن"
    }
}
