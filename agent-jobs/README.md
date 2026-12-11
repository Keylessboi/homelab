# Agent jobs

Each `*.md` here (other than this file) is a prompt for the on-server agent, run once by
`homelab-agent-jobs` (modules/base/agent-jobs.nix) in name order. Usage limits do not fail a
job: it is retried after the reset. State lives in /var/lib/homelab-agent-jobs on the server
(`done/`, `failed/`, `logs/`). To rerun a job, delete its `done/` marker. No secrets or private
content in job files: this repo is public.
