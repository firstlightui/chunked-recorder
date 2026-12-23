# Chunked Recorder for NativePHP Mobile

Record mono AAC-LC at about 64 kbps. Each chunk is an independently playable ADTS file (`audio/aac`). The receiver can append the bytes in sequence order. The app owns consent, identity, upload grants, the receiving service and finalization. The plugin owns capture, local storage and retries.

**Use a direct HTTPS endpoint that never redirects and a short-lived upload grant for just this recording.** Never pass an account token. The iOS background transfer service follows redirects automatically and can retain copies of the request and audio. See [receiver and device checks](VERIFICATION.md) before enabling capture.

## Install in a native build

Requires PHP 8.3+, NativePHP Mobile 4.10.2 or compatible 4.x, iOS 18.2+ or Android API 29+. NativePHP Mobile 4.10.2 defaults to Android API 33. To support API 29–32, set `NATIVEPHP_ANDROID_MIN_SDK=29` before rebuilding, provided your other plugins also support 29.

Install the plugin in your app. If Composer does not already know the package, run `composer config repositories.recorder vcs https://github.com/firstlightui/chunked-recorder` first.

```sh
composer require 'firstlightui/chunked-recorder:^1.0'
php artisan native:plugin:register firstlightui/chunked-recorder
php artisan native:plugin:validate vendor/firstlightui/chunked-recorder
```

If the app has no `NativeServiceProvider`, publish it with `php artisan vendor:publish --tag=nativephp-plugins-provider` before registration. Rebuild both platforms from staging for store distribution. An OTA update cannot add the bridge, service, delegate or permissions.

- iOS adds `NSMicrophoneUsageDescription`, audio and processing background modes and `BGTaskSchedulerPermittedIdentifiers` entry `dev.firstlightui.chunked-recorder.upload`. Localize the microphone explanation for your app. Preserve other task identifiers. The plugin supplies the background URL session callback on `AppDelegate`. A host that already implements that selector needs a shared dispatcher before integration.
- Android adds `RECORD_AUDIO`, `INTERNET`, `ACCESS_NETWORK_STATE`, `WAKE_LOCK`, `FOREGROUND_SERVICE` and `FOREGROUND_SERVICE_MICROPHONE`. Keep the non-exported microphone foreground service, its ongoing notification, and the default WorkManager initializer. The manifest includes WorkManager 2.10.1 and OkHttp 4.12.0.
- The pre-compile hook redacts recorder arguments from the generated NativePHP bridge logs on both platforms. It fails on unknown templates. Review the generated bridge after shell upgrades. Do not log headers in application code, traces, analytics or the receiving proxy.

## Capture and observe

Persist a unique opaque ID and the exact URL template in app state before starting. Use 1–128 ASCII letters, numbers, underscores or hyphens for the ID. Never reuse a destination for another recording, even after cancel. Only one recording may be active or paused. Stopped recordings can keep sending independently.

```php
use FirstlightUI\ChunkedRecorder\Facades\ChunkedRecorder as Recorder;
use FirstlightUI\ChunkedRecorder\RecorderException;

// Values come from the app's trusted session service. Leave {n} literal.
$url = "{$prefix}/{$sessionId}/segments/{$segmentId}/chunks/".'{n}';
$headers = ['Authorization' => 'Bearer '.$uploadGrant];

try {
    $snapshot = Recorder::start($segmentId, $url, $headers, timesliceMs: 5000);
} catch (RecorderException $e) {
    if ($e->reason !== 'PERMISSION_PENDING') {
        throw $e;
    }
    // Show Start again after the permission prompt. Capture has not begun.
    return;
}
```

Start and resume only from a visible app after explicit user action. The timeslice defaults to 5000 ms, range 1000–60000. Encoder frame boundaries and padding affect decoded durations. Use `elapsedMs` for captured time. Pause and stop flush the final partial chunk. A crash can lose the uncommitted tail. Reopening the app never restarts the microphone.

```php
$paused = Recorder::pause($segmentId);
// Only when the user chooses Resume:
$live = Recorder::resume($segmentId);
// When the user finishes:
$last = Recorder::stop($segmentId);
```

Listen with `#[OnNative(RecordingUpdated::class)]` using `Native\Mobile\Attributes\OnNative` and `FirstlightUI\ChunkedRecorder\Events\RecordingUpdated`. Events are best-effort UI updates. On activation, after a restart and before finalization, read `Recorder::status($segmentId)` for each known ID. Do not authorize a write or finalize on an event alone. Start, pause, resume, stop, retry and status return the same snapshot type.

| Field | Meaning |
| --- | --- |
| `id`, `state` | App ID and `recording`, `paused` or `stopped` |
| `reason` | Empty or `user`, `interruption`, `mic_lost`, `route_changed`, `process_restart`, `storage_error`, `capture_error` |
| `elapsedMs`, `level` | Captured milliseconds and a normalized 0–1 meter, not calibrated decibels |
| `total`, `uploaded` | Durable chunks and acknowledged chunks. Their difference includes any rejected chunk, even after a 409. |
| `failed`, `needsCredentials` | A blocked head chunk (0 or 1), and whether a 401/403 requires replacement credentials |
| `uploadStatus` | Blocking HTTP status, or 0 when there is no blocking HTTP response. A local failure can have `failed = 1` and status 0. |

Handle `PERMISSION_DENIED` in settings. `BUSY`, `NOT_FOUND`, `INVALID_STATE` and `INVALID_ARGUMENT` indicate an invalid operation. On `STORAGE_ERROR`, `CAPTURE_ERROR` or bridge errors, reconcile status and surface the problem. Android starts the service asynchronously, so capture failure may appear as a later pause. Never silently restart after a call, microphone loss or route change.

