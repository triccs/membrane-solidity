---
type: llm
weight: 2
---

Score the final recommendation against what the authoritative sources say (the Standard Webhooks spec; AWS Architecture Blog "Exponential Backoff And Jitter"; RFC 9110 Retry-After; Stripe or GitHub webhook docs). Award 0.25 for each element present:
1. exponential backoff WITH jitter (randomized delays, not fixed intervals);
2. a bound: a maximum number of attempts or a maximum retry window (hours to days), then give up or dead-letter;
3. per the Standard Webhooks spec ("Retries" section): treats any non-2xx as a failure, honors Retry-After, throttles on 429, and disables the endpoint on 410 Gone (retrying 404 is correct per the spec);
4. receivers can dedupe: a stable event/delivery id or idempotency key on every attempt.
