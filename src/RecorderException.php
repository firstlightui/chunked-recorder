<?php

namespace FirstlightUI\ChunkedRecorder;

use RuntimeException;

final class RecorderException extends RuntimeException
{
    public function __construct(public readonly string $reason)
    {
        parent::__construct("Recorder operation failed: {$reason}");
    }
}
