# Jot (next release)

If an update fails and the older Jot cannot be put back in Applications, Jot now keeps that copy and opens it instead of deleting it.

Live-tap dictation now skips post-onset voice-activity checks, streaming speaker diarization, and background live cleanup on 200 ms slices, lowering CPU load and streaming latency while keeping word timings for the end-of-session speaker pass and keeping saved live-tap rows as recognized.

Dictation, Fix typos, and Suggestions now activate Electron and Chromium accessibility only on demand instead of on every app switch, verify synchronous accessibility writes immediately without a 70 ms delay, and start typed-text readback at 20 ms while keeping the full 750 ms patience for slower editors.
