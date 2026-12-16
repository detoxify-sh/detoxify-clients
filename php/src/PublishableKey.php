<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * A publishable key, as `Client::createPublishableKey()` returns it: a short-lived key a browser
 * or device may hold, where your API key must never be.
 */
final class PublishableKey
{
    /**
     * @param list<string>|null $allowedOrigins
     */
    public function __construct(
        /** The key's id, which its usage is listed under. Not a credential. */
        public readonly string $id,
        /** The key itself (`dtxp_…`): what you send to the browser or device. */
        #[\SensitiveParameter]
        public readonly string $key,
        /** When it stops working, ISO 8601, as the API gave it. */
        public readonly string $expiresAt,
        /** The origins it may be used from, or null for any. */
        public readonly ?array $allowedOrigins = null,
        /** The thumbprint of the device key it is locked to, or null for none. */
        public readonly ?string $deviceKey = null,
        /** The most units it may use in its life, or null for no cap of its own. */
        public readonly ?int $maxUnits = null,
        /** Your own name for whoever it is for, or null. */
        public readonly ?string $label = null,
    ) {
    }
}
