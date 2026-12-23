## firstlightui/chunked-recorder

Use `FirstlightUI\ChunkedRecorder\Facades\ChunkedRecorder` for `start($id, $url, $headers, timesliceMs: 5000)`, `pause`, explicit `resume`, `stop`, `status`, `retry($id, $url, $newHeaders)`, `cancel` and logout `wipe()`. Register the plugin and rebuild the native shell. Never start or resume without user action.

Supply a trusted direct HTTPS URL ending in literal `/{n}` and a short-lived, recording-only upload grant. Never send account credentials. iOS follows redirects, so require a redirect-free endpoint and proxy even on auth failures. Only 201/204 acknowledge a chunk. On 401/403 (`needsCredentials`), the app may refresh once and retry the identical URL. Network failures, 429 and 5xx back off. Report terminal `uploadStatus` to the app. Reserve 409 for sealed/discarded sessions: it deletes the rejected chunk.

Use `Events\RecordingUpdated` for UI. Collect `stop($id)->finalCounts()` by segment ID for Finish without waiting for uploads. Keep the receiver open until all expected chunks arrive. Revoke on seal, discard or logout. Always wipe on logout. Use `ChunkedRecorder::fake()` for Pest. See README.md and VERIFICATION.md for platform constraints.
