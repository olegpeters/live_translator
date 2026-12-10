# Soniox Realtime STT + TTS & Flutter Audio Insights

Pipeline: Mic (`AudioService`, record) → Soniox STT + translation (`SonioxRealtimeTranslationService`)
→ `TranslationSegmenter` → `TtsStreamManager` → Soniox TTS → `PlayoutScheduler` → `PcmOutput`
(Android: `PcmStreamPlayer.kt`, AudioTrack streaming; elsewhere: `AudioPlayersPcmOutput`).

## 1. Soniox WebSocket Authentication
- **Web (Chrome):** Browser WebSockets do not support `Authorization: Bearer` HTTP headers. Authenticate via subprotocols list: `protocols: ['soniox-api-key', apiKey]`.
- **Native (Android/iOS):** Authenticate via `Authorization: Bearer <API_KEY>` HTTP header.
- **Regions (`SonioxRegion`):** a project's region is fixed at creation (default US, EU on request); its keys
  only authenticate at that region's endpoints (US key at `*.eu.soniox.com` → `401 unauthenticated`, "Incorrect
  API key"). `SonioxRegionDetector` probes EU first, then US, when a key is saved (or at start if unknown) and
  stores the region; the settings show it with a hint how to get EU processing.
- **Connection setup (`openSonioxChannel`):** the handshake also succeeds with a wrong key (the server then sends
  `error_code` 401 and closes). A session counts as connected only after `channel.ready` (`connect` awaits it, so a
  network without connectivity fails the connect instead of looking connected). Native sockets use a ping interval
  (`sonioxPingInterval`, 8 s) so a dead peer (Wi-Fi ↔ mobile data) closes the socket instead of hanging.
- **Reconnect:** the whole session (`TranslationProvider`) retries with 1/2/4/8/15 s waits, at most 8 attempts in a
  row; the count restarts after a connection held 30 s. The TTS socket alone (`_reconnectTtsChannel`) retries
  without limit while live (0.3 s doubling to 5 s, ±20 % jitter); its count restarts with the first message received.
- **STT and TTS are independent connections:** losing STT (`_onSttLost`) tears down STT only; the TTS connection keeps
  delivering the sentences already sent, and `connect(newSession: false)` reuses it. `close()` / a new session close
  both. While the TTS connection is being replaced the status pill shows `statusSpeechReconnecting`
  (`onSpeechReconnectingChanged`).
- **Never send `api_key` in config payloads** (deprecated; "don't send it both ways"; refused from 15 Jan 2027).

## 2. Soniox STT (`stt-rt-v6`)
- Config supports `language_hints`, `context` (`terms`, `translation_terms: [{source, target}]`, `general`, `text`), `enable_endpoint_detection`, `max_endpoint_delay_ms` (500–3000).
- Non-final tokens are re-sent with every response and replace the previous provisional text; final tokens arrive once. Use `TranscriptModel` (final + provisional), never append non-final tokens.
- `translation_status`: `original` (source), `translation`, `none` (not translated, e.g. already target language / playback echo).
- Original-language text is not logged (user preference); only token timing (`start_ms`/`end_ms`) for gap diagnostics. Translated text is logged only in debug builds (release: length only), as the privacy policy promises the log holds no transcripts or translations.
- **Cadence:** Soniox wants audio "in real-time or near real-time speed" and may disconnect on prolonged bursts.
  Mic audio buffered while STT is down (max 10 s, `maxPendingInputAudioBytes`) is therefore sent paced at 1.5x real
  time after the reconnect (`_drainTick`), never in one burst.
- STT and TTS connections close after ~40 s without client messages; TTS keepalive is `{"keep_alive": true}` (sent every 20 s).

