<?php

namespace FirstlightUI\ChunkedRecorder\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

final class RecordingUpdated implements DispatchableFromNative
{
    use Dispatchable;

    public readonly string $reason;

    public function __construct(
        public readonly string $id,
        public readonly string $state,
        ?string $reason,
        public readonly int $elapsedMs,
        public readonly float $level,
        public readonly int $total,
        public readonly int $uploaded,
        public readonly int $failed,
        public readonly bool $needsCredentials = false,
        public readonly int $uploadStatus = 0,
    ) {
        // Laravel converts empty strings to null on the native event route.
        $this->reason = $reason ?? '';
    }

    /** @return array<string|int, int> */
    public function finalCounts(): array
    {
        if ($this->state !== 'stopped') {
            throw new \LogicException('Stop capture before reading final counts.');
        }

        return [$this->id => $this->total];
    }

    public function ready(): bool
    {
        return $this->state === 'stopped' && $this->total > 0 && $this->uploaded === $this->total && $this->failed === 0;
    }
}
