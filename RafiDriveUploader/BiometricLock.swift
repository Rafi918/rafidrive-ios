import LocalAuthentication
import SwiftUI

/// Face ID / Touch ID gate (app lock + secret folder). Falls back to
/// device passcode. When the owner enabled the lock, an unavailable
/// policy fails closed instead of granting access.
enum BiometricGate {
    static func canEnableLock() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication,
                                        error: &error) else {
            return !AutoBackupStore.biometricLock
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
            AuroraBackground()
            VStack(spacing: 18) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(LinearGradient.rafiGradient)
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
