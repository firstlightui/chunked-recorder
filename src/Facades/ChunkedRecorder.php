<?php

namespace FirstlightUI\ChunkedRecorder\Facades;

use FirstlightUI\ChunkedRecorder\ChunkedRecorder as Recorder;
use FirstlightUI\ChunkedRecorder\Events\RecordingUpdated;
use FirstlightUI\ChunkedRecorder\Testing\FakeBridge;
use Illuminate\Support\Facades\Facade;
use SensitiveParameter;

/** @mixin Recorder */
final class ChunkedRecorder extends Facade
{
    protected static function getFacadeAccessor(): string
    {
        return Recorder::class;
    }

    // Facade::__callStatic would put the unredacted argument array into exception traces.
    public static function start(string $id, string $url, #[SensitiveParameter] array $headers = [], int $timesliceMs = 5000): RecordingUpdated
    {
        return static::getFacadeRoot()->start($id, $url, $headers, $timesliceMs);
    }

    public static function retry(string $id, string $url, #[SensitiveParameter] array $headers = []): RecordingUpdated
    {
        return static::getFacadeRoot()->retry($id, $url, $headers);
    }

    public static function fake(): FakeBridge
    {
        $fake = new FakeBridge;
        static::swap(new Recorder($fake(...)));

        return $fake;
    }
}
