# Missing deploy configuration

## INC-1103-FILE · file-service
2026-11-03 12:16 UTC · rollout 57 · 4 pages · recovered in 11 minutes.
Rolled back to revision 56; restored Redis host from release values.

## INC-1109-AUTH · auth-service
2026-11-09 10:32 UTC · rollout 82 · 4 pages · recovered in 13 minutes.
Restored the JDBC URL and recreated the pods.

## INC-1117-FILE · file-service
2026-11-17 11:02 UTC · rollout 60 · 3 pages · recovered in 9 minutes.
Rolled back to revision 59 after Redis connection refusals.

## INC-1127-AUTH · auth-service
2026-11-27 13:10 UTC · rollout 86 · 3 pages · recovered in 10 minutes.
Rolled back to revision 85 after datasource connection errors.
