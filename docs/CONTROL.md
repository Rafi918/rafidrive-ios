# تحكم — RafiDrive control tab (2026-12-27)

Merged into RafiDrive instead of a separate app/slot, per Rafi's order.
Architecture: `~/workspace/iphone-control/architecture-2026-12-27/SYNTHESIS.md`
+ `02-mobile-dive-fork.md`. Device: iPhone 12 Pro Max, iOS 27.2.1.

## What shipped in this build

- «تحكم» tab (6th tab; existing upload/download/gallery/map/trash tabs
  untouched): push-to-talk mic (press-hold, release sends), live Arabic
  transcript (ar-SA, on-device when available), session status pill,
  stop button, typed-command fallback, command history (local, capped
  50, clearable). Name + one line; explanation behind one «شرح الأداة»
  button. Existing glass design language (pink→violet→cyan) kept —
  that is the app's established identity.
- App Intents: `StartControlIntent` (foreground, warmup + opens tab),
  `WarmupControlIntent` (background warmup POST), `SendControlCommandIntent`
  (background command POST). Siri/App Shortcut phrase: «بدء التحكم في
  RafiDrive». AssistiveTouch **long-press** runs a Shortcut with
  «بدء التحكم» (single-tap stays Gesto; Back Tap is occupied).
  URL scheme: `rafidrive://control`.
- Endpoint: configurable base URL + scoped token in Keychain
  (إعدادات التحكم). `POST /control/warmup`, `/control/command`
  (`explicit: true`), `/control/confirm`, Bearer token. Warmup fires
  when dictation starts so reconnect overlaps speech.
- **No confirmation sheets.** His explicit command is the permission;
  named send/post/delete/pay runs directly. Invisible protection only:
  an action not in his command (injected screen content, unexpected
  payment/OTP) is auto-rejected server-side and shown as one plain
  status line «توقف: إجراء لم تطلبه». Matching requires every
  execution-relevant field (kind, recipient, amount, currency, content)
  so a matching name alone cannot approve a different payment.

## Experimental modules — feature flag, default OFF

`ControlExperimental.swift`, gated by `ControlFeatureFlag`
(UserDefaults, default false; toggle in إعدادات التحكم):

- Loopback probe (`getifaddrs`, utun + 10.7.0.0/16, **10.7.0.2 not
  excluded** — LocalDevVPN puts exactly that on its utun).
- Probe-first route: shared route checked **before** any
  `NETunnelProviderManager.loadAllFromPreferences()` touch; with the
  flag off the NetworkExtension path is never reached.
- Pairing scaffold: Bonjour `_remotepairing._tcp` browse; the TLS-PSK
  handshake (Mobile Dive Rust `libroamrun_device.a`) is **not vendored**
  and fails loudly — that is the E5 step.
- Groq router: `https://api.groq.com/openai/v1/chat/completions`,
  key from Keychain (never hardcoded), model from settings (never
  guessed), OpenRouter-only fields stripped, SSE line parser.
- Screen-capture scaffold: protocol + state only; captures nothing.

Probe/router core drafted with AgentRouter Neon (public code only),
inspected line by line before adoption.

## Entitlement / slot impact — read before enabling anything further

- **This build changes no entitlements and no signing path.**
  `RafiDriveUploader.entitlements`, `project.yml`, `bitrise.yml`
  are byte-identical to before. No new target, no new appex, **zero
  extra free slots**. Info.plist gained only: speech-recognition usage
  string, mic usage copy, `rafidrive://` URL scheme. Background modes
  unchanged (`fetch`, `processing`).
- Turning the runtime flag on also changes no signing; it only allows
  attempting the probe/router/scaffold paths.
- Going further (E5) is where signing bites, and Rafi must be warned
  before any such build is signed:
  - `networking.networkextension: packet-tunnel-provider` is **not
    grantable** on a free personal team. An own-tunnel appex would also
    consume a free App ID slot. The design therefore relies on the
    **shared LocalDevVPN route only** — no appex, no extra slot.
  - `background-tasks.continued-processing.inference` and
    `kernel.increased-memory-limit` are likewise not free-team
    grantable; pairing must tolerate the ~30 s background allowance,
    and any on-phone large model is out (6 GB jetsam).
  - `UIBackgroundModes: [audio, screen-capture]` for capture while
    another app is frontmost is an Info.plist declaration, but its
    behaviour under free signing is **unproven until the E5 device
    test**. It is deliberately not declared in this build.
  - **LocalDevVPN was delisted 2026-12-10 — never delete it.** Nothing
    in this build requires deleting or replacing it.
- E5 gate (from the fork audit): unsigned IPA → RafiSign (existing
  RafiDrive slot, same bundle ID) → LocalDevVPN on → pair → one test
  tap. Pass = shared route reported, tap lands, capture survives
  backgrounding. Do not sign an E5 build without Rafi's explicit go.

## Unproven

- No Xcode/Swift toolchain on the build VM (Linux): **not compiled,
  not rendered, not run on device.** Static checks only
  (`scripts/check_control.py`). First Bitrise build is the compile gate.
- Server `/control/*` endpoints are lane 1/2 work; client contract is
  documented in `ControlAPIClient.swift` and tolerant of extra fields.
