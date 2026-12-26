# Download speed research — what is actually fastest on iOS

Question (Rafi, 2026-12-27): support every file type, fastest possible
background downloads, proven methods only.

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
   same background session; the daemon runs them all. (Some
   download-manager apps restrict multi-range to foreground by
   design choice, not platform limit.)
4. **HTTP/2/3, connection reuse, TLS**: negotiated by URLSession;
   no public knob beats it. `httpMaximumConnectionsPerHost = 6`
   (browser-class) lets HTTP/1.1 hosts use real parallel
   connections; HTTP/2 multiplexes. Multipath handover avoids
   restart on Wi-Fi/cellular switch. `isDiscretionary = false`
   starts immediately instead of waiting for "ideal" conditions.
5. **Resume**: single-stream `resumeData`; segmented = finished
   segment files persist, only the in-flight segment restarts
   (~12 MiB bound). Per-segment retry with exponential backoff.

## Applied in DownloadEngine

- Background session, discretionary off, launch events on,
  waitsForConnectivity, multipath handover, 6 connections/host,
  high task priority, expected-bytes hints for daemon scheduling.
- HEAD probe (12s, foreground): size + Accept-Ranges. Files
  >= 16 MiB on Range servers split into <=6 segments of ~12 MiB,
  all created up front so leaving the app changes nothing.
- Segment response validated: 206 expected; a 200 means Range was
  ignored — that response is the whole file and is kept as the
  finished result, other segments cancelled. Final size verified
  against Content-Length before marking done.
- Browser cookies + User-Agent + Referer captured at pick time so
  gated links keep working in the daemon.
- No extension allow-list: any URL downloads; the page scan lists
  every link, known file types first.

## Honest limits

- Force-quit (swipe) stops downloads until the app reopens.
- Servers without Range / without Content-Length: single stream.
- HEAD-blocking servers: probe fails, single stream (never blocks).
- Pausing a segmented download re-fetches in-flight segments
  (<= ~12 MiB each); finished segments are kept.
- Assembly of a huge segmented file runs in the background-relaunch
  window (streaming copy); extremely large files may finish
  assembling on next foreground.
- Speed ceiling is the link + host; segmentation only removes the
  per-connection throttle, it cannot exceed the connection itself.

Sources: Apple Developer Documentation (background downloads);
github.com/haithamassoli/naqi download-speed plan (measurements);
scriptingapp.github.io DownloadManager guide (mode limits);
github.com/Kyle-Ye/SwiftyDownloadManager (engine comparison).
