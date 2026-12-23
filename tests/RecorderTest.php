<?php

use FirstlightUI\ChunkedRecorder\ChunkedRecorder;
use FirstlightUI\ChunkedRecorder\Events\RecordingUpdated;
use FirstlightUI\ChunkedRecorder\Facades\ChunkedRecorder as Recorder;
use FirstlightUI\ChunkedRecorder\RecorderException;
use Illuminate\Foundation\Http\Middleware\ConvertEmptyStringsToNull;
use Illuminate\Http\Request;

const ENDPOINT = 'https://uploads.example.test/v1/r7/segments/s9/chunks/{n}';

it('preserves native event reasons through Laravel request normalization', function ($state, $reason) {
    $payload = new RecordingUpdated('s9', $state, $reason, 10250, 0, 3, 1, 0);
    $request = Request::create('/', 'POST', server: ['CONTENT_TYPE' => 'application/json'],
        content: json_encode(['payload' => $payload], JSON_THROW_ON_ERROR));
    $event = (new ConvertEmptyStringsToNull)->handle($request,
        fn (Request $request) => new RecordingUpdated(...$request->input('payload')));

    expect($event->reason)->toBe($reason)->and($event->total)->toBe(3);
})->with([['recording', ''], ['stopped', ''], ['paused', 'route_changed']]);

it('sends the template and replacement headers without returning credentials', function () {
    $calls = [];
    $recorder = new ChunkedRecorder(function ($name, $json) use (&$calls) {
        $calls[] = [$name, json_decode($json, true)];

        return json_encode(new RecordingUpdated('s9', 'recording', '', 120, .4, 0, 0, 0));
    });

    $start = $recorder->start('s9', ENDPOINT, ['Authorization' => 'Bearer synthetic']);
    $recorder->retry('s9', ENDPOINT, ['Authorization' => 'Bearer replacement']);

    expect($calls)->toBe([
        ['ChunkedRecorder.Start', ['id' => 's9', 'url' => ENDPOINT, 'headers' => ['Authorization' => 'Bearer synthetic'], 'timesliceMs' => 5000]],
        ['ChunkedRecorder.Retry', ['id' => 's9', 'url' => ENDPOINT, 'headers' => ['Authorization' => 'Bearer replacement']]],
    ])->and(json_encode($start))->not->toContain('Bearer');
});

it('keeps capture and upload completion distinct across interruptions', function () {
    $fake = Recorder::fake();
    $fake->respond(new RecordingUpdated('a', 'recording', '', 0, 0, 0, 0, 0));
    $fake->respond(new RecordingUpdated('a', 'paused', 'route_changed', 1270, 0, 1, 1, 0));
    $fake->respond(new RecordingUpdated('a', 'recording', '', 1270, .3, 1, 1, 0));
    $fake->respond(new RecordingUpdated('a', 'paused', 'user', 1400, 0, 2, 1, 0));
    $fake->respond(new RecordingUpdated('a', 'stopped', '', 1400, 0, 2, 1, 1, needsCredentials: true, uploadStatus: 401));
    $fake->respond(new RecordingUpdated('a', 'stopped', '', 1400, 0, 2, 2, 0));

    Recorder::start('a', ENDPOINT, ['Authorization' => 'Bearer synthetic'], 1000);
    $paused = Recorder::status('a');
    expect($paused->reason)->toBe('route_changed')->and($paused->ready())->toBeFalse();
    expect(Recorder::resume('a')->level)->toBe(.3);
    expect(Recorder::pause('a')->elapsedMs)->toBe(1400);
    $stopped = Recorder::stop('a');
    expect($stopped->ready())->toBeFalse()->and($stopped->needsCredentials)->toBeTrue();
    expect(Recorder::status('a')->ready())->toBeTrue();
    Recorder::cancel('a');
    Recorder::wipe();

    expect(array_column($fake->calls, 'method'))->toBe(array_map(fn ($name) => 'ChunkedRecorder.'.$name,
        ['Start', 'Status', 'Resume', 'Pause', 'Stop', 'Status', 'Cancel', 'Wipe']))
        ->and($fake->calls[0]['timesliceMs'])->toBe(1000)
        ->and(json_encode($fake->calls))->not->toContain('synthetic');
});

