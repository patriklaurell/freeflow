# FreeFlow iPhone keyboard prototype

An iOS 18+ containing app and custom keyboard that run **Parakeet v3 or Redux locally inside the keyboard extension**. The containing app provisions and selects the model and requests microphone permission; it is not an inference service. Recording uses bundled WebKit `getUserMedia` capture, native FluidAudio transcribes, and `textDocumentProxy` inserts the result. The keyboard has no model downloader, Apple Speech fallback, LLM cleanup, telemetry, transcript history, or clipboard dependency.

This PR is stacked on `local-parakeet` (PR #1 in `patriklaurell/freeflow`). The macOS Make build, existing Parakeet v3 adapter and optional Mac cleanup stay intact. All iOS app/UI sources live outside the Mac `Sources/` tree.

## Prototype boundaries

- **Up to five minutes per recording.** An elapsed timer shows the recording duration. Stop ends capture normally; the time/sample cap also stops automatically. Longer audio is transcribed in sequential overlapping windows, then inserted once as a complete result.
- **Automatic insertion after transcription.** Tap Dictate, speak, then Stop; the completed transcript is inserted into the unchanged target field without another tap. Document/selection changes invalidate pending results. Cancellation, disappearance and stale callbacks never insert text later. No Return key or send action is generated.
- Memory warnings release the speech model and cancel active dictation with an interruption message. Already inserted text remains in the host field. An idle model release shows a neutral preparation prompt, and repeated warnings do not overwrite the current status.
- **English and Swedish**, detected by the multilingual model. No claim of measured language accuracy until device evaluation is recorded below.
- An Apple-style Swedish/English layout has light/dark keycaps, three letter rows, number/symbol pages, shift/caps lock, delete and the host's return-key label. **FreeFlow** brands the spacebar, which still inserts one normal space. Typing and keyboard switching work without Full Access; the globe follows the host's availability. There is no predictive text or swipe typing.
- The dictation toolbar stays compact and returns to Dictate after insertion.
- Secure/phone-pad fields and apps that reject custom keyboards use Apple's keyboard.
- Captured audio and transcripts stay in memory and are discarded after insertion, cancellation or dismissal. The temporary model downloads contain only public model files.

## Build and signing

Use Xcode with Swift 6.2 or newer and an iOS SDK. This checkout was developed with Xcode 27. Select it per command rather than changing the Mac's global developer directory:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 iOS/Scripts/generate_project.py --check
xcodebuild -project iOS/FreeFlowIOS.xcodeproj -scheme FreeFlowIOS \
  -destination 'generic/platform=iOS' -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO build
```

The checked-in project opens directly in Xcode; no project-generation tool is required. The small standard-library Python generator is only needed when adding/removing source or resource files. It also copies the root `Package.resolved`, keeping dependency pins consistent. The keyboard links `LocalASR` and FluidAudio; unused root package dependencies may resolve, but MLX/cleanup are not linked into it.

For a physical device:

1. Open `iOS/FreeFlowIOS.xcodeproj` and select the `FreeFlowIOS` scheme.
2. Select the same development team for the app and keyboard targets. Enable Developer Mode on the iPhone and connect/trust it.
3. Both targets require the same App Group. Defaults are app `com.patriklaurell.freeflow.ios`, keyboard `.keyboard`, and group `group.com.patriklaurell.freeflow.ios`. If needed, set `FREEFLOW_BUNDLE_PREFIX` to a prefix your team owns. To change the group, update its literal value in **both** `FreeFlow.entitlements` and `Configuration.xcconfig`, and register/select it for both targets. Xcode provisioning did not expand a custom build variable inside the group entitlement; the generator checks these literal values match.
4. Keep `DEVELOPMENT_TEAM = YOURTEAMID` in ignored `iOS/Signing.xcconfig`, which `Configuration.xcconfig` includes automatically, or select signing settings locally. Do not commit certificates, provisioning profiles, account details or private signing material.
5. Run the app on the iPhone. If iOS reports an untrusted developer, open Settings → General → VPN & Device Management → Developer App, select your developer identity and tap **Trust**. Permission prompts occur only when the user taps **Allow microphone** or **Record**.

The team and physical-device validation are intentionally not invented by the project. A simulator build does not prove keyboard capture, ANE execution, extension memory limits or device signing.

## Setup and offline use

1. In FreeFlow, choose **Parakeet v3** or **Parakeet Redux**, tap **Download and use**, and keep the app open while online. V3 is **483,105,645 bytes**; Redux is **220,462,264 bytes**, plus device-specific Core ML caches. Installation is explicit, cancellable and hash verified. An already-installed model can be selected with **Use** after verification.
2. Tap **Allow microphone**.
3. In iOS Settings → General → Keyboard → Keyboards, add **FreeFlow** and enable **Allow Full Access**. Full Access and microphone authorization are separate permissions. Full Access permits shared storage and the WebKit capture path; our keyboard does not send audio to a server.
4. Use the app's synthetic test field to select FreeFlow with the globe key. Wait for preparation, then tap **Dictate** in FreeFlow's top toolbar and tap **Stop** when finished. The completed text inserts automatically. After changing models, switch away from the FreeFlow keyboard and back; the toolbar identifies the loaded model.
5. Force-quit the containing app. Turn off Wi-Fi and cellular data (airplane mode alone may leave Wi-Fi enabled). Open Notes, choose FreeFlow and repeat. Do not relaunch the containing app during the test.

Model preparation can take longer on the first load, after an update, or after iOS discards caches. It happens inside the keyboard. The UI shows preparation and does not silently use another recognizer. Insufficient memory or invalid/missing model assets produce a local error; typing remains available.

Existing installs keep Redux selected until a verified alternative is explicitly activated. Both models can stay downloaded, but only one engine is loaded at a time. The setup screen initially presents v3 for the requested device trial; that picker alone does not change the keyboard's active model.

## Model and capture implementation

- Runtime: FluidAudio `16780f04d2ece24f67d0fc00efccd0296491c1a8`, already pinned by the Mac PR.
- Models: `FluidInference/parakeet-redux-coreml`, revision `8c5ef97a29cd120dc76b354b3f22b7fec3b486f9`, and `FluidInference/parakeet-tdt-0.6b-v3-coreml`, revision `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe`. Bundled manifests pin every file's size and SHA-256.
- Compute: both encoders use **CPU only**, remaining models **CPU + Neural Engine**; simulator uses CPU only. `AsrModels.loadLocal` never downloads missing assets. Each request has fresh decoder state. The Mac app's existing v3 adapter and compute policy are unchanged.
- Store: separate immutable revision directories under `Models/ParakeetRedux` and `Models/ParakeetV3` in the App Group. Download to staging, validate, then rename into place. The keyboard revalidates hashes before loading; a ready marker alone never authorizes inference. Explicit installation can recover an unfinished revision folder with no ready marker: after verifying a fresh download, retain the original folder in one bounded quarantine slot and publish the replacement. Any existing marker, including an invalid one, prevents replacement; published revisions are never overwritten underneath a live reader.
- Selection: the setup app verifies a model before atomically writing a bounded, enum-only JSON preference. A missing preference preserves Redux; malformed data fails locally. Activation never implicitly downloads or changes engines during a recording. No UserDefaults, transcript content or audio is added to shared persistence.
- Capture: attached nonpersistent `WKWebView`, bundled HTML and no remote subresources; strict main-frame/origin permission checks, 16 kHz mono PCM, stateful FIR resampling, session/sequence validation, final-packet acknowledgment, startup/stop deadlines and heartbeat watchdog. A capped Float32 buffer holds at most 4,800,000 samples (19.2 MB payload), reserves storage once, and transfers ownership to inference at Stop. Audio remains in memory; no audio files are written.
- Longer recordings: FluidAudio's existing approximately 15-second windows and 2-second overlap retain context across boundaries. The keyboard uses one chunk worker and the native token/timing merger, with fresh decoding state and the same loaded models. Optional dual decoding and eager seam-gap repair are disabled to avoid extra concurrent work and copied repair audio; boundary accuracy must still be checked on representative speech. This does not change the Mac app's ASR configuration.
- Teardown: stop media tracks and WebKit capture, cancel inference, wait for model release before another preparation. Swift cancellation cannot instantly interrupt a synchronous Core ML operation; late completions are discarded.
- Resource checks: the initial 64 MiB load / 32 MiB inference headroom reserves are provisional admission checks, **not measured iOS limits or proof that the model fits**. Before recording, require headroom for the bounded recording payload plus that inference reserve (51 MiB total), so capacity is checked before the user speaks. Record the actual phone's memory behavior before adjusting these reserves.

WebKit capture follows a publicly implemented technique. Apple's custom-keyboard documentation does not guarantee microphone access through this path. Physical-device behavior and distribution acceptance must be tested; no App Store approval is claimed.

## Automated checks

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
make check SWIFT_FLAGS=-disable-sandbox
git diff --check
python3 iOS/Scripts/generate_project.py --check
node --test iOS/Tests/CaptureRuntimeTests.cjs
xcodebuild -project iOS/FreeFlowIOS.xcodeproj -scheme FreeFlowIOS \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -onlyUsePackageVersionsFromResolvedFile test
```

Use an installed simulator name from `xcrun simctl list devices available`. The XCTest target exercises local-model integrity/publication/cancellation, ASR ownership with fake sessions, ordered PCM packets, a real WebKit page initialization **without requesting the microphone**, and stale/duplicate insertion protection. JavaScript tests exercise resampling, final audio delivery, cancelled startup, watchdog and pagehide. All fixtures are synthetic; tests do not call transcription services or request recording permission.

## Required device acceptance

### Automated validation — 2026-12-09

- `make check SWIFT_FLAGS=-disable-sandbox` passed, including the existing Mac tests.
- Original arm64 Mac app built and signed ad hoc. The full FreeFlow Local app and both smoke runners rebuilt with the already-installed Metal toolchain/compatibility-engine workaround documented in `LOCAL-DICTATION.md`; the local app passed strict signature verification.
- iOS Simulator Debug and physical-device arm64 Release builds passed. The Release app and keyboard were signed with the local development team, passed strict signature verification and installed on an iPhone 16 Pro. Both signed bundles' App Group, application ID and team entitlements match their provisioning profiles.
- All **86 XCTest cases** passed on the iOS 27 simulator, including long-recording limits and buffer ownership, automatic-insertion guards, multi-chunk integrity checking and cancellation, model selection/isolation, incomplete-download recovery, persistent failure presentation, v3 loader selection, keyboard input/layout, memory recovery and the real bundled-WebKit origin/resource test. All **8 JavaScript capture tests** passed; the bundled capture page is unchanged by the duration extension.
- The updated shared `LocalASR` target built for macOS. Synthetic keyboard renderings were inspected in light/dark mode, including result presentation; layout checks cover widths of 320, 393 and 430 points.
- Generated-project consistency, property lists, dependency-pin consistency and `git diff --check` passed.
- Setup screen launched in Simulator and was visually inspected. Unsigned builds cannot establish the App Group entitlement; the setup view correctly reports unavailable shared storage in that configuration.
- These automated checks do not establish physical microphone capture, Redux inference, disconnected-network dictation, language accuracy or App Store acceptance.

### Manual device feedback — 2026-12-09

- The user clarified that **all earlier successful phone dictation used Apple's system microphone button**, including the reported offline English result. Those results do not validate FreeFlow capture, Parakeet inference, insertion, or either language's accuracy. The earlier Swedish wrong-word report also concerned Apple dictation.
- FreeFlow's own Prepare button initially repeated a low-memory preparation error. This message comes from `didReceiveMemoryWarning`, not the separate 64 MiB admission check. The file-verification memory fix below resolved the reported blocker.
- The user reports that v3 is already downloaded. Bundling has been deferred; updates preserve the installed model files.
- After installing the memory fix, the user confirmed successful dictation and insertion through FreeFlow's own top-toolbar controls. The user then confirmed **Parakeet v3 works offline in Swedish in Notes with FreeFlow Setup force-quit and Wi-Fi/cellular disabled**. This is the first successful FreeFlow device acceptance, distinct from the earlier Apple Dictation reports. It is user-reported, not an instrumented benchmark.
- English through FreeFlow still needs a recorded check. Repeated-session stability, latency, word-error measurements and peak extension footprint remain pending. Use FreeFlow's top-toolbar flow, with iOS Enable Dictation disabled to exclude the system microphone route.

### Swedish recognition investigation — 2026-12-09

The exact keyboard Redux adapter was exercised on the Mac with its pinned, SHA-256-verified model snapshot and six invented Swedish sentences synthesized locally with Alva, plus the English setup sentence synthesized with Samantha. The comparison used the existing v3 snapshot `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` with the same CPU encoder / CPU + Neural Engine configuration. These are synthetic Mac checks, not an iPhone accuracy benchmark.

- Both models transcribed the English setup sentence correctly.
- Redux changed `parkerad` to `parkerat` in the Swedish setup sentence and produced `tangentvordet` / `engöras` for `tangentbordet` / `rengöras` in another sentence. V3 recognized those words correctly on the same audio.
- Both recognized the other four Swedish sentences correctly apart from the spelling variant `i morgon` → `imorgon`. The longest sentence was about 8.7 seconds.
- Passing `sv` produced identical text to automatic recognition in every comparison. The runtime's hint filters writing scripts; it does not force Swedish rather than English. The keyboard is not configured to force English.

These synthetic Mac comparisons reproduce additional Redux word errors. The earlier phone feedback was subsequently identified as Apple dictation. After the preparation memory fix, the user separately confirmed v3 Swedish dictation through FreeFlow offline with Setup closed. That smoke test does not establish general language accuracy or a measured memory budget; no automatic transcript replacement is applied.

### V3 download recovery — 2026-12-09

The user reported that **Download and use Parakeet v3** briefly showed downloading and returned to the original screen, with Wi-Fi enabled or disabled. A production-code probe downloaded all 21 pinned v3 files (483,105,645 bytes) and verified every size and SHA-256 on the Mac. A separate synthetic probe reproduced an immediate failure with zero network requests when an incomplete final revision folder already existed. This is a matching failure mode, not a confirmed inspection of the phone's model folder.

Explicit downloads now recover markerless incomplete folders only after a replacement is verified. Cancellation and download failures preserve the original folder and previous model selection. Setup failures remain visible separately from progress, and unexpected network cancellation is no longer presented as a user pressing Cancel. The user reports v3 is downloaded; no bundling or model replacement was needed for the preparation memory fix.

### Preparation memory fix — 2026-12-09

The hash verifier read files in 1 MiB chunks, but Foundation's autoreleased backing buffers accumulated across the detached task. A production-code Mac probe verified all 483,105,645 pinned v3 bytes without loading Core ML: physical footprint rose from 2.25 MiB to a sampled peak of 466.22 MiB. Enclosing each read and SHA-256 update in an autorelease pool reduced the patched production peak to 5.64 MiB (2.27 MiB baseline), with the same full-file integrity checks. Measurements used `task_info(TASK_VM_INFO).phys_footprint` sampled every 2 ms; they are host measurements, not iPhone inference limits.

The fix preserves per-load hashing and cancellation. Regression tests verify a multi-chunk file, reject same-length corruption in a later chunk, and check cancellation. Keyboard status and memory errors now distinguish **checking model files** from **loading the selected model**. Memory warnings still cancel active work; the guard and model compute policy were not relaxed. The signed update installed and launched successfully; the user then confirmed the FreeFlow flow and v3 Swedish offline acceptance described above.

### Automatic insertion

After the successful v3 device test, the user requested automatic insertion. Completion now checks the current document, surrounding text and selection, consumes the recording ticket, and inserts synchronously on the main actor. There is no suspension between that final check and the host call. The existing reentrancy flag prevents host callbacks caused by insertion from invalidating that insertion. A changed target discards the result instead of inserting into another field. Regression tests cover duplicates, cancellation, superseded recordings and each context mismatch. The signed update installed and launched successfully, and the user confirmed that Dictate → Stop now inserts automatically without an Insert tap. The prior Swedish offline acceptance used explicit Insert; offline conditions were not separately restated for this automatic-insertion check.

### Longer recordings — 2026-12-09

The 14-second limit was a prototype capture restriction, not the model's total transcription limit. The adapter now accepts up to 300 seconds and uses the pinned runtime's overlapping-window merger with one worker. The timer, audio sample cap and status share that limit. Automatic insertion still happens only once, after all windows complete. Tests cover full input forwarding at the five-minute limit, cap-crossing capture packets, final samples, cancellation and bounded ownership transfer.

The exact updated adapter and v3 snapshot were tested on the Mac with invented speech synthesized locally using Samantha and Alva. These are synthetic host checks, not phone accuracy or latency measurements:

| Language | Audio duration | Warm transcription | Normalized WER |
|---|---:|---:|---:|
| English | 31.4 s | 0.51 s | 1.1% |
| English | 99.2 s | 1.10 s | 1.6% |
| English | 275.7 s | 2.94 s | 1.9% |
| Swedish | 32.8 s | 0.37 s | 9.0% |
| Swedish | 91.6 s | 0.98 s | 12.3% |
| Swedish | 293.0 s | 2.74 s | 15.9% |

The long recordings retained their ending sentences and deliberately repeated phrases. No whole paragraphs disappeared. Boundary accuracy is imperfect: one English word was duplicated across two windows, and one Swedish boundary phrase was shortened. Same-audio single-window controls also reproduced many Swedish phonetic and compound-word errors, so the WER cannot all be attributed to chunking. No heuristic word deduplication or cleanup is applied that could erase intentional repetition.

Sampled transient physical footprint peaked at 140,150,512 bytes (about 134 MiB) across these host probes. A focused 22-window English run's post-window footprint rose only from 58.25 to 61.79 MB. Cancellation returned `CancellationError`, unloaded in 0.009 seconds, and a subsequent short transcription succeeded. These observations do not establish the keyboard's iPhone memory budget. Device tests exceeding 14 seconds, and the full five-minute limit, remain pending.

Run an installed Release build without the debugger as well as an instrumented development build. Keep user audio, transcripts, clipboard contents and identifying diagnostics out of commits and PR comments.

| Check | Required result | Status |
|---|---|---|
| iPhone 16 Pro signed install | App + extension share the correct App Group | Passed; user confirmed launch and model provisioning |
| FreeFlow dictation and insertion | FreeFlow Dictate → Parakeet preview → Insert | User confirmed after preparation memory fix |
| Automatic insertion | FreeFlow Dictate → Stop → text in the same field, without Insert tap | User confirmed on the updated build |
| Offline English, containing app force-quit | FreeFlow Dictate → Parakeet preview → Insert in Notes with Wi-Fi and cellular off | Unverified; previous report used Apple Dictation |
| Offline Swedish, containing app force-quit | v3 in Notes with Wi-Fi and cellular off, FreeFlow's own controls | User confirmed after preparation memory fix |
| English and Swedish quality | Complete text; record WER and stop-to-insert timing separately | v3 Swedish smoke user-confirmed; quantitative quality and English FreeFlow check pending |
| Short and long speech: 15 / 30 / 90 / 300 seconds, plus silence | Full final word, bounded memory, no lost or repeated phrases at window boundaries | Automated adapter/buffer tests passed; physical longer-recording check pending |
| At least 50 repeated recordings | No progressive footprint growth or extension termination | Pending |
| Cancel during preparation/recording/inference | Microphone clears, result discarded, subsequent recording works | Pending |
| Field/selection change, keyboard dismissal/switch | No delayed insertion into a different target | Pending |
| Wi-Fi and cellular disabled; missing/corrupt assets | No inference fetch; useful local error | Pending |
| Full Access off; microphone denied | Typing/globe work; clear setup guidance | Pending |
| Notes, Messages, Safari, WhatsApp | Normal supported text fields receive text exactly once | Pending |
| AirPods, phone interruption, screen lock, WebContent termination | Recording stops; next attempt can recover | Pending |

Record OS version, app commit, model revision, first preparation time, cold and warm stop-to-result latency, insertion latency, peak extension footprint and thermal behavior. Start with the synthetic English/Swedish sentences in setup, then evaluate representative speaking styles and noise separately. Two sentences are a smoke test, not a language-quality benchmark.

## Attribution

Capture architecture: [stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation), MIT, pinned reference `03b68c72ad400ce11a875fcb602aef24a5027ee3`. Attribution and license are bundled under `ThirdPartyNotices` along with the inference runtime notices. Redux is CC BY 4.0; model attribution and source links are available in setup and in the pinned manifest. Runtime policy is inspired by public [Muesli implementation evidence](https://github.com/Muesli-HQ/muesli-ios/pull/55); no Apple Speech or containing-app inference fallback is included.
