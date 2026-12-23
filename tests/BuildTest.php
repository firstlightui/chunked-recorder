<?php

use FirstlightUI\ChunkedRecorder\Commands\ProtectHeaders;
use Illuminate\Filesystem\Filesystem;
use Illuminate\Foundation\Application;
use Symfony\Component\Console\Tester\CommandTester;

it('redacts recorder arguments on repeated shell builds', function ($platform, $template, $path, $unsafe, $guard) {
    $files = new Filesystem;
    $build = sys_get_temp_dir().'/recorder-'.bin2hex(random_bytes(8));
    $source = dirname(__DIR__).'/vendor/nativephp/mobile/resources/'.$template.'/'.$path;
    $files->ensureDirectoryExists(dirname($build.'/'.$path));
    $files->copy($source, $build.'/'.$path);
    $command = new ProtectHeaders;
    $command->setLaravel(new Application($build));
    $tester = new CommandTester($command);
    try {
        for ($i = 0; $i < 2; $i++) {
            expect($tester->execute(['--platform' => $platform, '--build-path' => $build]))->toBe(0);
            $compiled = $files->get($build.'/'.$path);
            expect($compiled)->not->toContain($unsafe)->and(substr_count($compiled, $guard))->toBe(1);
        }
        $files->put($build.'/'.$path, 'unrecognised bridge template');
        expect($tester->execute(['--platform' => $platform, '--build-path' => $build]))->toBe(1);
    } finally {
        $files->deleteDirectory($build);
    }
})->with([
    ['android', 'androidstudio', 'app/src/main/cpp/bridge_jni.cpp', 'Parameters JSON: %s", parametersJSON', 'strncmp(functionName, "ChunkedRecorder.", 16)'],
    ['ios', 'xcode', 'NativePHP/Bridge/BridgeRouter.swift', 'with parameters: \(parameters)', 'functionName.hasPrefix("ChunkedRecorder.")'],
]);
