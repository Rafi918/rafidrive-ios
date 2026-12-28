#!/usr/bin/env python3
"""Static checks for the «تحكم» merge. No Swift toolchain on Linux,
so this guards the invariants that must never regress silently:
flag default off, probe-before-NetworkExtension ordering, no
10.7.0.2 exclusion, no hardcoded keys, no confirmation-sheet UI,
entitlements/project/bitrise untouched, plist valid."""
import hashlib
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
APP = ROOT / "RafiDriveUploader"
failures = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)


def read(path):
    return path.read_text(encoding="utf-8")


control_files = sorted(APP.glob("Control*.swift")) + [APP / "AppIntents.swift"]
all_swift = "\n".join(read(p) for p in control_files)

# Feature flag defaults off (UserDefaults bool, no register(defaults: true))
models = read(APP / "ControlModels.swift")
check("flag default off",
      "control.experimentalEnabled" in models
      and "register(defaults" not in models)

# Probe runs before loadAllFromPreferences in ControlExperimental
exp = read(APP / "ControlExperimental.swift")
check("probe before loadAllFromPreferences",
      0 < exp.index("hasSharedVPNRoute()")
      < exp.index("loadAllFromPreferences"))
check("10.7.0.2 not excluded",
      not re.search(r'!=\s*"10\.7\.0\.2"|excluding.*10\.7\.0\.2', exp))
check("groq endpoint + keychain key",
      "https://api.groq.com/openai/v1/chat/completions" in exp
      and "ControlKeychain.groqKey" in exp)
check("no hardcoded api keys",
      not re.search(r"gsk_[A-Za-z0-9]|sk-[A-Za-z0-9]{16,}", all_swift))
check("no confirmation sheet UI",
      "confirmationDialog" not in all_swift
      and "pendingConfirmation" not in all_swift)
check("unexpected action plain status line",
      "توقف: إجراء لم تطلبه" in all_swift)
check("intents present",
      all(name in all_swift for name in
          ["StartControlIntent", "WarmupControlIntent",
           "SendControlCommandIntent"]))
check("control keychain service separate from upload",
      "me.devrafi.rafidrive.control" in models
      and "SharedConstants.keychainService" not in models)
check("endpoint validator (https or private http only)",
      "ControlEndpointValidator" in models
      and "isPrivateHost" in models)
check("history in keychain not userdefaults",
      "readHistoryData" in models)
check("api client refuses redirects + ephemeral",
      "willPerformHTTPRedirection" in all_swift
      and "URLSessionConfiguration.ephemeral" in all_swift)
check("speech on-device only",
      "requiresOnDeviceRecognition = true" in all_swift
      and "supportsOnDeviceRecognition else" in all_swift)
check("groq image data-uri only",
      'hasPrefix("data:image/")' in all_swift)
check("control tab wired",
      "ControlView()" in read(APP / "RafiDriveUploaderApp.swift"))

# Continuous mode + retry invariants (2026-12-27 lane A)
check("continuous adaptive silence segmentation",
      "ControlPrefs.silenceTimeout" in all_swift
      and "onUtterance" in all_swift)
check("continuous stop words + normalization",
      all(w in all_swift for w in ["كافي", "خلص", "انتهى"])
      and "isStopCommand" in all_swift)
check("continuous 30s silence watchdog",
      "30_000_000_000" in all_swift and "armSilenceWatchdog" in all_swift)
check("continuous button copy",
      "وضع مستمر: احجي وينفّذ" in all_swift)
check("no transcript dedupe (repeat command emits twice)",
      "lastEmitted" not in all_swift)
check("idempotency key per command, stable across retries",
      '"id": key' in all_swift and '"idempotency_key": key' in all_swift)
check("retry never duplicates a possibly-executed command",
      "neverDuplicate" in all_swift and "unknownOutcome" in all_swift
      and "preConnectCodes" in all_swift)
check("no raw status code / system string in UI",
      "رد الخادم \\(" not in all_swift
      and "error.localizedDescription" not in all_swift)
check("deferred queue line is honest, not تم",
      "الأمر بالانتظار" in all_swift)
check("retry status in Arabic",
      "يعيد المحاولة" in all_swift)
# Continuous actually continuous (2026-12-28 live failure)
check("continuous survives backgrounding (playAndRecord voiceChat)",
      ".playAndRecord" in all_swift and ".voiceChat" in all_swift)
check("continuous interruption/route restart",
      "interruptionNotification" in all_swift
      and "routeChangeNotification" in all_swift
      and "restartEngine" in all_swift)
check("silence timer only on changed transcript + utterance cap",
      "let changed = text != transcript" in all_swift
      and "utteranceStarted" in all_swift)
check("audio tap format validated before install",
      "format.sampleRate > 0" in all_swift
      and "format.channelCount > 0" in all_swift)
check("audio tap request guarded by lock",
      "TapBox" in all_swift and "tapBox" in all_swift)
check("push-to-talk start cancelled if finger lifts early",
      "startGeneration" in all_swift)