## 3. Soniox Realtime TTS Protocol (`wss://tts-rt[.eu].soniox.com/tts-websocket`)
- **Stream config:** one JSON per stream: `{"stream_id", "model": "tts-rt-v2", "language", "voice", "audio_format": "pcm_s16le", "sample_rate": 24000}`. `language` is mandatory; no `type` fields.
- **Text:** `{"stream_id", "text", "text_end"}`; **cancel:** `{"stream_id", "cancel": true}`.
- **Responses:** `audio` (base64) + `audio_end`, then `{"terminated": true}`. A stream is complete only after `terminated`. After a stream error the server also sends `terminated`.
- **Limits:** 5 concurrent streams per connection (`TtsStreamManager` uses max 4, queues the rest). A stream without text for "a few seconds" (no `text_end`) fails with `request_timeout` (408); keepalives don't extend it.
- **Segmenting (`TranslationSegmenter`):** one TTS stream per sentence. Forward complete words only; end streams at confirmed sentence punctuation (followed by whitespace), STT `<end>`, or idle (`defaultIdleClose` 1.8 s, must stay above typical translation burst gaps ~1.6 s and below the 408 timeout). Never end streams at commas (prosody breaks, more streams → 429).
- **Errors:** retry 408/429/5xx with the *same* `stream_id` after `terminated` (keeps playout order) if the stream produced no audio yet, or if playout has played none of it (`PlayoutScheduler.discardSegment` drops the partial audio, the sentence is synthesized again as a whole). Otherwise emit an end marker. The same rule applies to streams cut off by a TTS reconnect; a stream whose audio is complete is never re-sent.
- **Stall detection:** a configured stream whose text is complete must keep delivering. No message for `stallTimeout` (3x last TTS latency within 3–6 s, doubled per stall in a row up to 4x, reset by audio) → `onStalled` → the TTS connection is replaced. Open streams (text still coming) are not watched: silence is normal there.
- **Account limit:** besides 5 streams per connection, the docs list 3 concurrently running TTS streams across all connections by default; `maxConcurrentStreams` is 4, so the 4th can get a 429 (retried).
- **Sequence numbers** (`streamIndex * 1000000 + chunkIndex`) are assigned on receipt and stay monotonic for the whole session, including reconnects (`connect(newSession: false)`). Chunks of one stream therefore never arrive out of order (one TCP connection, no server-side index); only whole streams overtake each other.
- **Announcement:** when a stream is opened, `TtsStreamManager` emits an event without audio (chunk index 0, not last). Every stream later gets an end marker (termination, error, `endFallbackTimeout` 8 s).

## 4. Playout (`PlayoutScheduler`)
- Segments (TTS streams) play strictly in stream-index order. An announced segment keeps its place until its audio or end marker arrives, also when later segments already have audio (a slow or retried stream must not cost a sentence). Safety net: after `maxSegmentWaitMs` (10 s) without audio or end it is skipped; its late audio is then dropped (`lateSegmentsDropped`).
- **Start delay per segment** (talkspurt-style): a segment starts when complete or when its first chunk waited `targetDelaySeconds`. The target is learned from arrival curves: `need = max(arrival_i − first − audioBefore_i)`, target = p90(last 10) + 0.3 s, raised immediately, lowered max 15 % per segment. Starvation is only acceptable *between* segments.
  After the target delay a segment still needs 0.3 s of audio buffered (`minStartBufferSeconds`), waiting at most 1 s more for it.
- **Rebuffering:** a segment that ran dry mid-speech continues only once 30 % of the target delay is buffered again (0.5–1.5 s), it is complete, or the first new audio waited that long; it resumes with a 5 ms fade-in. One stall gives one pause instead of stutter.
- **Pause shaping:** leading/trailing TTS silence is trimmed (−45 dBFS); pause after a segment = 350 ms (sentence) / 150 ms (clause) / 80 ms (soft), scaled down when behind.
- **Catch-up:** backlog above target → shorten pauses first, then speed up to 1.25x (ramp 0.05 per segment, pitch-preserving via AudioTrack `PlaybackParams`); emergency (≥12 s) 1.3x without pauses.
- Feeds the output with ~1 s lookahead (covers stalls of the Dart isolate); ordering/timing decisions stay in Dart and only happen at segment boundaries. Uses `package:clock` → testable with `fake_async`.

## 5. Audio Output
- **Android:** `PcmStreamPlayer.kt` writes PCM continuously into one AudioTrack (MODE_STREAM) — no gaps between chunks. Reports played/queued frames and the AudioTrack underrun count every 50 ms. Frame counters are atomic; `flush` is requested on the main thread and executed by the writer thread (`AudioTrack.flush()` resets the playback head, so the counters restart with it). A device underrun while audio of the running segment was ready is logged as feed underrun (underruns at natural pauses are normal).
- **Fallback (`AudioPlayersPcmOutput`, e.g. Web):** WAV batches of 1–2 s via `audioplayers`; every `play()` leaves a small gap. Web autoplay: unlock with `AudioPlayer.resume()` on a user gesture. `onPlayerComplete` fires early on Web — use the computed PCM duration.

## 6. Android
- `TranslationForegroundService` (type microphone) keeps the mic alive in background / screen off.
- **Bluetooth:** recording uses `AndroidRecordConfig(manageBluetooth: false)` and `audioRouteChange: follow`. The `record` plugin otherwise switches a BT headset into its call profile (SCO/HFP, `setCommunicationDevice`), which conflicts with A2DP media playback: the headset mic goes silent or capture pauses whenever TTS plays. Input comes from the phone mic, output stays A2DP.
- Don't apply the `audioplayers` global `AudioContext` on Android (it sets speakerphone / audio mode system-wide); TTS plays via the native AudioTrack there.
- Mic voice processing (AEC/NS/AGC) mode `auto`: off with headphones (it suppresses speech during playback even without echo), on with loudspeaker (prevents our own TTS echo from being transcribed).

