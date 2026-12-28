import SwiftUI
import UIKit

/// «تحكم» tab: hold the mic, say the command, it runs.
/// Name + one short line; everything else behind شرح الأداة.
struct ControlView: View {
    @ObservedObject private var session = ControlSession.shared
    @ObservedObject private var speech = ControlSession.shared.speech
    @State private var typedCommand = ""
    @State private var showSettings = false
    @State private var showHelp = false
    @State private var pressing = false

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        header
                        statusPill
                        transcriptCard
                        micButton
                        continuousButton
                        typedRow
                        if !session.history.isEmpty {
                            historySection
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .accessibilityLabel("إعدادات التحكم")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("شرح الأداة") { showHelp = true }
                        .font(.footnote.weight(.semibold))
                }
            }
            .sheet(isPresented: $showSettings) { ControlSettingsView() }
            .sheet(isPresented: $showHelp) { ControlHelpView() }
            .onAppear {
                if session.startRequested {
                    session.startRequested = false
                }
            }
            .onChange(of: speech.isListening) { _, listening in
                // Continuous mode warms up once itself; a second
                // warmup here would churn the session mid-loop.
                if listening, !session.continuousActive {
                    session.warmup(source: "tab")
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("تحكم")
                .font(.largeTitle.bold())
                .foregroundStyle(LinearGradient.rafiGradient)
            Text("اضغط وكلّم، أو فعّل الوضع المستمر وضل احجي")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            Text(statusText)
                .font(.footnote.weight(.semibold))
                .lineLimit(2)
            Spacer()
            if session.state.isBusy {
                Button("إيقاف", role: .destructive) {
                    if session.continuousActive {
                        session.stopContinuous(speech: speech)
                    } else {
                        speech.cancel()
                    }
                    session.stop()
                }
                .font(.footnote.weight(.bold))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassCard(cornerRadius: 16)
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        switch session.state {
        case .done(let message), .failed(let message):
            return message
        case .sending, .retrying:
            // Execution/retry outranks "يسمعك" so the result of the
            // loop is never hidden behind the listening label.
            return session.state.arabicLabel
        default:
            return speech.isListening
                ? "يسمعك…" : session.state.arabicLabel
        }
    }

    private var statusColor: Color {
        if speech.isListening { return .rafiPink }
        switch session.state {
        case .idle, .done: return .rafiCyan
        case .warming, .sending, .listening, .retrying: return .orange
        case .failed: return .red
        }
    }

    private var transcriptCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(speech.transcript.isEmpty
                 ? "كلامك يظهر هنا" : speech.transcript)
                .font(.body)
                .foregroundStyle(speech.transcript.isEmpty
                                 ? .tertiary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if let error = speech.errorText {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(minHeight: 76, alignment: .topLeading)
        .glassCard(cornerRadius: 20)
    }

    /// Push-to-talk: press and hold, release to send.
    private var micButton: some View {
        ZStack {
            Circle()
                .fill(LinearGradient.rafiGradient)
                .frame(width: 104, height: 104)
                .scaleEffect(pressing ? 1.12 : 1)
                .shadow(color: Color.rafiViolet.opacity(0.35),
                        radius: pressing ? 22 : 12, y: 6)
            Image(systemName: speech.isListening ? "waveform" : "mic.fill")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
                .symbolEffect(.pulse, isActive: speech.isListening)
        }
        .animation(.spring(duration: 0.25), value: pressing)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    // Push-to-talk must not tear down the continuous
                    // engine; its button owns stopping that mode.
                    guard !pressing, !session.continuousActive else {
                        return
                    }
                    pressing = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await speech.start() }
                }
                .onEnded { _ in
                    guard pressing else { return }
                    pressing = false
                    let command = speech.stop()
                    if !command.isEmpty {
                        session.send(command: command, source: "tab")
                    }
                }
        )
        .accessibilityLabel("اضغط مطوّلاً وتكلّم")
        .accessibilityAddTraits(.isButton)
    }

    private var continuousButton: some View {
        Button {
            if session.continuousActive {
                session.stopContinuous(speech: speech)
            } else {
                UIImpactFeedbackGenerator(style: .medium)
                    .impactOccurred()
                session.startContinuous(speech: speech)
            }
        } label: {
            Label(session.continuousActive
                  ? "إيقاف الوضع المستمر" : "وضع مستمر: احجي وينفّذ",
                  systemImage: session.continuousActive
                  ? "stop.circle.fill" : "waveform.circle.fill")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .buttonStyle(.borderedProminent)
        .tint(session.continuousActive ? .red : Color.rafiViolet)
    }

    private var typedRow: some View {
        HStack(spacing: 10) {
            TextField("أو اكتب الأمر", text: $typedCommand, axis: .vertical)
                .lineLimit(1...3)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5),
                            in: RoundedRectangle(cornerRadius: 14))
            Button {
                let command = typedCommand
                typedCommand = ""
                session.send(command: command, source: "tab")
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.rafiViolet)
            }
            .disabled(typedCommand.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("تنفيذ")
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("السابق")
                    .font(.headline)
                Spacer()
                Button("مسح") { session.clearHistory() }
                    .font(.footnote)
            }
            ForEach(session.history) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: entry.succeeded
                          ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(entry.succeeded
                                         ? Color.rafiCyan : Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.command)
                            .font(.subheadline.weight(.semibold))
                        Text(entry.outcome)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Text(entry.date, style: .time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                .glassCard(cornerRadius: 16)
            }
        }
    }
}

// MARK: - Settings

