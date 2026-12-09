# Backlog

## Self-healing music imports (from the master plan, §11)
Replace the old Lidarr maintenance and search-sniper cron jobs with the platform's
continuous reconciliation: detect failed or stuck imports in cellarr/Lidarr (queue
items with import errors, unmatched files, repeated download failures), classify the
cause, apply a known fix (re-match, re-search, alternate source, permissions), and
escalate only when no fix is known. Not built yet; depends on the operations
controller described in the master plan.
