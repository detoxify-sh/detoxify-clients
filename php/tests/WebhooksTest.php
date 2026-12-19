<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\Exception\DetoxifyException;
use DetoxifySh\WebhookEvent;
use DetoxifySh\Webhooks;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * conformance/webhooks.json is what every client must do with no request: a result's id, and
 * checking a delivery. This client is checked against every vector in it.
 */
final class WebhooksTest extends TestCase
{
    /** @return array<string, mixed> */
    private static function vectors(): array
    {
        return json_decode((string) file_get_contents(\CONFORMANCE . '/webhooks.json'), true, flags: JSON_THROW_ON_ERROR);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function resultIds(): iterable
    {
        foreach (self::vectors()['resultIds'] as $vector) {
            yield $vector['name'] => [$vector];
        }
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function signatures(): iterable
    {
        foreach (self::vectors()['signatures'] as $index => $vector) {
            yield "signature {$index}" => [$vector];
        }
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function verifications(): iterable
    {
        foreach (self::vectors()['verifications'] as $vector) {
            yield $vector['name'] => [$vector];
        }
    }

    /**
     * An event as the vectors list one: its result and its error only when it has them.
     *
     * @return array<string, mixed>
     */
    private static function eventOf(WebhookEvent $event): array
    {
        $listed = [
            'id' => $event->id,
            'type' => $event->type,
            'created' => $event->created,
            'environment' => $event->environment,
            'resultId' => $event->resultId,
        ];
        if ($event->result !== null) {
            $listed['result'] = ['model' => $event->result->model, 'scores' => $event->result->scores->toArray()];
        }
        if ($event->error !== null) {
            $listed['error'] = ['code' => $event->error->code, 'message' => $event->error->message];
        }

        return $listed;
    }

    /**
     * What `verifyWebhook()` is given for a vector, by name.
     *
     * @param array<string, mixed> $vector
     * @return array<string, mixed>
     */
    private static function arguments(array $vector): array
    {
        $arguments = [
            'secret' => $vector['secret'],
            'headers' => $vector['headers'],
            'body' => $vector['body'],
            'now' => $vector['now'],
        ];
        if (array_key_exists('toleranceSeconds', $vector)) {
            $arguments['tolerance'] = $vector['toleranceSeconds'];
        }

        return $arguments;
    }

    public function testCarriesTheSharedWhitespaceList(): void
    {
        $listed = (new \ReflectionClassConstant(Webhooks::class, 'WHITESPACE'))->getValue();

        self::assertSame(self::vectors()['whitespace'], $listed);
        self::assertCount(25, $listed);
    }

    /** @param array<string, mixed> $vector */
    #[DataProvider('resultIds')]
    public function testResultId(array $vector): void
    {
        self::assertSame($vector['id'], Webhooks::resultId($vector['text'], $vector['model']));
    }

    public function testResultIdRefusesTextThatIsNotUtf8(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        Webhooks::resultId("\xff\xfe");
    }

    /** @param array<string, mixed> $vector */
    #[DataProvider('signatures')]
    public function testAcceptsEachSignatureOfTheVectors(array $vector): void
    {
        // The signature is ours to make only inside verifyWebhook, so it is checked there.
        self::assertSame(
            $vector['signature'],
            'v1=' . hash_hmac('sha256', "{$vector['id']}.{$vector['timestamp']}.{$vector['body']}", $vector['secret']),
        );
        try {
            $outcome = Webhooks::verifyWebhook(
                $vector['secret'],
                [
                    'webhook-id' => $vector['id'],
                    'webhook-timestamp' => (string) $vector['timestamp'],
                    'webhook-signature' => $vector['signature'],
                ],
                $vector['body'],
                now: $vector['timestamp'],
            )->id;
        } catch (DetoxifyException $error) {
            $outcome = $error->getMessage();
        }

        // Genuine: whether it is also an event is the body's affair.
        self::assertMatchesRegularExpression('/^dlv_|is not an event/', $outcome);
    }

    /** @param array<string, mixed> $vector */
    #[DataProvider('signatures')]
    public function testRefusesEachSignatureOfTheVectorsOverAnotherBody(array $vector): void
    {
        try {
            Webhooks::verifyWebhook(
                $vector['secret'],
                [
                    'webhook-id' => $vector['id'],
                    'webhook-timestamp' => (string) $vector['timestamp'],
                    'webhook-signature' => $vector['signature'],
                ],
                $vector['body'] . ' ',
                now: $vector['timestamp'],
            );
            self::fail('A body that was not signed was accepted.');
        } catch (DetoxifyException $error) {
            self::assertSame('invalid_webhook', $error->errorCode);
            self::assertStringContainsString('signature does not match', $error->getMessage());
        }
    }

    /** @param array<string, mixed> $vector */
    #[DataProvider('verifications')]
    public function testVerifyWebhook(array $vector): void
    {
        $event = null;
        $error = null;
        try {
            $event = Webhooks::verifyWebhook(...self::arguments($vector));
        } catch (DetoxifyException $caught) {
            $error = $caught;
        }

        if ($vector['valid']) {
            self::assertNull($error, (string) $error?->getMessage());
            self::assertNotNull($event);
            self::assertEquals($vector['event'], self::eventOf($event));

            return;
        }

        self::assertNotNull($error);
        self::assertSame(DetoxifyException::class, $error::class);
        self::assertSame('invalid_webhook', $error->errorCode);
        self::assertNull($error->status);
        // Nothing an attacker could use, or a log should not hold.
        $expected = hash_hmac(
            'sha256',
            ($vector['headers']['webhook-id'] ?? '') . '.' . ($vector['headers']['webhook-timestamp'] ?? '') . '.' . $vector['body'],
            $vector['secret'],
        );
        foreach ([$vector['secret'], $expected] as $private) {
            self::assertStringNotContainsString($private, (string) $error);
            self::assertNotContains($private, ConformanceTest::stringArguments($error));
        }
    }

    public function testTakesHeadersAsListsOfValuesToo(): void
    {
        $vector = self::vectors()['verifications'][0];
        // As PSR-7's getHeaders() and Symfony's headers->all() hold them: a list for each name.
        $headers = [];
        foreach ($vector['headers'] as $name => $value) {
            $headers[ucwords($name, '-')] = [$value];
        }

        $event = Webhooks::verifyWebhook($vector['secret'], $headers, $vector['body'], now: $vector['now']);

        self::assertEquals($vector['event'], self::eventOf($event));
    }

    public function testSignsTheBodysBytesWhateverTheyAre(): void
    {
        // A PHP string is the bytes that arrived. These are not UTF-8, and are signed as they are:
        // the delivery is genuine, and then is not an event.
        $secret = 'whsec_test';
        $body = "{\"id\":\"\xff\xfe\"}";
        $signature = 'v1=' . hash_hmac('sha256', "dlv_1.1798804800.{$body}", $secret);

        try {
            Webhooks::verifyWebhook(
                $secret,
                ['webhook-id' => 'dlv_1', 'webhook-timestamp' => '1798804800', 'webhook-signature' => $signature],
                $body,
                now: 1798804800,
            );
            self::fail('A body that is not JSON was read as an event.');
        } catch (DetoxifyException $error) {
            self::assertSame('invalid_webhook', $error->errorCode);
            self::assertStringContainsString('is not an event', $error->getMessage());
        }
    }

    public function testUsesTheClockWhenNotToldTheTimeSoAnOldDeliveryIsRefused(): void
    {
        $vector = self::vectors()['verifications'][0];

        try {
            Webhooks::verifyWebhook($vector['secret'], $vector['headers'], $vector['body']);
            self::fail('A delivery from long ago was accepted.');
        } catch (DetoxifyException $error) {
            self::assertSame('invalid_webhook', $error->errorCode);
            self::assertStringContainsString('timestamp is too far from now', $error->getMessage());
        }
    }

    public function testADeliveryFromThisMomentIsAcceptedByTheClock(): void
    {
        $vector = self::vectors()['verifications'][0];
        $timestamp = (string) time();
        $id = $vector['headers']['webhook-id'];
        $signature = 'v1=' . hash_hmac('sha256', "{$id}.{$timestamp}.{$vector['body']}", $vector['secret']);

        $event = Webhooks::verifyWebhook(
            $vector['secret'],
            ['webhook-id' => $id, 'webhook-timestamp' => $timestamp, 'webhook-signature' => $signature],
            $vector['body'],
        );

        self::assertEquals($vector['event'], self::eventOf($event));
    }

    public function testRefusesATimestampFollowedByALineFeed(): void
    {
        $vector = self::vectors()['verifications'][0];
        $headers = $vector['headers'];
        $headers['webhook-timestamp'] .= "\n";

        try {
            Webhooks::verifyWebhook($vector['secret'], $headers, $vector['body'], now: $vector['now']);
            self::fail('A timestamp that is not only digits was accepted.');
        } catch (DetoxifyException $error) {
            self::assertStringContainsString('timestamp is not a whole number', $error->getMessage());
        }
    }

    public function testRefusesToCheckAnythingWithoutASecret(): void
    {
        $vector = self::vectors()['verifications'][0];

        try {
            Webhooks::verifyWebhook('', $vector['headers'], $vector['body'], now: $vector['now']);
            self::fail('No secret was accepted.');
        } catch (DetoxifyException $error) {
            self::assertSame('invalid_configuration', $error->errorCode);
            self::assertNull($error->status);
        }
    }
}
