# agentkit installer (NepoCute demo distribution)

## Install

Linux and macOS:

```sh
curl -fsSL https://raw.githubusercontent.com/NepoCute-example-org/agentkit-install/main/install.sh | sh
```

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/NepoCute-example-org/agentkit-install/main/install.ps1 | iex
```

## What the script does

- Finds your OS and CPU and reads the newest release manifest (`latest.json`) of the NepoCute distribution.
- Downloads the matching agentkit archive and checks its sha256 against the manifest. A mismatch stops the install.
- Puts the binary in `~/.local/bin` (Windows: `%LOCALAPPDATA%\agentkit\bin`) and adds that folder to your PATH.
- Runs `agentkit setup`, which connects the NepoCute skill registry and your AI coding tools.

## Sign-in

This repository holds only the scripts. The agentkit binaries and the skill registry are private on GitHub, so the script needs your GitHub sign-in. It asks git for it (`git credential fill` for github.com), the same sign-in git uses for `git clone`. Git Credential Manager may open its login window the first time.

No git sign-in yet? Do one of these, then run the command again:

- Sign in with git once, for example `git clone https://github.com/NepoCute-example-org/agentkit-registry.git` (any private repository you can read works).
- Or set a GitHub token for the download host: `export AGENTKIT_TOKEN_RAW_GITHUBUSERCONTENT_COM=<token>` (PowerShell: `$env:AGENTKIT_TOKEN_RAW_GITHUBUSERCONTENT_COM = '<token>'`).

The token goes only to the download host over HTTPS. The script never prints it or writes it to a file.

## Verify

```sh
agentkit --version   # agentkit X.Y.Z (<target>; nepocute)
agentkit doctor      # checks the install, PATH, registry and update access
```

Open a new terminal first if `agentkit` is not found (the PATH change applies to new terminals).

## Uninstall

```sh
agentkit self uninstall
```

It shows a plan and asks first. It removes the skills agentkit installed, its background service, its own folders, the binary and the PATH entry. `--keep-packages` keeps installed skills, `--dry-run` only shows the plan.

## License

Apache-2.0, see [LICENSE](LICENSE). The scripts are published here by the NepoCute release pipeline for each release.