it('reports final counts by ID without waiting or adding retries', function () {
    $fake = Recorder::fake();
    $fake->respond(new RecordingUpdated('s9', 'paused', 'user', 5000, 0, 1, 0, 0));
    expect(fn () => Recorder::stop('s9'))->toThrow(RecorderException::class, 'INVALID_RESPONSE');
    $fake->respond(new RecordingUpdated('s9', 'stopped', '', 10250, 0, 3, 1, 0));
    $counts = Recorder::stop('s9')->finalCounts();
    $fake->respond(new RecordingUpdated('s10', 'stopped', '', 0, 0, 0, 0, 0));
    $counts += Recorder::stop('s10')->finalCounts();
    $counts += Recorder::stop('s9')->finalCounts();
    expect($counts)->toBe(['s9' => 3, 's10' => 0]);
    expect(Recorder::status('s9')->ready())->toBeFalse();
    Recorder::wipe();
    expect(fn () => Recorder::status('s9'))->toThrow(RecorderException::class);
});

it('returns the blocked status without refreshing or counting rejected bytes', function (int $status) {
    $fake = Recorder::fake();
    $auth = in_array($status, [401, 403], true);
    $fake->respond(new RecordingUpdated('s9', 'stopped', '', 12000, 0, 3, 1, 1, $auth, $status));
    $snapshot = Recorder::stop('s9');
    expect($snapshot->finalCounts())->toBe(['s9' => 3])->and($snapshot->uploaded)->toBe(1)
        ->and($snapshot->needsCredentials)->toBe($auth)->and($snapshot->uploadStatus)->toBe($status)
        ->and($fake->calls)->toHaveCount(1);
})->with([401, 403, 404, 409, 413, 422]);

it('refuses unsafe inputs before invoking the bridge', function ($id, $url, $headers, $ms) {
    $fake = Recorder::fake();
    expect(fn () => Recorder::start($id, $url, $headers, $ms))->toThrow(InvalidArgumentException::class);
    expect($fake->calls)->toBe([]);
})->with([
    ['../segment', ENDPOINT, [], 5000], ['s', ENDPOINT, [], 999], ['s', ENDPOINT, [], 60001],
    ['s', 'http://example.test/{n}', [], 1000], ['s', ENDPOINT.'?token=x', [], 1000],
    ['s', 'https://user:pass@example.test/{n}', [], 1000], ['s', 'https://example.test/0', [], 1000],
    ['s', ENDPOINT, ['Authorization' => "x\r\nBad: y"], 5000], ['s', ENDPOINT, ['HOST' => 'target'], 5000],
    ['s', ENDPOINT, ['Foo' => '1', 'foo' => '2'], 5000],
]);

it('does not acknowledge a failed logout wipe or expose native messages', function ($raw, $reason) {
    $recorder = new ChunkedRecorder(fn () => $raw);
    expect(fn () => $recorder->wipe())->toThrow(function (RecorderException $e) use ($reason) {
        expect($e->reason)->toBe($reason)->and($e->getMessage())->not->toContain('synthetic');
    });
})->with([
    [null, 'INVALID_RESPONSE'], ['{"ok":false}', 'INVALID_RESPONSE'],
    ['{"status":"error","code":"STORAGE_ERROR","message":"synthetic"}', 'STORAGE_ERROR'],
    ['{"status":"error","code":"synthetic"}', 'BRIDGE_FAILED'],
]);

it('rejects snapshots for other recordings', function () {
    $fake = Recorder::fake();
    $fake->respond(new RecordingUpdated('b', 'stopped', '', 730, 0, 1, 1, 0));
    expect(fn () => Recorder::status('a'))->toThrow(RecorderException::class, 'INVALID_RESPONSE');
});

it('redacts credentials even when PHP records facade arguments', function ($method) {
    Recorder::fake()->fail('PERMISSION_PENDING');
    $original = ini_set('zend.exception_ignore_args', '0');
    try {
        Recorder::$method('a', ENDPOINT, ['Authorization' => 'synthetic-trace-marker']);
        $this->fail('Permission error was swallowed.');
    } catch (RecorderException $e) {
        expect($e->reason)->toBe('PERMISSION_PENDING');
        foreach ($e->getTrace() as $frame) {
            if (($frame['class'] ?? null) === Recorder::class) {
                expect($frame['args'][2])->toBeInstanceOf(SensitiveParameterValue::class);

                return;
            }
        }
        $this->fail('No facade frame in the exception trace.');
    } finally {
        ini_set('zend.exception_ignore_args', $original);
    }
})->with(['start', 'retry']);