check("stop words match whole utterance only",
      "Whole-utterance only" in all_swift
      and "stopWords.contains(first)" not in all_swift)
check("session owns speech so lock screen cannot kill listening",
      "let speech = ControlSpeech()" in all_swift)
check("pairing validates URL and 6-digit code",
      "isValidPairingCode" in all_swift
      and "isValidBaseURL(trimmed)" in all_swift)
check("shared endpoint validator uses inet_pton masks",
      "inet_pton" in read(ROOT / "SharedCore" / "EndpointValidator.swift")
      and "EndpointValidator" in models)
check("LAN discovery never happens without explicit trust",
      "lanTrustEnabled" in read(ROOT / "SharedEngine" / "APIClient.swift")
      and "lanBaseURL" in read(ROOT / "SharedCore" / "SharedConstants.swift"))
check("payment confirmation requires every execution field",
      "recipientOK || textOK" not in models
      and "ControlConfirmationLogic" in models)
check("resolved macro payload is stored for confirmation",
      "rewritten" in read(APP / "ControlSession.swift")
      or "sendToServer(rewritten" in read(APP / "ControlSession.swift"))
check("cancel is detected before the command queue",
      "bargeInCancel" in read(APP / "ControlSession.swift")
      and "isCancel(clean)" in read(APP / "ControlSession.swift"))
check("stopContinuous invalidates startGeneration",
      "startGeneration &+= 1" in read(APP / "ControlSpeech.swift"))
check("confirmation awaited before continuous success haptic",
      "return await answerConfirmation" in all_swift)
check("tier-0 local router with server fallback",
      "ControlLocalRouter" in all_swift
      and "sendToServer" in all_swift
      and "normalized_text" in all_swift)
check("unrecognized speech is never dropped locally",
      "sendToServer" in read(APP / "ControlSession.swift")
      and "resolveAction" in read(APP / "ControlSession.swift"))
check("compound utterances are not half-executed",
      "isCompound" in all_swift)
check("iraqi dialect and ASR aliases",
      "افتحلي" in read(ROOT / "SharedCore" / "ControlPhrase.swift")
      and "وتساب" in read(ROOT / "SharedCore" / "ControlPhrase.swift")
      and "خابر" in read(ROOT / "SharedCore" / "ControlPhrase.swift")
      and "دورلي" in read(ROOT / "SharedCore" / "ControlPhrase.swift"))
check("wake word gate",
      "stripWakeWord" in all_swift and "wakeWordEnabled" in all_swift)
check("arabic TTS coordinated with capture pause",
      "AVSpeechSynthesizer" in all_swift
      and "pauseCapture" in all_swift
      and "resumeCapture" in all_swift)
check("barge-in cancel phrases",
      "isCancel" in all_swift and "cancelRemote" in all_swift)
check("now playing remote commands",
      "MPRemoteCommandCenter" in all_swift)
check("fuzzy macro matching",
      "MacroMatcher" in read(APP / "ControlMacros.swift")
      and "levenshtein" in read(ROOT / "SharedCore" / "ControlPhrase.swift"))
check("voice confirm without sheets",
      "awaitingVoiceConfirm" in all_swift
      and "confirmationDialog" not in all_swift)
check("control profiles and countdown cancel",
      "ControlProfile" in all_swift
      and "countdownSeconds" in all_swift
      and "وضع القيادة" in read(ROOT / "SharedCore" / "ControlProfile.swift"))
check("optional rich Kali fields stay backward compatible",
      "ControlRichResponse" in all_swift
      and "suggested_followups" in read(ROOT / "SharedCore" / "ControlRichResponse.swift"))

# Signing surface untouched (hashes recorded 2026-12-27 pre-merge)
expected = {
    "RafiDriveUploader/RafiDriveUploader.entitlements":
        "f7e95c3c999be89ec9edae5bbbf9364a",
    "project.yml": "414431563f78b38df69ec19379b5cd3d",
    "bitrise.yml": "4f14d164232a98ab4c0268afa24af254",
}
for rel, digest in expected.items():
    actual = hashlib.md5((ROOT / rel).read_bytes()).hexdigest()
    check(f"unchanged {rel}", actual == digest)

plist = plistlib.loads((APP / "Info.plist").read_bytes())
check("plist speech usage", "NSSpeechRecognitionUsageDescription" in plist)
check("plist background modes include audio (continuous listening "
      "must survive YouTube foregrounding, 2026-12-28)",
      plist.get("UIBackgroundModes") == ["audio", "fetch", "processing"])
check("plist url scheme",
      plist["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == ["rafidrive"])

# Balanced braces per file (cheap syntax smoke check). Ignore braces
# that appear inside string literals such as macro placeholders.
for path in control_files:
    text = read(path)
    stripped = re.sub(r'"(?:\\.|[^"\\])*"', '""', text)
    check(f"balanced braces {path.name}",
          stripped.count("{") == stripped.count("}"))

print(f"\n{len(failures)} failure(s)")
sys.exit(1 if failures else 0)
