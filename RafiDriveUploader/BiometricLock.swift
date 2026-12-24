import LocalAuthentication
import SwiftUI

/// Face ID / Touch ID gate (app lock + secret folder). Falls back to
/// device passcode; if biometrics are unavailable the gate opens rather
/// than locking the owner out of his own vault.
enum BiometricGate {
    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication,
                                        error: &error) else {
            return true
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication,
                                   localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}

/// Full-screen lock shown on launch / return from background when the
/// owner enabled biometric lock in settings.
struct LockView: View {
    var onUnlock: () -> Void
    @State private var failed = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.rafiAccent.opacity(0.35), Color(.systemBackground)],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(Color.rafiAccent)
                Text("RafiDrive")
                    .font(.title.bold())
                Button {
                    Task { await unlock() }
                } label: {
                    Label("فتح بالبصمة أو الوجه", systemImage: "faceid")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .primaryButton()
                if failed {
                    Text("ما تم التحقق — حاول مرة ثانية")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .padding(28)
            .glassCard()
            .padding(.horizontal, 32)
        }
        .task { await unlock() }
    }

    private func unlock() async {
        if await BiometricGate.authenticate(reason: "فتح RafiDrive") {
            failed = false
            onUnlock()
        } else {
            failed = true
        }
    }
}
