<?php

// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.

declare(strict_types=1);

require __DIR__ . '/../../vendor/autoload.php';

use DetoxifySh\Client;
use DetoxifySh\Exception\DetoxifyException;

$baseUrl = getenv('DETOXIFY_BASE_URL');
$detoxify = new Client(baseUrl: is_string($baseUrl) && $baseUrl !== '' ? $baseUrl : Client::DEFAULT_BASE_URL);
$text = getenv('DETOXIFY_TEXT');
$text = is_string($text) ? $text : 'hello';
$environment = getenv('DETOXIFY_EXAMPLE_ENVIRONMENT');

try {
    if (is_string($environment) && $environment !== '') {
        $id = $detoxify->submit($text, $environment)->id;
        $result = $detoxify->waitForResult($id);
        echo json_encode(
            $result->result !== null
                ? ['ok' => true, 'id' => $id, 'model' => $result->result->model, 'scores' => $result->result->scores->toArray()]
                : ['ok' => false, 'id' => $id, 'class' => 'DetoxifyException', 'code' => $result->error?->code, 'status' => null],
        ), "\n";
    } else {
        $result = $detoxify->analyze($text);
        echo json_encode(['ok' => true, 'model' => $result->model, 'scores' => $result->scores->toArray()]), "\n";
    }
} catch (DetoxifyException $e) {
    $class = substr($e::class, strrpos($e::class, '\\') + 1);
    echo json_encode(['ok' => false, 'class' => $class, 'code' => $e->errorCode, 'status' => $e->status]), "\n";
}
