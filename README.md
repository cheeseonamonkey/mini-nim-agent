# mini-nim-agent

A minimal Nim port inspired by [mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent): a small software engineering agent without a large runtime framework. The agent is one source file; [ngum](https://github.com/cheeseonamonkey/nim-ngum) provides its model-selection menu.

Unlike a fresh process per command, mini-nim-agent keeps a persistent Bash shell attached to a PTY. Commands and output travel over the PTY's file descriptor, so shell state survives between calls. You can also take over the terminal interactively.

**Early software:** terminal takeover is polled between model requests, not during a running command. Timeout handling has limitations; do not rely on this for isolation or unattended production use.

## Install

Requires Nim 2.2.10 or newer, Nimble, `/bin/bash`, and a POSIX system with `forkpty`. From a checkout:

```sh
nimble build
```

Run the renamed binary with `./mini-nim-agent` or `nimble run mini-nim-agent`.
The explicit name is needed with Nimble versions that default `nimble run` to
the package name (`mini_nim_agent`) rather than the renamed executable.

## Usage

```sh
export OPENROUTER_API_KEY=your_key
./mini-nim-agent --model provider/model -t 'Your task'
```

Run `./mini-nim-agent` without arguments to choose a provider, enter a task, and select a model. At the task prompt, `/key` accepts a key for this run without echoing or saving it; `/help` lists setup commands. Keys can also be set before launching, for example with `export OPENROUTER_API_KEY=...` or `export KILO_API_KEY=...`. If multiple provider keys are present, choose a provider interactively.

Supported provider keys: `OPENROUTER_API_KEY`, `KILO_API_KEY`, `OPENCODE_ZEN_API_KEY`, `OPENCODE_GO_API_KEY`, `OPENCODE_API_KEY`, and `OPENAI_API_KEY`. A custom base URL only picks up a provider key when it matches that provider. `--api-key` overrides provider keys.

If neither `--model` nor `MINI_NIM_AGENT_MODEL` is set, an interactive terminal fetches the provider's `/models` list and opens an ngum chooser. You can enter an ID manually if discovery is unavailable. Non-interactive use requires a model and task; for CI, supply these explicitly, store provider keys as CI secrets, set a step limit, and run in a disposable isolated environment. This is early software, not a security sandbox.

Use `--help` for all options. During an interactive run, press `t` between requests to take over the shell; press Ctrl-] to return to the agent. `--attach` opens a shell without starting the agent.

**Security:** the model can execute shell commands with your user permissions, read local files and access the network. Use a disposable, isolated environment for untrusted tasks. Trajectory files can contain commands and sensitive output.

## Contributing

Contributions, bug reports, and ideas are welcome. Open an issue or pull request.

## License

MIT+; see [LICENSE](LICENSE). This is a custom license, not the standard MIT license.