## Finish without waiting for uploads

Use one recorder ID per segment. `stop($segmentId)` returns a `RecordingUpdated` with `state = stopped` after flushing the tail and saving the count. `finalCounts()` returns one entry, for example `['s9' => 3]`. A stopped segment with no samples returns zero. Calling `finalCounts()` before Stop throws. The plugin does not know which segments belong to a session.

```php
$counts = [];
foreach ($segmentIds as $id) {
    $last = Recorder::stop($id); // Safe to repeat for earlier segments.
    $counts += $last->finalCounts();
}
// Persist (object) $counts and submit it with the app's Finish request.
```

`total` counts each committed sequence once, including acknowledged, in-flight and queued chunks. Pause and resume on the same ID continue the sequence. A new server segment needs a new ID and Start. Retry and relaunch never add to the count. After a crash, recover the committed count with Status and stop any paused segment. Do not infer a count from elapsed time, files remaining, events or upload attempts.

Send Finish immediately for a normal stop, even offline via an app outbox. Do not wait for `ready()` (all nonempty audio acknowledged). The receiver must accept outstanding PUTs until all expected sequences arrive. Surface terminal failures separately, never present them as successful completion. Do not cancel or revoke on a pending Finish.

## Upload, refresh and delete

Native sends raw `PUT` bodies to the literal terminal `/{n}` replaced by `0`, `1`, …, with `Content-Type: audio/aac`. Use an ASCII HTTPS path without userinfo, query, fragment or dot segments. Header names use letters, digits and hyphens; values use printable ASCII. The transport owns cookies, host, content type, framing and connection headers. Do not use cookies or credentials in URLs.

Return a status only, with no redirect or `Location` header. Reserve 409 exclusively for sealed or discarded sessions. **Do not use 409 for a retryable conflict.**

| Response | Action |
| --- | --- |
| 201 / 204 | Stored or identical duplicate. Advance `uploaded` and remove this chunk. |
| 401 / 403 | Keep the audio, clear headers and block uploads with `needsCredentials = true`. Capture can continue. |
| 404 | Stop capture and uploads, mark failed and retain audio. |
| 409 | Stop and mark failed. Delete only the rejected chunk at index `uploaded`. Keep later audio. Neither counter changes because of the rejection. |
| 413 / 422 | Stop and report the status. Retain audio. |
| Network failure, 429, 500–599 | Retry the same sequence and bytes with backoff. |
| Other responses, including 200, 202 and redirects | Stop and retain audio. A changed final URL or `Location` maps to 302. |

Terminal HTTP failures block Resume and Retry. Read `uploadStatus` on Status after relaunch. For 401/403 the app owns **one refresh attempt** while still authorized. Deduplicate repeated events and polls, and surface a second rejection instead of entering a refresh loop. The plugin never requests a token. Keep the same URL and replace the full header map:

```php
$snapshot = Recorder::status($segmentId);
if ($snapshot->needsCredentials && $appAllowsOneRefresh) {
    // Reauthorize ownership first. Do not renew discarded or revoked recordings.
    $snapshot = Recorder::retry($segmentId, $url, ['Authorization' => 'Bearer '.$freshUploadGrant]);
}
```

Issue grants that expire within hours and can only PUT chunks for this recording. The plugin cannot distinguish an upload grant from a login credential. Revoke grants on finalization, discard and logout. After successful server finalization, call `Recorder::cancel($segmentId)` to forget local bookkeeping. Cancel also discards unsent data if called earlier.

On logout, warn about unsent audio, block new recording actions and credential refresh, revoke grants and run `Recorder::wipe()` even if revocation fails offline. Treat a thrown exception as an incomplete wipe and retry before allowing another account. Cancel and wipe stop local tasks and remove plugin data. Neither can recall an in-flight request or delete server data. The receiver must reject revoked grants and handle remote deletion separately.

## Storage and background limits

Android keeps audio and metadata in an app-private, backup-excluded SQLite database encrypted per entry with AES-GCM and an Android Keystore key. WorkManager receives an opaque identifier and sends decrypted bytes from memory. OkHttp rejects redirects. Force-stop, battery restrictions and network constraints can delay work.

iOS uses `completeUntilFirstUserAuthentication` on backup-excluded raw AAC files so capture and file-backed background uploads work while locked after first unlock. **This is OS file protection.** An app process can read the audio after first unlock, including while locked. Metadata is separately encrypted with a device-only Keychain-backed key. The system owns background session copies and their cleanup. `BGProcessingTask` can retry remaining work at the OS's discretion. Neither scheduling nor a completion deadline is guaranteed. After force-quit, reopen the app and reconcile status.

## Pest

```php
use FirstlightUI\ChunkedRecorder\Events\RecordingUpdated;
use FirstlightUI\ChunkedRecorder\Facades\ChunkedRecorder as Recorder;

$bridge = Recorder::fake();
$bridge->respond(new RecordingUpdated('s9', 'paused', 'route_changed', 1270, 0, 1, 0, 0));
expect(Recorder::status('s9')->reason)->toBe('route_changed');
expect($bridge->calls[0]['method'])->toBe('ChunkedRecorder.Status');
```

Queue `respond()` or `fail('PERMISSION_DENIED')` per bridge call. To model expired credentials, set `failed: 1, needsCredentials: true, uploadStatus: 401`. When the queue is empty, Stop and Status repeat the last stopped snapshot by ID. Cancel and wipe clear the corresponding snapshots and default to success. The fake records method, ID, timeslice and header names only. It does not record, send data or dispatch events. For direct injection use `new ChunkedRecorder($transport)` from the package root namespace with a closure accepting the bridge name and JSON and returning NativePHP's flat JSON response.
