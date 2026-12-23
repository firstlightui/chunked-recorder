<?php

namespace FirstlightUI\ChunkedRecorder;

use FirstlightUI\ChunkedRecorder\Commands\ProtectHeaders;
use Illuminate\Support\ServiceProvider;

final class ChunkedRecorderServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        $this->app->singleton(ChunkedRecorder::class, fn () => new ChunkedRecorder);
    }

    public function boot(): void
    {
        if ($this->app->runningInConsole()) {
            $this->commands([ProtectHeaders::class]);
        }
    }
}
