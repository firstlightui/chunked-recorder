<?php

namespace FirstlightUI\ChunkedRecorder\Commands;

use Native\Mobile\Plugins\Commands\NativePluginHookCommand;

final class ProtectHeaders extends NativePluginHookCommand
{
    protected $signature = 'nativephp:chunked-recorder:protect-headers';

    protected $description = 'Suppress recorder arguments in native debug bridge logs';

    public function handle(): int
    {
        // The shell logs arguments before the plugin gets control, including Authorization.
        [$file, $needle, $replacement] = $this->isIos() ? [
            '/NativePHP/Bridge/BridgeRouter.swift',
            'with parameters: \(parameters)',
            'with parameters: \(functionName.hasPrefix("ChunkedRecorder.") ? "[redacted]" : String(describing: parameters))',
        ] : [
            '/app/src/main/cpp/bridge_jni.cpp',
            'Parameters JSON: %s", parametersJSON);',
            'Parameters JSON: %s", functionName && strncmp(functionName, "ChunkedRecorder.", 16) == 0 ? "[redacted]" : parametersJSON);',
        ];

        $path = $this->buildPath().$file;
        $source = file_get_contents($path);
        if (str_contains($source, $replacement)) {
            return self::SUCCESS;
        }

        $updated = str_replace($needle, $replacement, $source, $count);
        if ($count !== 1 || file_put_contents($path, $updated) !== strlen($updated)) {
            $this->error('Check the generated bridge for header logging before building.');

            return self::FAILURE;
        }

        return self::SUCCESS;
    }
}
