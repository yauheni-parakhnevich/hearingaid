# Live audio stream

Date: 2026-12-08
Status: approved design, pending implementation plan
Consumer: teleprompter (github.com/yauheni-parakhnevich/teleprompter), which
transcribes calls live with WhisperLiveKit.

## Goal

Expose the audio being recorded, as it is captured, to a local subscriber.
Recording, the `stop` pipeline, summaries and the CLI do not change.

## Why a separate socket

`ControlServer` serves one client at a time, synchronously, and closes after
one reply. `stop` holds that socket until whisper finishes, which takes
minutes. A long-lived stream there would block `start`/`stop`, and the stream
could not report "capture ended" while `stop` is still post-processing. The
stream gets its own Unix socket,
`~/Library/Application Support/hearingaid/audio.sock`, with its own accept
thread and one writer thread per subscriber.

## Wire format (server → client only)

```
frame   := track:UInt8  length:UInt32 (big-endian)  payload:[UInt8; length]
track   := 0 = you | 1 = others | 2 = room (mic-only) | 255 = event
audio   := PCM s16le, 16 kHz, mono
event   := UTF-8 JSON, one of
           {"event":"state","recording":false}                       (sent on connect while idle)
           {"event":"started","folder":"…","micOnly":false,"startedAt":"<ISO-8601>"}
           {"event":"stopped","folder":"…"}
```

- On connect while recording, the server sends `started` first, so a late
  subscriber learns the folder and the wall-clock start.
- `stopped` is sent when capture ends, i.e. at the start of `finish()`,
  before post-processing. The subscriber does not wait for whisper.
- Clients may connect while idle and stay connected across recordings.

## Components (`HearingAidCore`)

**`LiveTap`**: one per track.
- Called from the mic tap closure and the system IOProc with the buffer *as
  interpreted with its actual current format*, the same format
  `RateAdaptingWriter` uses. Bluetooth HFP rate flips therefore convert
  correctly instead of streaming chipmunk audio.
- Converts with `AVAudioConverter` to 16 kHz / mono / Int16. The converter is
  rebuilt when the source format changes.
- When the broadcaster has no subscribers, returns immediately and does no
  conversion work.
- The IOProc runs on a real-time thread. The tap only copies the buffer into
  a lock-free/short-lock queue. Conversion runs on a dedicated serial queue,
  never on the IO thread.

**`AudioBroadcaster`**: owns `audio.sock`.
- Accept thread; per subscriber, a bounded queue (~5 s of audio across tracks).
  When the queue is full, the oldest audio frames are dropped (never event
  frames) and one warning per episode is logged.
- A write error or EPIPE drops the subscriber. `SIGPIPE` is already ignored,
  or set `SO_NOSIGPIPE`.
- `RecordingSession.start()` → `started` event; `finish()` → `stopped` event
  before `PostProcessor` runs.

## Unchanged

Wav writing, `stop`/`process`/`summarize`, config, CLI, launchd agent.

## Signing note

`make-app.sh` signs ad hoc (`--sign -`). After rebuilding and reinstalling,
verify that the system-audio grant survived: record 10 s with sound playing
and check that the `others` stream/track is non-silent. An unauthorized tap
yields zeros without error.

## Tests (HearingAidTests)

- Frame encode/decode round trip, including event frames.
- Broadcaster: a slow subscriber drops the oldest audio but keeps events; a
  disconnected subscriber is removed; no subscribers → `LiveTap` skips work.
- Conversion: 48 kHz float32 stereo and 24 kHz float32 mono buffers → 16 kHz
  s16 mono. Length within ±1 frame of expected; a sine stays non-silent.
- Late subscriber receives `started` with the current folder.
