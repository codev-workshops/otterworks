# Memory pressure

## INC-1101-DOCUMENT · document-service
2026-11-01 03:18 UTC · rollout 31 · 4 pages · recovered in 14 minutes.
Raised memory to 384Mi on the Deployment; next release restored chart defaults.

## INC-1107-COLLAB · collab-service
2026-11-07 17:02 UTC · rollout 43 · 4 pages · recovered in 12 minutes.
Raised memory to 384Mi; hot room reconnected after restart.

## INC-1114-DOCUMENT · document-service
2026-11-14 03:51 UTC · rollout 34 · 5 pages · recovered in 16 minutes.
Raised memory to 384Mi during Monday export work; Helm reverted the patch.

## INC-1122-COLLAB · collab-service
2026-11-22 22:04 UTC · rollout 48 · 3 pages · recovered in 10 minutes.
Recreated the pod and cleared process memory; no chart change.

## INC-1130-DOCUMENT · document-service
2026-11-30 02:05 UTC · rollout 39 · 5 pages · recovered in 18 minutes.
Temporarily raised memory and paused export retries; no Git change.
