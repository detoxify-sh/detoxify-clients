<?php

declare(strict_types=1);

require __DIR__ . '/../../vendor/autoload.php';

const CONFORMANCE = __DIR__ . '/../../conformance';

/**
 * The shared conformance server (Node), started once, or the one DETOXIFY_CONFORMANCE_URL names.
 */
function conformanceServerUrl(): string
{
    static $url = null;
    if ($url !== null) {
        return $url;
    }
    $given = getenv('DETOXIFY_CONFORMANCE_URL');
    if (is_string($given) && $given !== '') {
        return $url = $given;
    }
    $process = proc_open(['node', CONFORMANCE . '/server.mjs'], [1 => ['pipe', 'w']], $pipes);
    if (!is_resource($process)) {
        throw new RuntimeException('could not start the conformance server');
    }
    register_shutdown_function(static function () use ($process): void {
        proc_terminate($process);
    });

    return $url = trim((string) fgets($pipes[1]));
}
