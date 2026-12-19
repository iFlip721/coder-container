# coder-container

Run the CODER dev container from its published image, `docker.io/iflip721/coder`. Nothing is built locally: the image workflow in the coder repository builds and publishes it, and these scripts pull it.

Two ways to run it:

- **`coder`** (macOS, Linux, Windows): one container per project folder, reached over SSH, with its own SSH, Vision and Harness ports.
- **`docker compose`**: one container for this folder, configured by `.env`.

## Install the `coder` commands

| Host | Install | Needs |
|---|---|---|
| macOS | `./install-macos.sh` | Docker Desktop |
| Linux | `./install-linux.sh` | Docker Engine, bash, openssh-client |
| Windows | `pwsh -File .\install-windows.ps1` | Docker Desktop, PowerShell 7 |

The installer links `coder`, `killcoder` and `nukecoder`, and seeds your settings file from this folder's `.env` (or `.env.example`) once: `~/.config/coder/.env` on macOS and Linux, `%LOCALAPPDATA%\Coder\.env` on Windows. Re-run it to upgrade; the settings file is never overwritten. Add `--dry-run` (`-WhatIf` on Windows) to see what it would do.

## Use

```sh
cd <your project>
coder              # pull the image the first time, start this folder's container, open a shell
coder start        # start it without attaching
coder stop         # stop it; coder restart restarts it
coder status       # this folder's container; coder list shows every one
coder pull         # fetch a newer image, and list the containers still on the old one
coder upgrade      # fetch it and recreate every container still on the old one, on the same ports (asks first)
coder clean        # remove this folder's container (shared volumes and Vision data stay)
killcoder          # stop every coder container; --remove deletes them too
nukecoder          # delete every coder container, volume, pulled image and host key, but keep coder-config (asks first)
nukecoder --remove-config   # the same, but remove coder-config too (-RemoveConfig on Windows)
```

`coder --help`, `killcoder --help` and `nukecoder --help` list every command and option.

`coder upgrade` recreates each container from its own project folder with the current settings file, keeping its SSH, Vision and Harness ports. A stopped container comes back stopped, and one started with `--isolate-node-modules` keeps it. Volumes, `~/.coder` and Vision data are untouched, but every shell and harness session inside ends, so it lists the containers and asks first. `--dry-run` (`-WhatIf`) lists them without pulling; `--force` skips the question; `--all` recreates current containers too, which is how a settings change reaches containers created before it. The docker compose container is left to `docker compose up -d`.

The `coder-config` volume holds `/home/coder/.config`: the Coder Harness profile and its credentials (`~/.config/cdh`) and the lazygit and termide settings. Every container shares it, and `nukecoder` keeps it, so a brand-new container starts already set up. Add `--remove-config` to start from scratch. It stays a Docker volume rather than a folder on the host: the harness requires its credentials file to be mode 600, and a Docker Desktop bind mount cannot keep that mode.

The Coder Harness web UI starts with the container. `coder start` and `coder status` print its URL with the access token; a new token comes with every start. Inside the container, `coder-harness-web status`, `stop`, `restart` and `logs` manage it, and `menu` lists them.

## Settings

Copy `.env.example` to `.env` and fill it in. It sets the image (`CODER_IMAGE`, `CODER_IMAGE_TAG`), the model endpoints, agent tokens, proxy and Git settings. A container keeps the settings it was created with; recreate it after a change.

If the image repository is private, sign in once with `docker login`.

On Linux with native Docker Engine, the container runs as uid 1001. If your uid differs, `coder` prints the `setfacl` command that lets the container write to your project.

## docker compose

```sh
docker compose pull && docker compose up -d
```

The compose file reads the same `.env`; its ports and container name are set there.
