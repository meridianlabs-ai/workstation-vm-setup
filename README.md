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
password, a Y/n for each optional tool, and the folder under `~/` that holds
your repos. It is idempotent, so re-running is safe, and what an earlier run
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

Optional, each asked about at the start:

- **pnpm**, through Node's Corepack: in a repo, `pnpm` runs the version its
  `package.json` names in `packageManager`.
- **Google Chrome and the Playwright MCP**, registered with Claude for your
  user.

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

1. Log out and log back in (or reboot), so your new group memberships and
   `PATH` take effect.
2. Log in to Claude: run `claude`, then `/login`.
3. Log in to Codex: run `codex login`.
