# Download speed research — what is actually fastest on iOS

Question (Rafi, 2026-12-27): support every file type, fastest possible
background downloads, proven methods only.

Updated 2026-12-29: keep the same integrity rules, raise practical
throughput (8 connections, 32 MiB segments, Range proof when HEAD
hides it, vault downloads use parallel Range too).

## Findings

1. **Background = background URLSession.** Tasks run in the system
   daemon (nsurlsessiond), continue while the app is suspended or
   terminated by the system, and relaunch the app to deliver events
   (Apple docs: "Downloading files in the background"). No other
   public API downloads in the background. Force-quit by swipe stops
   transfers until reopen — same limit as uploads, no workaround.
2. **Parallel Range segments beat per-connection throttling.** Many
   file hosts throttle a single connection; N parallel Range tasks
   multiply throughput there. On unthrottled hosts parallel ranges
   measured *no gain* (archive.org: 5.9s single vs 7.2s 4 ranges,
   naqi plan) and ranged chunking measured 46x on a throttled stream
   (0.8 -> 37 MB/s). So: segment only when the server proves Range
   support, never blindly.
3. **Segmentation works in the background** because each segment is
   an ordinary background download task with a Range header on the
   same background session; the daemon runs them all.
4. **HTTP/2/3, connection reuse, TLS**: negotiated by URLSession;
   no public knob beats it. `httpMaximumConnectionsPerHost = 8`
   lets HTTP/1.1 LAN hosts use real parallel connections; HTTP/2
   multiplexes. `isDiscretionary = false` starts immediately.
5. **Resume**: single-stream `resumeData`; segmented = finished
   segment files persist, in-flight segments keep resume blobs
   when the pause path can produce them.

## Applied in DownloadEngine

- Background session, discretionary off, launch events on,
  constrained/expensive networks allowed, 8 connections/host,
  high task priority, expected-bytes hints for daemon scheduling.
- HEAD probe, then a 1-byte Range GET if HEAD omitted Accept-Ranges
  or size. Files >= 8 MiB on Range servers split into 32 MiB
  segments; ALL tasks created up front in the foreground.
- Segment response validated: 206 + matching Content-Range + exact
  staging length. ETag / If-Range when the probe saw a strong ETag.
  A 200 means Range was ignored — that response is the whole file.
  Final assembled size must match Content-Length.
- Browser cookies + User-Agent + Referer captured at pick time so
  gated links keep working in the daemon. Confirm-sheet headers are
  prefetched so «تنزيل» creates tasks before the user can leave.
- Vault gallery downloads (`/api/app/file/:id/download`) use the
  same Range plan on a dedicated session; share/save still falls
  back to one stream if Range fails.
- Live Activity stays only while a download is queued or in flight,
  and every orphan is ended on launch / idle / cancel.
- No extension allow-list: any URL downloads; the page scan lists
  every link, known file types first.

## Upload side (same pass)

- Pipeline: each  chunk starts uploading the moment its slice lands.
- Server advertises 8 MiB and accepts 16 MiB; the client sends 16 MiB
  and falls back to 8 MiB on HTTP 413.
- Files <= 32 MiB use one-shot. Large files hash in parallel with
  the first bytes; verification still requires the fingerprint.
- Exists/dedup probes no longer gate the first byte.

## Honest limits

- Force-quit (swipe) stops downloads until the app reopens.
- Servers without Range / without Content-Length: single stream.
- HEAD-blocking servers: Range GET probe, else single stream.
- Speed ceiling is the link + host; segmentation only removes the
  per-connection throttle, it cannot exceed the connection itself.
- After the phone finishes sending, Kali still encrypts and stores
  to Telegram. That tail is server-side, not the iOS pipe.

Sources: Apple Developer Documentation (background downloads);
github.com/haithamassoli/naqi download-speed plan (measurements);
scriptingapp.github.io DownloadManager guide (mode limits);
github.com/Kyle-Ye/SwiftyDownloadManager (engine comparison).
