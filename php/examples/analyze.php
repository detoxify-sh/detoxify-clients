<?php

// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.

declare(strict_types=1);

require __DIR__ . '/../../vendor/autoload.php';

use DetoxifySh\Client;
use DetoxifySh\Exception\DetoxifyException;

$baseUrl = getenv('DETOXIFY_BASE_URL');
$detoxify = new Client(baseUrl: is_string($baseUrl) && $baseUrl !== '' ? $baseUrl : Client::DEFAULT_BASE_URL);
$text = getenv('DETOXIFY_TEXT');

try {
    $result = $detoxify->analyze(is_string($text) ? $text : 'hello');
    echo json_encode(['ok' => true, 'model' => $result->model, 'scores' => $result->scores->toArray()]), "\n";
} catch (DetoxifyException $e) {
    $class = substr($e::class, strrpos($e::class, '\\') + 1);
    echo json_encode(['ok' => false, 'class' => $class, 'code' => $e->errorCode, 'status' => $e->status]), "\n";
}
