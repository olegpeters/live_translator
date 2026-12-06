# Experiment: collect text before TTS instead of delaying audio

Status: idea, not implemented. Written down 2026-12-07 after the playout stability work
(branch `playout-stability`). Nothing here is measured yet.

## Hypothesis

The start delay the playout learns (`PlayoutScheduler._targetDelaySeconds`, 2.5 s at session
start) mostly compensates for **how the text arrives**, not for the network.

Today every complete word is forwarded to the open TTS stream at once
(`TranslationSegmenter._process`). Translation tokens come in bursts roughly 1.6 s apart, so
the audio of one sentence also arrives in bursts: a clause, then nothing while the next clause
is being translated. To avoid running dry mid-sentence, playout has to wait before it starts.

If the words of a sentence were held back and sent together, the TTS would get the sentence
(or a large part of it) at once and deliver its audio contiguously, faster than real time.
The start delay could then drop towards its minimum (0.5 s).

Expected side effects, all unverified:

- fewer 408 `request_timeout` errors and fewer sentences split by `defaultIdleClose` (1.8 s),
  because a stream is opened later and sits idle for less time;
- better prosody, because the TTS sees more of the sentence before it starts speaking;
- fewer concurrent streams, because each stream is open for a shorter time.

The open question is the total latency (speaker says it → listener hears it). The delay moves
from the audio side to the text side; whether the sum gets smaller, stays equal or grows is
what the experiment has to show.

## Check the hypothesis first, without code

The existing log already answers whether the hypothesis holds. Take logs of a few real
sessions (debug mode, log viewer) and look at:

| Log line (tag) | What it tells |
|---|---|
| `TTS stream-N: C chars in P pieces over Xs (max gap Ys), first audio after Zs, …` (SonioxService) | How the text of the sentence arrived (the bursts) and the TTS latency Z. Z is the floor for the start delay if the text is sent at once. |
| `stream-N: played …, text→audible Ts, start waited … (buffered …, complete\|partial), need Xs, target A→Bs, …` (PlayoutScheduler) | `need`: start delay this segment would have needed. `complete`: all audio was there before playout began. `text→audible`: first text sent to TTS until it is heard. |
| `underrun …` / `continues after underrun …` (PlayoutScheduler, warnings) | How often the current scheme fails anyway. |
| `Session stats: …` (TranslationProvider, once a minute) | Totals: segments, underruns, learned target, translation latency. |

Join the two per-sentence lines by `stream-N` and compare `need` for sentences with one text
piece against sentences with several pieces.

The hypothesis is supported if segments with a single text piece need clearly less start
delay (roughly the TTS latency) than segments with several pieces. If the need is similar in
both cases, the delay comes from the network or the TTS itself and this experiment is pointless.

## Proposed change

In `TranslationSegmenter`: hold complete words back instead of forwarding them, and release
the held text to the TTS stream when the first of these is true:

1. the sentence is complete (confirmed sentence punctuation, as today);
2. STT signals the end of the utterance (`<end>`) or the stream is flushed (stop);
3. the oldest held word has waited `holdMax` (start value: 2.0 s);
4. the held text has reached `holdChars` (start value: 80 characters).

After the first release of a sentence the stream is open. Two variants to compare for the
rest of that sentence:

- **A, hold once:** further words are forwarded at once, as today. Simple; only the start of
  each sentence is collected.
- **B, hold always:** the same four rules apply again to every following batch. Fewer, larger
  bursts; but the open stream may sit idle up to `holdMax`, which has to stay well below the
  408 timeout ("a few seconds", observed 2–3 s). With B, `holdMax` therefore cannot be much
  above 1.5 s.

Start with A.

Rules that must not change: only complete words are sent, streams end at confirmed sentence
punctuation / `<end>` / idle, never at commas, and `defaultIdleClose` stays as the last resort.

## How to build it

- `TranslationSegmenter`: new optional constructor parameters `holdMax` and `holdChars`
  (null = today's behaviour), a timer for rule 3, and the hold check in `_process` before
  `_emit(ready, isEnd: false)`. `_closeStream` and the sentence-end path already send
  everything pending, so rules 1 and 2 need no new code.
- `SettingsRepository`: a debug-only setting (like the other technical options, it must
  return the default while debug mode is off), a switch on the settings screen, texts in all
  five ARB files.
- `SonioxRealtimeTranslationService`: pass the setting to the segmenter at `connect`.
- Log one line per release with the reason (sentence / end / time / length) and the hold
  time, so sessions can be compared.
- Tests in `test/core/translation/translation_segmenter_test.dart` with `fake_async`: each of
  the four release rules, variant A forwarding after the first release, and unchanged
  behaviour with the setting off.
- Nothing in `PlayoutScheduler` has to change: it learns the smaller need by itself (it
  lowers the target by at most 15 % per segment, so give it 10–20 sentences).

## What to measure

Same speaker material with the switch off and on (a recorded talk played to the microphone
is enough; `Mic recording` in debug mode keeps the input). Per run, from the log:

- learned start delay after it has settled (`target A→B`, or `target` in the session stats);
- underruns per 100 segments;
- 408 errors and streams closed by the idle timer (boundary `soft`) per 100 segments;
- 429 errors (concurrency);
- **total latency:** `text→audible` of the playout line **plus the hold time** logged per
  release (with the switch on, the clock of `text→audible` only starts when the held text is
  sent). This is the number that decides.

Success: total latency not worse than today (within about 0.3 s) with clearly fewer
underruns and idle splits, or clearly lower latency at equal stability. Otherwise drop it.

## Risks and open questions

- **Long sentences.** With rule 3 and 4 a long sentence still starts after at most `holdMax`
  or 80 characters, but its start is later than today by up to `holdMax`. If the learned
  delay does not drop by at least as much, latency grows. This is the main way the
  experiment can fail.
- **Does the Soniox TTS start speaking before the text is complete?** Assumed yes (the
  bursty audio arrival suggests it), but not verified. If it waits for more text or for
  `text_end`, collecting text costs nothing and variant B becomes attractive.
- **Can text extend the 408 timeout?** Keepalives do not. Whether an empty or whitespace
  text message does is unknown; if it did, `defaultIdleClose` could be raised and sentences
  split less often. Worth one manual test, independent of this experiment.
- **Interaction with "reading aloud on" (`speechResumeText`).** The resume text is a complete
  sentence plus the sentence in progress; the first is released by rule 1, the second falls
  under the hold rules. Should need no special case, but test it.
- **Onboard TTS engine** is not affected (it has its own sentence buffer in
  `TranslationProvider`).
