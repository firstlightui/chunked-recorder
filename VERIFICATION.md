# Verify a recorder integration

Use a disposable account and synthetic tones only. Never record a conversation. Test with a controlled audio source in an isolated room or a wired test input. Use separate, disposable upload grants. Keep only device and OS versions, times, status codes, byte counts and pass/fail results in the report.

## Repeatable checks

From the package root, install Composer dependencies, Android SDK 36, JDK 21 and FFmpeg. The playback test skips without FFmpeg. On a Mac, install XcodeGen and select a simulator UDID.

```sh
composer install
composer test
tests/android/gradlew -p tests/android testDebugUnitTest
(cd tests/ios && xcodegen && xcodebuild -project Recorder.xcodeproj -scheme Recorder \
  -destination "platform=iOS Simulator,id=$UDID" test)
```

Register the plugin as described in the README. In the consumer, validate the manifest and run fresh native builds. Check the generated bridge redacts `ChunkedRecorder.` parameters, all eight functions register and the iOS background callback has exactly one owner. Verify the merged permissions, service, background modes and permitted task identifiers. Exercise the real PHP facade in the app: the hosted tests use bridge stubs.

## Check the deployed receiver before granting access

Test through the actual proxy and middleware with redirect following disabled. Use the exact path the app will supply. **Reject any 3xx or Location header.** Apple background uploads can follow redirects before the plugin sees the response. Checking the final URL cannot prevent disclosure.

1. PUT raw mono ADTS with `Content-Type: audio/aac` to sequence 0. Expect 201/204 only after durable storage. Lose the response, then replay identical bytes. Expect one stored chunk and a successful acknowledgement. Reject conflicting bytes without using 409. Repeat with a short final chunk and verify each chunk and the sequence-ordered concatenation decode with `ffmpeg -v error -xerror -i input.aac -f null -`.
2. Require direct 401/403 for missing, expired and revoked grants, 404 for a mismatched path, and 409 only for sealed or discarded sessions. Check permission boundaries for reading, deleting and finalizing. Test malformed paths, slash variants, oversized bodies, rate limits, maintenance and upstream errors. No login pages, redirects or HTML success responses. Reject HTTP in the app before sending anything.
3. Confirm a scoped grant expires within hours and stops working on discard, logout or finalization. Check debug and release logs, exception traces, proxy logs and analytics for a synthetic marker in headers. Do not include it in reports.

## On each physical platform

- Hold the second PUT open after acknowledging the first, then stop with a partial third chunk. Expect `total = 3`, `uploaded = 1` before releasing the second request. Repeat Stop after relaunch. Submit Finish with three expected chunks, deliver the remainder, and confirm sealing occurs only after all three arrive. In a separate run return 409 for the second chunk and verify only the third remains locally.
- Deny microphone access, then grant it. Confirm no capture before a user start. Check meter and elapsed time, default five-second slices, a custom slice and a partial tail. Check a second start is refused. Record for at least a minute while locked and verify continuity after unlock and the Android service notification.
- Interrupt separately with an incoming call, microphone loss and a Bluetooth route change. Check the reported pause reason and stable elapsed time. End the interruption and verify silence until explicit resume. Stop while paused and while recording.
- Go offline, stop, background and restore connectivity while locked. Record the time until the first retry and final acknowledgement. Distinguish daemon transfers from iOS processing opportunities. Test 503, then 401/403, then a new grant on the same URL. Verify identical sequence and bytes, no duplicate stored audio, and independent progress for two recordings.
- Terminate and reopen with pending work. Also test force-quit/force-stop and reboot before and after first unlock. Expect no automatic microphone restart. Reconcile status after opening. Check for missing or duplicated committed chunks. Do not promise when the OS will schedule work.
- Inspect backup exclusions and storage on test builds. Expect protected AAC files on iOS and encrypted entries on Android. Check credentials never appear in plaintext plugin metadata or scheduler input. System-owned iOS transfer copies are outside app cleanup control.
- Cancel one recording during a slow response. Wipe all during an offline logout, then reconnect and sign in as a different account. Check the microphone stops, queues and local files disappear, late callbacks cannot restore state, and the receiver rejects revoked grants. Repeat with a failed wipe and block account switching until cleanup succeeds.
