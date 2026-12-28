import Contacts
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
    @State private var chargingOnly = AutoBackupStore.chargingOnly
    @State private var nightOnly = AutoBackupStore.nightOnly
    @State private var speedLimit = AutoBackupStore.speedLimitKBps
    @State private var biometricLock = AutoBackupStore.biometricLock
    @State private var travelMode = AutoBackupStore.travelMode
    @State private var mirrorPlanned = AutoBackupStore.mirrorPlanned
    @State private var contactsStatus: String?
    @State private var lanTrust = SharedConstants.lanTrustEnabled
    @State private var lanURL = SharedConstants.trustedLANBaseURL

    private var hasStoredToken: Bool { !(KeychainStore.appToken ?? "").isEmpty }
    private var canSave: Bool {
        let urlOK = APIClient.isAllowedServerURL(serverURL)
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
                    Toggle("الوثوق بعنوان الشبكة المحلية", isOn: $lanTrust)
                    if lanTrust {
                        TextField("رابط الشبكة المحلية", text: $lanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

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
                    Text("يفحص الرابط المحفوظ. الشبكة المحلية تُستخدم فقط بعد الوثوق بها.")
                }
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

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
                        Toggle(isOn: $chargingOnly) {
                            Label("شحن فقط", systemImage: "bolt.fill")
                        }
                        .onChange(of: chargingOnly) { _, value in
                            AutoBackupStore.chargingOnly = value
                            engine.resumeQueue()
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
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

                Section {
                    Toggle(isOn: $nightOnly) {
                        Label("رفع ليلي فقط (١١–٦)", systemImage: "moon.fill")
                    }
                    .onChange(of: nightOnly) { _, value in
                        AutoBackupStore.nightOnly = value
                        engine.resumeQueue()
                    }
                    Picker(selection: $speedLimit) {
                        Text("بلا حد").tag(0)
                        Text("٢٥٦ KB/ث").tag(256)
                        Text("٥١٢ KB/ث").tag(512)
                        Text("١ MB/ث").tag(1024)
                        Text("٢ MB/ث").tag(2048)
                    } label: {
                        Label("حد السرعة", systemImage: "speedometer")
                    }
                    .onChange(of: speedLimit) { _, value in
                        AutoBackupStore.speedLimitKBps = value
                    }
                    Toggle(isOn: $travelMode) {
                        Label("وضع السفر", systemImage: "airplane")
                    }
                    .onChange(of: travelMode) { _, value in
                        AutoBackupStore.travelMode = value
                        engine.resumeQueue()
                    }
                } header: {
                    Text("وضع التوفير والسفر")
                } footer: {
                    Text("السفر يوقف النسخ التلقائي كلياً. اليدوي يشتغل عادي.")
                }
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

                Section {
                    Toggle(isOn: $biometricLock) {
                        Label("قفل بالبصمة أو الوجه", systemImage: "faceid")
                    }
                    .onChange(of: biometricLock) { _, value in
                        if value, !BiometricGate.canEnableLock() {
                            biometricLock = false
                            AutoBackupStore.biometricLock = false
                            return
                        }
                        AutoBackupStore.biometricLock = value
                    }
                    Button {
                        Task { await backupContacts() }
                    } label: {
                        Label("نسخ جهات الاتصال", systemImage: "person.crop.circle.badge.plus")
                    }
                    if let contactsStatus {
                        Text(contactsStatus)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("حماية ونسخ")
                }
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

                Section {
                    Toggle(isOn: $mirrorPlanned) {
                        Label("نسخة مرآة ثانية", systemImage: "doc.on.doc.fill")
                    }
                    .onChange(of: mirrorPlanned) { _, value in
                        AutoBackupStore.mirrorPlanned = value
                    }
                } header: {
                    Text("المرآة")
                } footer: {
                    Text("جاهزة بالتصميم. التفعيل يحتاج حساب تيليجرام ثانياً منك — ما نخترع حساباً.")
                }
                .listRowBackground(
                    Color(.secondarySystemBackground).opacity(0.55))

                if hasStoredToken {
                    Section {
                        Button("حذف الرابط والتوكن", role: .destructive) {
                            KeychainStore.clearAll()
                            token = ""
                            testResult = nil
                        }
                    }
                    .listRowBackground(
                        Color(.secondarySystemBackground).opacity(0.55))
                }
            }
            .scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .tint(Color.rafiViolet)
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

    /// Export all contacts as one vCard and queue it like any file.
    private func backupContacts() async {
        let store = CNContactStore()
        let granted = await withCheckedContinuation { continuation in
            store.requestAccess(for: .contacts) { ok, _ in
                continuation.resume(returning: ok)
            }
        }
        guard granted else {
            contactsStatus = "لا إذن لجهات الاتصال"
            return
        }
        do {
            let keys: [CNKeyDescriptor] = [
                CNContactVCardSerialization.descriptorForRequiredKeys(),
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            var contacts: [CNContact] = []
            try store.enumerateContacts(with: request) { contact, _ in
                contacts.append(contact)
            }
            let data = try CNContactVCardSerialization.data(with: contacts)
            let name = "جهات-الاتصال-\(Self.dateStamp()).vcf"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(name)
            try data.write(to: url)
            await engine.addFiles(urls: [url], folder: "جهات الاتصال")
            contactsStatus = "أُضيفت \(contacts.count) جهة للقائمة"
        } catch {
            contactsStatus = APIClient.friendly(error)
        }
    }

    private static func dateStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func save() {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = APIClient.normalizedBase(serverURL)
        guard KeychainStore.saveCredentials(
            url: url, token: cleanToken.isEmpty ? nil : cleanToken) else {
            testResult = "تغيّر الرابط — أدخل التوكن من جديد"
            return
        }
        SharedConstants.lanTrustEnabled = lanTrust
        if lanTrust {
            SharedConstants.trustedLANBaseURL = APIClient.normalizedBase(lanURL)
        }
        APIClient.invalidateResolvedBase()
        KeychainStore.folder = folder.trimmingCharacters(in: .whitespaces)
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
        if lanTrust {
            let lanOK = await APIClient.ping(base: lanURL,
                                             token: effectiveToken, timeout: 1.5)
            if lanOK {
                testResult = "المحلي يعمل ✓"
                return
            }
        }
        let tunnelOK = await APIClient.ping(base: serverURL, token: effectiveToken,
                                            timeout: 8)
        testResult = tunnelOK ? "الخادم يعمل ✓"
                              : "لا رد — تحقق من الرابط والتوكن"
    }
}
