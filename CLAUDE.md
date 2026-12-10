# CLAUDE.md

The instructions for the agent on this server are backend-neutral and live in `AGENTS.md` (so any agent CLI
reads the same rules, `docs/agent.md`). Claude Code loads them here:

@AGENTS.md

Claude-specific: remote access from claude.ai/code and the Claude mobile app is the `claude-remote-control`
service (`modules/base/claude-remote.nix`). Edit `AGENTS.md`, not this file.
