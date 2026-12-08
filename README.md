# nimagent

A minimal Nim port inspired by [mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent): a small software engineering agent without a large runtime framework. The agent is one source file; [ngum](https://github.com/cheeseonamonkey/nim-ngum) provides its model-selection menu.

Unlike a fresh process per command, nimagent keeps a persistent shell attached to a PTY. Commands and their output travel over the PTY's file descriptor, so shell state survives between calls. You can also take over the terminal interactively.

**Early software:** the shell currently runs `/bin/sh`, despite the tool being named `bash`. Terminal takeover is polled between model requests, not during a running command. The completion marker and timeout handling have limitations; do not rely on this for isolation or unattended production use.

## Install

Requires Nim 2.2.10 or newer, Nimble, and a POSIX system with `forkpty`. From a checkout:

```sh
nimble build
```

## Usage

```sh
export NIMAGENT_API_KEY=your_key
./nimagent --model your-model --base-url https://your-provider.example/v1 -t 'Your task'
```

Use `--help` for options and supported environment variables. During an interactive session, press `t` between requests to take over the shell; press Ctrl-] to return to the agent. `--attach` opens a shell without starting the agent.

Keys can also be supplied with `NIMAGENT_API_KEY`, `OPENROUTER_API_KEY`, `KILO_API_KEY`, `OPENCODE_ZEN_API_KEY`, `OPENCODE_GO_API_KEY`, `OPENCODE_API_KEY`, or `OPENAI_API_KEY`. `--api-key` takes precedence. A custom base URL only picks up a provider-specific key when it matches that provider; use `NIMAGENT_API_KEY` or `--api-key` for other endpoints.

If neither `--model` nor `NIMAGENT_MODEL` is set, an interactive terminal fetches the provider's `/models` list and opens an ngum chooser. You can enter an ID manually, including when the endpoint is unavailable. Non-interactive use requires a model.

**Security:** the model can execute shell commands with your user permissions, read local files and access the network. Use a disposable, isolated environment for untrusted tasks. Trajectory files can contain commands and sensitive output.

## Contributing

Contributions, bug reports, and ideas are welcome. Open an issue or pull request.

## License

MIT+; see [LICENSE](LICENSE). This is a custom license, not the standard MIT license.
