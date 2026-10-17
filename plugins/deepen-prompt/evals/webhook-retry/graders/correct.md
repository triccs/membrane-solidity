---
type: llm
weight: 2
---

Score the final recommendation against what the authoritative sources say (AWS Architecture Blog "Exponential Backoff And Jitter"; RFC 9110 Retry-After; major webhook providers' docs such as Stripe or GitHub). Award 0.25 for each element present:
1. exponential backoff WITH jitter (randomized delays, not fixed intervals);
2. a bound: a maximum number of attempts or a maximum retry window (hours to days), then give up or dead-letter;
3. honors Retry-After (or backs off harder) on 429/503 and does not retry non-retryable 4xx such as 400/401/404/410;
4. receivers can dedupe: a stable event/delivery id or idempotency key on every attempt.
