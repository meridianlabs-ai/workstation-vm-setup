# workstation-vm-setup

Sets up an Ubuntu virtual machine on your Mac for Meridian development: the
local counterpart of Meridian's EC2 workstations, with the same tools and
guardrails.

## Make the VM

1. Install [MokaRig](https://mokarig.com) (a Mac with Apple silicon).
2. Download an Ubuntu Desktop **arm64** image (24.04 or later).
3. In MokaRig, create a Linux virtual machine from that image and follow
   Ubuntu's installer.

## Run the setup

In a terminal on the VM, with `wget` (a fresh Ubuntu Desktop has it):

```sh
bash -c "$(wget -qO- https://raw.githubusercontent.com/meridianlabs-ai/workstation-vm-setup/main/setup.sh)"
```

Or with `curl`:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/meridianlabs-ai/workstation-vm-setup/main/setup.sh)"
```

Either downloads the script in full before running it, so a dropped connection
can't leave you running half a script. From a checkout of this repo,
`./setup.sh` does the same.

It asks its questions at the start, then runs without asking: your `sudo`
password, a Y/n for each optional tool, the folder under `~/` that holds your
repos, your name and email for git, and a GitHub token (see
[GitHub access](#github-access); have one ready, or press ENTER and add it on a
later run). It is idempotent, so re-running is safe, and what an earlier run
settled isn't asked about again.

## What it does

- Makes apt wait for the dpkg lock, and refreshes the package index.
- Upgrades installed packages within the current Ubuntu release.
- Installs the workstation's packages: build tools, git and Git LFS, Docker
  (with buildx and compose), Python 3, `jq`, `tmux`, `htop` and the like.
- Installs the GitHub CLI from GitHub's apt repository.
- Installs AWS CLI v2.
- Installs Node.js 24 from NodeSource.
- Installs [uv](https://github.com/astral-sh/uv), Claude Code and Codex into
  `~/.local/bin`.
- Adds you to the `docker` group (and `kvm`, where the VM has it).
- Gives you passwordless `sudo`, as on the EC2 workstations.
- Sets your git identity, if git has none.
- Sets up git and `gh` to reach GitHub with your token.
- Installs [Orca](https://github.com/stablyai/orca) and runs its server, for
  the Orca app on your Mac (see [Orca](#orca)).

Optional, each asked about at the start:

- **Zsh as your login shell, with [oh-my-zsh](https://ohmyz.sh)** (Zsh is the
  Mac's default). An existing `~/.zshrc` is kept as `~/.zshrc.pre-oh-my-zsh`.
- **pnpm**, through Node's Corepack: in a repo, `pnpm` runs the version its
  `package.json` names in `packageManager`.
- **Google Chrome and the Playwright MCP**, registered with Claude for your
  user.

## GitHub access

GitHub is reached over HTTPS with a fine-grained personal access token, not an
SSH key or a `gh` login. The token reaches only the repositories you pick, so
that is all an agent running in the VM can reach.

Make one at
[github.com/settings/personal-access-tokens/new](https://github.com/settings/personal-access-tokens/new):

- **Resource owner:** the organization whose repositories you work on.
- **Repository access:** only the repositories you'll use in this VM.
- **Permissions:** Contents and Pull requests, both read and write.

The setup asks for it (what you paste isn't shown), checks it with GitHub, and
saves it to `~/.config/github/token`, readable only by you. From there:

- `git` reads it through a credential helper each time it talks to GitHub.
- SSH-style remotes (`git@github.com:...`) are sent over HTTPS, so they work
  too.
- `gh` gets it as `GH_TOKEN`, which each new shell sets from the file.

When the token expires, make a new one and replace the file's contents (or
delete the file and run the setup again). Each run checks the token and says if
GitHub no longer accepts it.

## Orca

Orca's server runs on the VM as a service of yours: it starts with the VM and
keeps running while you're logged out. The Orca app on your Mac connects to it
directly, over the private network the Mac shares with its VMs; the server
accepts local addresses only.

To connect the app, once, run this on the VM:

```sh
workstation-pair
```

and paste the link it prints into the Orca app: Settings → Remote Orca Servers
→ Add Server. The link names the VM as `<hostname>.local`. If the Mac can't
find that name, give the VM's address instead (`hostname -I` shows it):
`workstation-pair 192.168.64.5`.

The setup installs Orca's latest release, and leaves an Orca that is already
installed as it is. The app on your Mac updates itself; to move the VM to a
given release, name it: `ORCA_VERSION=1.4.278 ./setup.sh`.

A copy of the VM (a duplicate in MokaRig) has the original's pairing identity,
so don't run a copy alongside its original with both paired.

## Memory limits

Running out of memory must not freeze the VM, so the biggest process dies and
the rest carries on:

- Swap is brought up to 16 GB in all (`/swapfile` adds to what Ubuntu's
  installer made).
- Your processes are throttled past 85% of RAM and OOM-killed inside their own
  slice past 92%. Your desktop session is one of them.
- earlyoom kills the largest process before the machine thrashes, and never the
  desktop itself or sshd.
- Ubuntu Desktop's own killer, systemd-oomd, is turned off: it kills a whole
  terminal or service at a time, with every agent in it. To turn it back on:
  `sudo systemctl unmask --now systemd-oomd.service systemd-oomd.socket`.

## Guardrails

The same as on the EC2 workstations:

- **git:** a repository's own hooks don't run; hooks come only from
  `/etc/git/hooks`, where Git LFS's are installed. Tools that add hooks to a
  repo (pre-commit, husky) therefore do nothing here.
- **Claude Code:** managed settings (`/etc/claude-code/managed-settings.json`)
  that no user or project setting overrides. Agents can't skip permission
  prompts, and start in auto mode.
- **Codex:** `/etc/codex/requirements.toml` allows only the read-only and
  workspace-write sandboxes. `~/.codex/config.toml` runs it without approval
  prompts inside that sandbox, with your repos folder and tool caches writable.
  It is written only when you don't have one.

These stop accidents, and agents launched in unsafe modes. They don't contain
anything that is already running as you: with `sudo` and Docker, that is root.

## Afterwards

1. Log out and log back in (or reboot), so your new login shell, group
   memberships and `PATH` take effect.
2. Log in to Claude: run `claude`, then `/login`.
3. Log in to Codex: run `codex login`.
4. Connect the Orca app on your Mac: run `workstation-pair` (see [Orca](#orca)).