struct ControlSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var baseURL = ControlKeychain.baseURL ?? ""
    @State private var token = ""
    @State private var groqKey = ""
    @State private var groqModel =
        UserDefaults.standard.string(forKey: "control.groqModel") ?? ""
    @State private var experimental = ControlFeatureFlag.isEnabled
    @State private var routeStatus = ""
    @State private var saveError = ""
    @State private var pairing = false

    private var hasToken: Bool { !(ControlKeychain.token ?? "").isEmpty }
    private var hasGroqKey: Bool { !(ControlKeychain.groqKey ?? "").isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section("التحكم") {
                    TextField("رابط التحكم", text: $baseURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    SecureField(hasToken ? "مقترن — فارغ للإبقاء" : "رمز الاقتران (٦ أرقام)",
                                text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                }
                Section {
                    Toggle("تجريبي: تحكم من الهاتف نفسه", isOn: $experimental)
                        .onChange(of: experimental) { _, value in
                            ControlFeatureFlag.isEnabled = value
                        }
                    if experimental {
                        SecureField(hasGroqKey
                                    ? "مفتاح Groq محفوظ — فارغ للإبقاء"
                                    : "مفتاح Groq", text: $groqKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .environment(\.layoutDirection, .leftToRight)
                        TextField("نموذج Groq", text: $groqModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .environment(\.layoutDirection, .leftToRight)
                        Button("فحص المسار") {
                            Task {
                                routeStatus =
                                    await ControlExperimental.routeStatus()
                            }
                        }
                        if !routeStatus.isEmpty {
                            Text(routeStatus).font(.footnote)
                        }
                    }
                } footer: {
                    if saveError.isEmpty {
                        Text("التجريبي مطفأ افتراضياً. تشغيله لا يغيّر التوقيع ولا يستهلك خانة؛ أي خطوة توقيع لاحقة تُعرض عليك قبلها.")
                    } else {
                        Text(saveError).foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .tint(Color.rafiViolet)
            .navigationTitle("إعدادات التحكم")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("إلغاء") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("حفظ") { save() }
                        .fontWeight(.semibold)
                        .disabled(pairing)
                }
            }
            .environment(\.layoutDirection, .rightToLeft)
        }
    }

    private func save() {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        // http only to private addresses; https anywhere. A public
        // http URL would send the scoped token in cleartext.
        if !base.isEmpty && !ControlEndpointValidator.isValidBaseURL(base) {
            saveError = "الرابط غير صالح: https، أو http لعنوان خاص فقط"
            return
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPairingCode = ControlEndpointValidator.isValidPairingCode(cleanToken)
        if !cleanToken.isEmpty && !isPairingCode &&
            !ControlEndpointValidator.isValidToken(cleanToken) {
            saveError = "أدخل رمز الاقتران من ٦ أرقام"
            return
        }
        if isPairingCode {
            guard !base.isEmpty else {
                saveError = "أدخل رابط التحكم أولاً"
                return
            }
            guard !pairing else { return }
            pairing = true
            saveError = "جارٍ الاقتران…"
            Task { @MainActor in
                defer { pairing = false }
                do {
                    let exchanged = try await ControlAPIClient.pair(
                        base: base, code: cleanToken)
                    ControlKeychain.baseURL = base
                    ControlKeychain.token = exchanged
                    finishSave()
                } catch {
                    saveError = ControlSession.friendly(error)
                }
            }
            return
        }
        saveError = ""
        ControlKeychain.baseURL = base.isEmpty ? nil : base
        if !cleanToken.isEmpty { ControlKeychain.token = cleanToken }
        finishSave()
    }

    private func finishSave() {
        let cleanGroq = groqKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanGroq.isEmpty { ControlKeychain.groqKey = cleanGroq }
        UserDefaults.standard.set(
            groqModel.trimmingCharacters(in: .whitespacesAndNewlines),
            forKey: "control.groqModel")
        dismiss()
    }
}

// MARK: - Help (the one explanation button)

struct ControlHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("تحكم")
                        .font(.title.bold())
                    Text("اضغط مطوّلاً على المايك، كلّم، واتركه — ينفّذ أمرك مباشرة.")
                    Group {
                        Text("الضغط المطوّل على الزر العائم")
                            .font(.headline)
                        Text("١. افتح اختصارات وأنشئ اختصاراً يشغّل «بدء التحكم» من RafiDrive.")
                        Text("٢. الإعدادات ← تسهيلات الاستخدام ← اللمس ← AssistiveTouch.")
                        Text("٣. خصّص «الضغط المطوّل» لتشغيل الاختصار. النقرة الواحدة تبقى كما هي.")
                        Text("أو كلّم سيري: «بدء التحكم في RafiDrive».")
                    }
                    Group {
                        Text("وضع مستمر: احجي وينفّذ")
                            .font(.headline)
                        Text("فعّله واحجي أمراً أمراً، واصبر لحظة بين أمر وأمر — ينفّذ ويرجع يسمعك وحده.")
                        Text("گول «كافي» أو «خلص» أو «انتهى» للإيقاف، ويوقف وحده بعد ٣٠ ثانية سكوت.")
                        Text("إذا انقطع الاتصال قبل ما يوصل الأمر يعيد المحاولة وحده؛ وإذا يمكن الأمر تنفّذ يگلك تأكد وما يعيده.")
                    }
                    Group {
                        Text("ملاحظات")
                            .font(.headline)
                        Text("• الإيقاف يوقف الانتظار هنا؛ أمر بدأ تنفيذه فعلاً يكمل.")
                        Text("• كلام الشاشة لا يُعامل كأمر منك أبداً.")
                        Text("• التجريبي في الإعدادات مطفأ؛ لا تحذف LocalDevVPN أبداً.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .background(AuroraBackground())
            .navigationTitle("شرح الأداة")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("تم") { dismiss() }
                }
            }
            .environment(\.layoutDirection, .rightToLeft)
        }
    }
}
