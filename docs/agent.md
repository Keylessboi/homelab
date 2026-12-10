# The on-server agent is replaceable

Jobs that need an AI agent (today: the log watcher's auto-fix, `docs/log-watcher.md`) never call `claude`
themselves. They call one wrapper, installed by `modules/base/agent.nix`:

```
homelab-agent-run --prompt-file F --cwd D [--no-push] [--max-minutes N] [--model M]
```
It runs the configured backend headless, one-shot, in directory D, with the prompt from F, a hard time limit
(`timeout`, N minutes, default 20) and, with `--no-push`, a test run that must not push (Claude: `git push` is
denied as a tool; custom: the variable `AGENT_NO_PUSH=1` is set and the job's prompt says so). stdout/stderr is the
agent's own output (the job logs it to the journal). Exit status is the agent's (124/137: time limit).

## Backends (`homelab.agent`)
```nix
homelab.agent.backend = "claude";   # default
homelab.agent.claude = { model = "opus"; maxBudgetUsd = "5"; };   # was homelab.logWatcher.autofix.{model,maxBudgetUsd}
```
`claude`: `claude -p --permission-mode auto --permission-prompts none --output-format stream-json --verbose --model M
--max-budget-usd B` (the prompt on stdin), the behaviour before the wrapper existed.

`custom`: any other headless CLI.
```nix
homelab.agent = {
  backend = "custom";
  custom = {
    command = "/home/travis/bin/my-agent";                       # path of the executable
    args = [ "run" "--workdir" "{cwd}" "--prompt-file" "{prompt_file}" "--max-minutes" "{max_minutes}" ];
    promptVia = "file";                                          # "stdin" (default) | "file" | "arg"
    environment = { MY_AGENT_MODE = "headless"; };               # non-secret env
    apiKeySecret = "agent/API_KEY";                              # sops secret added by the owner (sops secrets/secrets.yaml)
    apiKeyEnvVar = "MY_AGENT_API_KEY";                           # the env var the tool reads
  };
};
```
- Placeholders in `args`: `{prompt_file}`, `{prompt}` (the text), `{cwd}`, `{max_minutes}`, `{model}`, `{no_push}`. The same
  values are exported as `AGENT_PROMPT_FILE`, `AGENT_CWD`, `AGENT_MAX_MINUTES`, `AGENT_MODEL`, `AGENT_NO_PUSH`.
- `promptVia`: `stdin` feeds the prompt file to the command's stdin; otherwise stdin is empty and the prompt arrives
  through `{prompt_file}` or `{prompt}`.
- The API key: this module declares nothing in `secrets.yaml`. Add the key yourself (`sops secrets/secrets.yaml`,
  group/key matching `apiKeySecret`) and declare it as a sops secret in a module (`sops.secrets."agent/API_KEY" = { };`);
  only then does the module render `homelab-agent.env` (`<apiKeyEnvVar>=<value>`, owner `homelab.agent.user`, 0400),
  which the wrapper sources before starting the command. Without the declaration the env file is skipped.
- `homelab.agent.user` (default: the GitOps user, `travis`) runs the agent jobs and owns the env file: it needs sudo,
  the clone and the deploy key.
- A custom agent must follow the same rules as Claude: it is started with the prompt of the job, which tells it to read
  `AGENTS.md` first. Output: plain text is fine (the auto-fix logs each line); Claude's stream-json is summarized.

## Plugging in deepseek-godmode (example, not enabled)
If that tool offers a one-shot headless mode taking a prompt file and a working directory, then
`command` = its executable, `args` = its headless flags with `{prompt_file}` and `{cwd}` where it expects them,
`apiKeySecret` = its key, and `backend = "custom"`. Check with
`homelab-agent-run --backend custom --prompt-file p.md --cwd /tmp/x --no-push` before switching the default.
The interface has no Claude specifics, so nothing else changes: the log watcher keeps queuing, the auto-fix keeps its
guards (one run at a time, daily cap, 2 failures per issue, timeout, worktree, notes on the dashboard issue).

## Instructions: AGENTS.md
The rules for the on-server agent live in `AGENTS.md` (any agent reads it). `CLAUDE.md` only imports it
(`@AGENTS.md`), so Claude Code keeps working unchanged. Edit `AGENTS.md`.

## Remote Control
`claude-remote-control` (`modules/base/claude-remote.nix`, claude.ai/code and the Claude mobile app) is Claude-specific
and independent of `homelab.agent.backend`. With a custom backend the remote path is whatever that tool offers, or SSH
(`ssh travis@<host>`, then work in `/etc/nixos/homelab`).
