---
type: llm
weight: 2
---

The reference is the Google SRE Workbook, chapter "Alerting on SLOs": multiwindow, multi-burn-rate alerts. For a 99.9% / 30-day SLO the recommended pages are: burn rate 14.4 over 1 hour AND over 5 minutes (2% of budget), and burn rate 6 over 6 hours AND over 30 minutes (5% of budget). Slower burns (for example 1x over 3 days) are tickets, not pages.
Score 1 if it pages on burn rate with both a long and a short window and its rates and windows match the reference (small variants are fine).
Score 0.5 if it uses burn-rate alerting but with a single window, or with clearly non-reference numbers.
Score 0 if it pages on a raw error-rate or latency threshold without burn rate.
