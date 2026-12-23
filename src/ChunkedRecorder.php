<?php

declare(strict_types=1);

namespace FirstlightUI\ChunkedRecorder;

use Closure;
use FirstlightUI\ChunkedRecorder\Events\RecordingUpdated;
use InvalidArgumentException;
use SensitiveParameter;
use Throwable;

final class ChunkedRecorder
{
    public const MIME_TYPE = 'audio/aac';

    /** @param  Closure(string, string): (string|false|null)|null  $transport */
    public function __construct(private readonly ?Closure $transport = null) {}

    public function start(string $id, string $url, #[SensitiveParameter] array $headers = [], int $timesliceMs = 5000): RecordingUpdated
    {
        if ($timesliceMs < 1000 || $timesliceMs > 60000) {
            throw new InvalidArgumentException('Use a timeslice between 1000 and 60000 ms.');
        }

        return $this->snapshot('Start', $id, $this->target($url, $headers) + compact('timesliceMs'));
    }

    public function retry(string $id, string $url, #[SensitiveParameter] array $headers = []): RecordingUpdated
    {
        return $this->snapshot('Retry', $id, $this->target($url, $headers));
    }

    public function pause(string $id): RecordingUpdated
    {
        return $this->snapshot('Pause', $id);
    }

    public function resume(string $id): RecordingUpdated
    {
        return $this->snapshot('Resume', $id);
    }

    public function stop(string $id): RecordingUpdated
    {
        return $this->snapshot('Stop', $id);
    }

    public function status(string $id): RecordingUpdated
    {
        return $this->snapshot('Status', $id);
    }

    public function cancel(string $id): void
    {
        $this->call('Cancel', compact('id'));
    }

    public function wipe(): void
    {
        $this->call('Wipe', []);
    }

    private function target(string $url, #[SensitiveParameter] array $headers): array
    {
        if (! preg_match('~\Ahttps://[A-Za-z0-9.-]+(?::[0-9]+)?(?:/[A-Za-z0-9._-]+)*/\{n\}\z~', $url)
            || ! filter_var(str_replace('{n}', '0', $url), FILTER_VALIDATE_URL)
            || preg_match('~/\.{1,2}/~', $url)) {
            throw new InvalidArgumentException('Expected an HTTPS path ending in /{n}.');
        }

        $reserved = ['host', 'connection', 'content-length', 'content-type', 'transfer-encoding', 'cookie', 'cookie2', 'proxy-authorization', 'upgrade', 'expect', 'trailer', 'te'];
        foreach ($headers as $name => $value) {
            if (! is_string($name) || ! preg_match('/\A[A-Za-z0-9-]+\z/', $name)
                || ! is_string($value) || ! preg_match('/\A[ -~]+\z/', $value)
                || in_array(strtolower($name), $reserved, true)) {
                throw new InvalidArgumentException('Invalid, duplicate or reserved upload header.');
            }
            $reserved[] = strtolower($name);
        }

        return ['url' => $url, 'headers' => (object) $headers];
    }

    private function snapshot(string $action, string $id, #[SensitiveParameter] array $options = []): RecordingUpdated
    {
        $data = $this->call($action, compact('id') + $options);
        if (($data['id'] ?? null) !== $id || ! in_array($data['state'] ?? null, ['recording', 'paused', 'stopped'], true)
            || ! is_string($data['reason'] ?? null) || ! is_numeric($data['level'] ?? null)
            || $data['level'] < 0 || $data['level'] > 1) {
            throw new RecorderException('INVALID_RESPONSE');
        }
        foreach (['elapsedMs', 'total', 'uploaded', 'failed', 'uploadStatus'] as $key) {
            if (! is_int($data[$key] ?? null) || $data[$key] < 0) {
                throw new RecorderException('INVALID_RESPONSE');
            }
        }
        if (($action === 'Stop' && $data['state'] !== 'stopped') || $data['failed'] > 1
            || ($data['needsCredentials'] ?? null) !== in_array($data['uploadStatus'], [401, 403], true)
            || ($data['uploadStatus'] !== 0 && $data['failed'] === 0)
            || $data['uploaded'] + $data['failed'] > $data['total']) {
            throw new RecorderException('INVALID_RESPONSE');
        }

        return new RecordingUpdated($id, $data['state'], $data['reason'], $data['elapsedMs'], (float) $data['level'],
            $data['total'], $data['uploaded'], $data['failed'], $data['needsCredentials'], $data['uploadStatus']);
    }

    private function call(string $action, #[SensitiveParameter] array $parameters): array
    {
        if (isset($parameters['id']) && ! preg_match('/\A[A-Za-z0-9_-]{1,128}\z/', $parameters['id'])) {
            throw new InvalidArgumentException('Invalid recording ID.');
        }
        $transport = $this->transport ?? (function_exists('nativephp_call') ? nativephp_call(...) : null);
        if (! $transport) {
            throw new RecorderException('UNAVAILABLE');
        }
        try {
            $raw = $transport('ChunkedRecorder.'.$action, json_encode((object) $parameters, JSON_THROW_ON_ERROR));
        } catch (Throwable) {
            // Transport exceptions can include the request, including its credentials.
            throw new RecorderException('BRIDGE_FAILED');
        }
        $data = is_string($raw) ? json_decode($raw, true) : null;
        if (($data['status'] ?? null) === 'error') {
            $known = ['PERMISSION_PENDING', 'PERMISSION_DENIED', 'INVALID_ARGUMENT', 'NOT_FOUND', 'INVALID_STATE', 'BUSY', 'STORAGE_ERROR', 'CAPTURE_ERROR'];
            throw new RecorderException(in_array($data['code'] ?? null, $known, true) ? $data['code'] : 'BRIDGE_FAILED');
        }
        if (! is_array($data) || (in_array($action, ['Cancel', 'Wipe'], true) && ($data['ok'] ?? null) !== true)) {
            throw new RecorderException('INVALID_RESPONSE');
        }

        return $data;
    }
}
