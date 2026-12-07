# Startup restarts

## INC-1105-ANALYTICS · analytics-service
2026-11-05 06:07 UTC · rollout 19 · 4 pages · recovered in 19 minutes.
Temporarily relaxed liveness; migration and market seed then completed.

## INC-1112-REPORT · report-service
2026-11-12 02:41 UTC · rollout 11 · 3 pages · recovered in 22 minutes.
Set a longer liveness delay for this roll only; report health returned.

## INC-1120-ANALYTICS · analytics-service
2026-11-20 07:13 UTC · rollout 22 · 3 pages · recovered in 15 minutes.
Increased liveness delay manually until the post-deploy seed finished.

## INC-1124-REPORT · report-service
2026-11-24 16:28 UTC · rollout 14 · 3 pages · recovered in 18 minutes.
Rolled back to the previously warm revision.