## 7. UI
- **Home:** language pill (spoken → target, locked while translating), big brand-gradient start/stop button with the
  mic level as a ring *outside* the button (stays visible while it shows stop), status pill with running time while
  live, translated text in one uniform style (no fading of older sentences).
- **Reading aloud** ("Vorlesen" chip in the transcript header) is off by default (text only, saved setting).
  Off: no TTS WebSocket at all (no TTS cost), tokens don't reach the segmenter. Switching on while live opens TTS
  and first speaks `speechResumeText` (last complete sentence + sentence in progress), then continues live;
  switching off clears playout (`PlayoutScheduler.clear`) and closes TTS (`TtsStreamManager.abandonAll` keeps
  stream indices monotonic).
  Without an API key the `ApiKeySetup` card sits on top and the translator below is greyed out and read-only;
  the key is checked (region) on OK, saved if accepted, and the region hint stays until "Verstanden".
- **Debug mode** (settings switch, off by default): shows the TTS buffer/latency card and the technical options
  (TTS engine, mic voice processing, source transcription, mic recording, log viewer). Those options only take
  effect while debug mode is on: `SettingsRepository` getters return defaults otherwise (`raw: true` reads the
  stored value for the settings screen).
- **Settings:** back top left (discards changes), "Speichern" top right in the app bar.
- **Source language** defaults to automatic detection (no `language_hints`).
- **Launch:** native launch screen = brand color (Android 12+ supports no gradient there) / gradient (< 12);
  `SplashOverlay` fades in the brand gradient with "Auditorium", the home screen loads underneath.
- **Launcher icon:** adaptive icon, store artwork as 108 dp background layer (68 dp artwork inside, safe for all
  masks); legacy PNGs with rounded corners. Notification icon is the white vector `ic_stat_auditorium`.

## 8. i18n
- UI languages: en (template + fallback for unsupported device languages), de, ru, es, fr.
- All UI texts live in `lib/l10n/app_<lang>.arb` (gen-l10n, `l10n.yaml`; generated `app_localizations*.dart` next to
  them). Add every new text to all five ARB files; counts use ICU plurals (Russian needs one/few/many).
- No user-visible strings in providers/services: `TranslationProvider` exposes `TranslationStatus` (+ error / attempt),
  the home screen localizes it. `LogReport.share` takes the localized subject/text from the caller.
- Android notification texts: `android/app/src/main/res/values*/strings.xml`.

## 9. Logging (`AppLogger`)
- In-memory session log, shown in the log viewer and attached to bug reports (also from release builds). Warnings
  and errors have their own buffer (1000) so they survive when routine entries (4000) roll over in long sessions.
- **Budget: about two routine lines per sentence, nothing per token, text piece, audio chunk or mic frame.**
  Per sentence: `TTS stream-N: …` (`TtsStreamManager._logSummary`: text pieces and longest gap between them, first
  audio, audio arrival, retries/errors, how it ended) and `stream-N: played …` (`PlayoutScheduler._logSummary`:
  `text→audible`, state at start, needed vs. learned start delay, backlog, speed, underruns).
- Once a minute and at stop: `Session stats: …` (`TranslationProvider._logStats`) with the totals; mic diagnostics
  (`MicDiag`) also once a minute.
- Anything abnormal is a warning or error (lost connections, stalls, retries, underruns, dropped or discarded
  audio). Things that repeat during an outage are logged once per outage (mic buffering, deferred TTS text) or
  thinned out (failed reconnect attempts: the first three, then every 10th).
- No original-language text ever; translated text only in debug builds (in the `TTS stream-N` line).
- New measurements belong in one of the summary lines or the session stats, not in a new per-event line.

## 10. Glossaries
- Presets live in `assets/glossary/*.txt` (bundled). New presets: follow `docs/glossary_template.txt`
  (format, content rules, how to register the preset and test it).

## 11. Version / Build
- Version name = `version` in `pubspec.yaml`; build number (Android `versionCode`) = commit count on HEAD;
  commit = `--dart-define=GIT_SHA` (short hash, `-dirty` with uncommitted changes). `tool/build_release.sh
  [target] [flutter args]` sets both. `AppVersion.label` ("1.1.0 (74, a1b2c3d)", `dev` without commit) is
  logged at start, in the log export header and shown at the bottom of the settings.