- Arabic dictation quality (ar-SA vs Iraqi dialect) untested on device.
- Pairing handshake, screen capture, Groq latency: scaffolding only.

<!-- build trigger 2026-12-27: run 29 cancelled in queue, no runner assigned -->
<!-- build trigger retry 2: run 30 also cancelled in queue -->

## Continuous mode + client retry (2026-12-27, lane A)

- «وضع مستمر: احجي وينفّذ» button in the تحكم tab: on-device ar-SA
  recognition, each utterance emitted after 1.4s of silence,
  recognition restarts immediately, commands execute serially while
  listening continues. Stop words كافي/خلص/خلاص/انتهى (punctuation-
  and diacritic-tolerant, short-utterance match so a command merely
  containing خلص still runs), 30s silence watchdog reset by live
  speech and by execution end, haptic ack (heard/done/failed),
  queued commands dropped on stop, repeat of the same command emits
  again (no transcript dedupe), generation-guarded recognition
  callbacks, delayed restart instead of a tight error loop.
- Client retry (`ControlAPIClient`): one idempotency key per
  command/confirm (`id` + `idempotency_key`, byte-identical body
  across retries), backoff 0.8s/2s + jitter, capped Retry-After,
  Arabic «يعيد المحاولة» status. A command retries ONLY when it
  provably never executed (pre-connect failure or 429 rejected
  pre-dispatch) because server dedupe currently covers only its
  offline queue; timeout/drop-after-send is never retried and says
  «يمكن الأمر تنفّذ — تأكد قبل ما تعيده». Warmup (idempotent,
  single-flight server-side) retries any transient failure incl.
  502/503/504. Pairing retries only pre-connect/429 (code single-use).
- No raw codes in UI: HTTP status numbers and non-Arabic server
  strings are mapped to plain Iraqi Arabic; 202 deferred shows
  «الأمر بالانتظار» instead of «تم».
- Server follow-up (not this lane): dedupe executed commands by
  `id` so a lost response can be safely retried end-to-end.

<!-- ci retrigger 2026-12-28: runner capacity failure -->

<!-- ci retrigger 2026-12-28 runner capacity -->
<!-- ci retrigger 2 2026-12-28 -->

## Audit hardening (2026-12-28)

- Continuous listening is owned by `ControlSession`, so Face ID lock
  (which tears down the tab) no longer kills the mic.
- Push-to-talk start is generation-guarded: lifting the finger during
  the permission prompt cannot leave the engine running.
- Audio taps refuse a 0 Hz format (that used to raise an uncatchable
  ObjC exception) and the speech request swap is locked.
- Stop words match the whole utterance only, so «وقف الفيديو» runs.
- Pairing refuses a public HTTP URL and a non-6-digit code; IPv6
  private-host checks require a colon so `fcbarcelona.com` is not
  treated as unique-local.
- Drive settings use the same https-or-private-http rule.
- ZIP/TAR/GZ refuse in-memory extracts over 256 MiB (6 GB phone).

## Skydive-style voice loop (2026-12-28)

Free-signing unchanged. No new entitlements. Existing Kali endpoints
stay the source of truth for anything the phone cannot do locally.

- **Tier-0 local router** (`ControlLocalRouter`): high-confidence
  Arabic/Iraqi/English phrases open apps, call, SMS, WhatsApp, search,
  run Shortcuts, or fire a saved macro with no server round-trip.
- **Zero dead-ends:** unrecognized, compound (`وبعدين` / `ثم` / two
  actions joined by `و`), or ambiguous speech is sent to
  `POST /control/command` with the raw `text` plus optional
  `normalized_text`. Old servers ignore the extra field.
- **Iraqi + mixed ASR normalization:** alef/ya/teh/tashkeel, Eastern
  digits, fillers (`بالله`/`هسه`/`افتحلي`/`خابر`/`دز`/`دورلي`), and
  app aliases (وتساب/WhatsApp, يوتوب/YouTube, …).
- Adaptive silence timeout (default 0.9s), optional wake word
  (`رافي` / `يا رافي`), live input meter, latency telemetry.
- Optional Arabic TTS (`AVSpeechSynthesizer`) pauses capture so the
  reply cannot become the next command.
- Barge-in / «الغي» cancels the in-flight local task and best-effort
  `POST /control/cancel` when the server has it.
- Voice confirm «أكّد» / «لا» for risky local commands or unmatched
  server confirmations. Still no confirmation sheets.
- Lock Screen / AirPods play-pause-stop via `MPRemoteCommandCenter`
  while continuous listening is active (no Action button on this phone).
- Keep-alive: `GET /control/health` if present, otherwise warmup.

### Optional server extensions (backward compatible)

| Endpoint | If missing |
| --- | --- |
| `GET /control/health` | client falls back to `/control/warmup` |
| `POST /control/cancel` `{session_id,id?}` | local cancel still runs |
| command field `normalized_text` | ignored |

Custom macros live in UserDefaults (`control.macros.v1`): phrase →
Shortcut name, URL scheme, or rewritten server command. Fuzzy match
allows a 1–2 character ASR slip on phrases of 4+ characters.
