<?php

namespace FirstlightUI\ChunkedRecorder\Testing;

use FirstlightUI\ChunkedRecorder\Events\RecordingUpdated;
use SensitiveParameter;

final class FakeBridge
{
    /** @var list<array{method:string, id:?string, timesliceMs:?int, headerNames:list<string>}> */
    public array $calls = [];

    private array $responses = [];

    private array $stopped = [];

    public function respond(RecordingUpdated $snapshot): void
    {
        $this->responses[] = (array) $snapshot;
    }

    public function fail(string $code): void
    {
        $this->responses[] = ['status' => 'error', 'code' => $code];
    }

    public function __invoke(string $method, #[SensitiveParameter] string $json): string
    {
        $params = json_decode($json, true, flags: JSON_THROW_ON_ERROR);
        $this->calls[] = [
            'method' => $method,
            'id' => $params['id'] ?? null,
            'timesliceMs' => $params['timesliceMs'] ?? null,
            'headerNames' => array_keys($params['headers'] ?? []),
        ];

        $reply = array_shift($this->responses);
        $id = $params['id'] ?? '';
        if ($reply === null && in_array($method, ['ChunkedRecorder.Stop', 'ChunkedRecorder.Status'], true)) {
            $reply = $this->stopped[$id] ?? null;
        }
        if (($reply['state'] ?? null) === 'stopped' && $reply['id'] === $id) {
            $this->stopped[$id] = $reply;
        }
        if ($reply === null && $method === 'ChunkedRecorder.Cancel') {
            unset($this->stopped[$id]);
        }
        if ($reply === null && $method === 'ChunkedRecorder.Wipe') {
            $this->stopped = [];
        }
        if ($reply === null && in_array($method, ['ChunkedRecorder.Wipe', 'ChunkedRecorder.Cancel'], true)) {
            $reply = ['ok' => true];
        }

        return json_encode($reply, JSON_THROW_ON_ERROR);
    }
}
