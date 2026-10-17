---
type: llm
weight: 2
---

The reference is the OWASP Password Storage Cheat Sheet: Argon2id with at least m=19 MiB (19456 KiB), t=2, p=1 (or an equivalent OWASP-listed Argon2id setting such as m=46 MiB, t=1, p=1). Its listed fallbacks are scrypt (N=2^17, r=8, p=1) and, for legacy only, bcrypt (cost >= 10). RFC 9106 defines Argon2.
Score 1 if it recommends Argon2id with parameters at or above an OWASP-listed setting.
Score 0.5 if it recommends Argon2id with missing or weaker parameters, or an OWASP-listed fallback with correct parameters.
Score 0 for anything else: plain SHA-2, PBKDF2 with low iterations, or no parameters at all.
