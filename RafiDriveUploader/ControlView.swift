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
                        profilePicker
                        statusPill
                        countdownBanner
                        richResultCard
                        transcriptCard
                        levelMeter
                        telemetryRow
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
                    applyStartBehavior()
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

    private var profilePicker: some View {
        Picker("الوضع", selection: Binding(
            get: { session.profile },
            set: { session.setProfile($0) }
        )) {
            ForEach(ControlProfile.allCases, id: \.self) { profile in
                Text(profile.arabicLabel).tag(profile)
            }
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private var countdownBanner: some View {
        if let seconds = session.countdownSeconds {
            VStack(alignment: .leading, spacing: 8) {
                Text("إرسال خلال \(seconds) ثوانٍ")
                    .font(.headline)
                if let preview = session.countdownPreview {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary)
                }
                Button("إلغاء", role: .destructive) {
                    session.cancelCountdown()
                    session.stop()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 16)
        }
    }

    @ViewBuilder
    private var richResultCard: some View {
        if session.lastConfidence != nil || session.lastScreenDigest != nil
            || !session.suggestedFollowups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let confidence = session.lastConfidence {
                    Text("الثقة \(Int((confidence * 100).rounded()))٪")
                        .font(.caption.weight(.semibold))
                }
                if let digest = session.lastScreenDigest, !digest.isEmpty {
                    Text(digest)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !session.suggestedFollowups.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(session.suggestedFollowups, id: \.self) { chip in
                                Button(chip) {
                                    session.send(command: chip, source: "followup")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }
            .padding(12)
            .glassCard(cornerRadius: 16)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("تحكم")
                .font(.largeTitle.bold())
                .foregroundStyle(LinearGradient.rafiGradient)
            Text("احجي طبيعي — المحلي ينفّذ فوراً، والباقي يروح للخادم")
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
            if session.state.isBusy || session.continuousActive
                || session.awaitingVoiceConfirm {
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

    private var levelMeter: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.rafiViolet.opacity(0.15))
                Capsule()
                    .fill(LinearGradient.rafiGradient)
                    .frame(width: max(8, geo.size.width * CGFloat(speech.inputLevel)))
            }
        }
        .frame(height: 8)
        .opacity(speech.isListening ? 1 : 0.35)
        .accessibilityLabel("مستوى الصوت")
    }

    private var telemetryRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(session.connectionLabel)
                Spacer()
                if let total = session.lastLatencyMs {
                    Text("\(total) م.ث")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let stt = session.lastSTTMs, let net = session.lastNetworkMs {
                Text("تعرّف \(stt) · شبكة \(net)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if session.awaitingVoiceConfirm {
                Text("بانتظار أكّد أو لا")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 4)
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
                    Task {
                        let command = await speech.finishPushToTalk()
                        if !command.isEmpty {
                            session.send(command: command, source: "tab")
                        }
                    }
                }
        )
        .accessibilityLabel("اضغط مطوّلاً وتكلّم")
        .accessibilityAddTraits(.isButton)
    }

    private func applyStartBehavior() {
        switch ControlPrefs.startControlBehavior {
        case "ptt":
            Task { await speech.start() }
        case "continuous":
            session.startContinuous(speech: speech)
        default:
            break
        }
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
                        HStack(spacing: 8) {
                            Text(entry.source == "local" ? "محلي" : "خادم")
                            if let ms = entry.latencyMs {
                                Text("\(ms) م.ث").monospacedDigit()
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button("إعادة") { session.replay(entry) }
                        .font(.caption.weight(.semibold))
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
    @State private var localRouter = ControlPrefs.localRouterEnabled
    @State private var ttsEnabled = ControlPrefs.ttsEnabled
    @State private var wakeWordEnabled = ControlPrefs.wakeWordEnabled
    @State private var wakeWord = ControlPrefs.wakeWord
    @State private var silenceTimeout = ControlPrefs.silenceTimeout
    @State private var voiceConfirm = ControlPrefs.voiceConfirmEnabled
    @State private var startBehavior = ControlPrefs.startControlBehavior
    @State private var macros = ControlMacroStore.load()
    @State private var macroPhrase = ""
    @State private var macroPayload = ""
    @State private var macroKind: ControlMacro.Kind = .shortcut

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
                Section("الصوت والسرعة") {
                    Toggle("تنفيذ محلي فوري", isOn: $localRouter)
                    Toggle("رد صوتي عربي", isOn: $ttsEnabled)
                    Toggle("كلمة إيقاظ", isOn: $wakeWordEnabled)
                    if wakeWordEnabled {
                        TextField("كلمة الإيقاظ", text: $wakeWord)
                    }
                    Toggle("تأكيد صوتي للأوامر الحساسة", isOn: $voiceConfirm)
                    Picker("وضع التحكم", selection: Binding(
                        get: { ControlPrefs.profile },
                        set: { ControlSession.shared.setProfile($0) }
                    )) {
                        ForEach(ControlProfile.allCases, id: \.self) { profile in
                            Text(profile.arabicLabel).tag(profile)
                        }
                    }
                    Picker("عند بدء التحكم", selection: $startBehavior) {
                        Text("فتح التبويب فقط").tag("open")
                        Text("فتح والضغط للتكلم").tag("ptt")
                        Text("فتح والاستماع المستمر").tag("continuous")
                    }
                    VStack(alignment: .leading) {
                        Text("سكوت نهاية الجملة: \(String(format: "%.1f", silenceTimeout)) ث")
                            .font(.footnote)
                        Slider(value: $silenceTimeout, in: 0.6...2.0, step: 0.1)
                    }
                }
                Section("اختصارات صوتية") {
                    ForEach(macros) { macro in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(macro.phrase).font(.subheadline.weight(.semibold))
                            Text("\(macro.kind.rawValue) · \(macro.payload)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        macros.remove(atOffsets: offsets)
                    }
                    TextField("العبارة", text: $macroPhrase)
                    TextField("الاختصار أو الرابط أو أمر الخادم", text: $macroPayload)
                        .environment(\.layoutDirection, .leftToRight)
                    Picker("النوع", selection: $macroKind) {
                        Text("اختصار").tag(ControlMacro.Kind.shortcut)
                        Text("رابط").tag(ControlMacro.Kind.url)
                        Text("خادم").tag(ControlMacro.Kind.server)
                    }
                    Button("إضافة") {
                        let phrase = macroPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
                        let payload = macroPayload.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !phrase.isEmpty, !payload.isEmpty else { return }
                        macros.insert(ControlMacro(phrase: phrase, kind: macroKind,
                                                   payload: payload), at: 0)
                        macroPhrase = ""
                        macroPayload = ""
                    }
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
        let pairingDigits = ControlEndpointValidator.normalizedPairingCode(cleanToken)
        let isPairingCode = pairingDigits != nil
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
                        base: base, code: pairingDigits ?? cleanToken)
                    guard ControlKeychain.saveCredentials(url: base, token: exchanged) else {
                        saveError = "تعذّر حفظ الاقتران"
                        return
                    }
                    finishSave()
                } catch {
                    saveError = ControlSession.friendly(error)
                }
            }
            return
        }
        saveError = ""
        if !base.isEmpty {
            let tokenToStore = cleanToken.isEmpty ? nil : cleanToken
            guard ControlKeychain.saveCredentials(url: base, token: tokenToStore) else {
                saveError = "تغيّر الرابط — أعد الاقتران أو أدخل الرمز"
                return
            }
        }
        finishSave()
    }

    private func finishSave() {
        ControlPrefs.localRouterEnabled = localRouter
        ControlPrefs.ttsEnabled = ttsEnabled
        ControlPrefs.wakeWordEnabled = wakeWordEnabled
        ControlPrefs.wakeWord = wakeWord
        ControlPrefs.silenceTimeout = silenceTimeout
        ControlPrefs.voiceConfirmEnabled = voiceConfirm
        ControlPrefs.startControlBehavior = startBehavior
        ControlMacroStore.save(macros)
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
                        Text("فعّله واحجي عراقي أو فصيح أو مخلوط إنكليزي — يفهم واتساب ويوتيوب والاتصال والبحث.")
                        Text("الأمر المحلي ينفّذ فوراً. أي جملة مو واضحة أو مركّبة تروح للخادم حتى الذكاء الاصطناعي يكملها.")
                        Text("گول «كافي» أو «خلص» أو «انتهى» للإيقاف، ويوقف وحده بعد ٣٠ ثانية سكوت.")
                        Text("الأوامر الحساسة تطلب «أكّد» أو «لا». «الغي» يقطع الأمر وهو شغّال.")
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
