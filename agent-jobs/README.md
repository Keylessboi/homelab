# Agent jobs

Each `*.md` here (other than this file) is a prompt for the on-server agent, run once by
`homelab-agent-jobs` (modules/base/agent-jobs.nix) in name order. Usage limits do not fail a
job: it is retried after the reset. State lives in /var/lib/homelab-agent-jobs on the server
(`done/`, `failed/`, `logs/`). To rerun a job, delete its `done/` marker. No secrets or private
content in job files: this repo is public.

A job that needs the owner to decide something writes the options up as a private claude.ai Artifact and
registers it with `homelab-agent-decision ask --job <name> --url <link> --title "<question>"` (see
"Decisions for the owner" in AGENTS.md); the dashboard shows it under Queues and jobs with an "Open
decision" link and files an issue. Job prompts should tell the agent to read AGENTS.md first.
