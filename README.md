# workstation-vm-setup

Sets up an Ubuntu or Fedora virtual machine on your Mac for Meridian
development: the local counterpart of Meridian's EC2 workstations, with the
same tools and guardrails.

Ubuntu is the tested path. Fedora support is new and has not had a full run
yet: see [Fedora](#fedora).

## Make the VM

1. Install [MokaRig](https://mokarig.com) (a Mac with Apple silicon).
2. Download an **arm64** image: Ubuntu Desktop or Server (24.04 or later), or
   Fedora Workstation or Server (43 or later).
3. In MokaRig, create a Linux virtual machine from that image and follow the
   installer.

## Run the setup

In a terminal on the VM, with `wget` (a fresh Ubuntu Desktop has it, and no
`curl`):

```sh
bash -c "$(wget -qO- https://raw.githubusercontent.com/meridianlabs-ai/workstation-vm-setup/main/setup.sh)"
```

Or with `curl` (which Fedora has):

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/meridianlabs-ai/workstation-vm-setup/main/setup.sh)"
```

The same script runs on both: it finds out which distro it is on.

Either downloads the script in full before running it, so a dropped connection
can't leave you running half a script. From a checkout of this repo,
`./setup.sh` does the same.

It asks its questions at the start, then runs without asking: your `sudo`
password, a Y/n for each optional tool, the folder under `~/` that holds your
repos, which repos to clone, your name and email for git, and a GitHub token
(see [GitHub access](#github-access); have one ready, or press ENTER and add it
on a later run).

It is idempotent, so re-running is safe, and nothing is asked twice: your
answers are kept in `~/.config/workstation-vm-setup/answers`, one `key=value`
per line. To be asked something again, delete its line (or the file).

## What it does

- Refreshes the package index (on Ubuntu, after making apt wait for the dpkg
  lock).
- Upgrades installed packages within the current release.
- Installs the workstation's packages: build tools, git and Git LFS, Docker
  (with buildx and compose), Python 3, `jq`, `tmux`, `htop` and the like.
- Installs the GitHub CLI: from GitHub's apt repository on Ubuntu, from
  Fedora's own packages on Fedora.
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
- Clones the GitHub repos you name into your repos folder (see
  [Repos and your own setup](#repos-and-your-own-setup)).

Optional, each asked about at the start:

- **Zsh as your login shell, with [oh-my-zsh](https://ohmyz.sh)** (Zsh is the
  Mac's default). An existing `~/.zshrc` is kept as `~/.zshrc.pre-oh-my-zsh`.
- **pnpm**, through Node's Corepack: in a repo, `pnpm` runs the version its
  `package.json` names in `packageManager`.
- **Google Chrome and the Playwright MCP**, registered with Claude for your
  user.
- **SSH**, to log in from your Mac's terminal or VS Code (see [SSH](#ssh)).
- **A sentinel proxy** that model API traffic goes through (see
  [Sentinel proxy](#sentinel-proxy)).

## Fedora

Fedora support is new and has not had a full run on a Fedora machine yet. If a
step fails there, the script says which, and a report is welcome. It does the
same things as on Ubuntu, with these differences:

- **Packages** come from `dnf`, under Fedora's names; Node.js and Chrome from
  the same vendors' rpm repositories.
- **Docker** is Fedora's `moby-engine`, which the setup also starts (Ubuntu's
  starts itself).
- **Firewall:** Fedora's is on. The setup opens it for Orca's server, for
  `<hostname>.local` (mDNS) and, if you ask for SSH, for SSH.
- **Swap:** Fedora swaps to compressed memory, not disk, and its root is
  btrfs. The setup adds a btrfs swap file to bring swap up to 16 GB.
- **SELinux** takes AppArmor's place. Codex's sandbox needs no change for it.
  The sentinel proxy's two mounted files are labelled so its containers can
  read them.
- **SSH:** the service is `sshd`, not `ssh`.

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

## Repos and your own setup

The setup asks, once, which GitHub repos to clone into your repos folder: give
them as `owner/name`, with spaces between. It clones them over HTTPS with your
token, so the token has to cover them; one it can't clone is reported and the
rest carry on. After that first run, clone what you need yourself.

It also asks for a repo of your own whose `setup.sh` it should run: the place
for whatever is personal to you (dotfiles, a prompt, aliases, more packages).
That repo is cloned into your repos folder too, and on every run of the setup
it is updated and its `setup.sh` run, last of all, so it can replace what the
steps before it wrote. Write it to be safe to re-run. If it fails, that is
reported and the rest of the setup stands.

## SSH

If you ask for it, the setup turns on the SSH server, so from your Mac you can
`ssh <hostname>.local` (your user name there, if it differs: `ssh you@...`) or
open the VM with VS Code's Remote-SSH.

It takes keys, not passwords, as on the EC2 workstations. The setup asks for
your Mac's public key; copy it on the Mac with `pbcopy < ~/.ssh/id_ed25519.pub`
(make one first with `ssh-keygen -t ed25519` if you have none) and paste it.

If you skip the key, SSH takes your password until a key is let in. Add one
from the Mac with `ssh-copy-id <hostname>.local`, then run the setup again: it
finds the key and turns password login off.

## Sentinel proxy

If you ask for it, the VM runs a sentinel proxy of its own: Envoy in front of
the model providers, with an
[inspect_sentinel](https://github.com/meridianlabs-ai/inspect_sentinel) sidecar
running the secrets guard, which stops a request that carries a credential (an
AWS key, a GitHub token, a private key) before it reaches the model. It is the
Compose project in inspect_sentinel's `examples/secrets_guard_envoy`, at an
exact commit, built and run with Docker from `/opt/sentinel-proxy`. It listens
on this machine only, and comes back after a reboot.

`ANTHROPIC_BASE_URL` (`http://127.0.0.1:8080`) and `OPENAI_BASE_URL`
(`http://127.0.0.1:8080/v1`) point at it, for every login and for your user
services, so this goes through it:

| Client | Through the proxy |
|---|---|
| Claude Code, with a claude.ai login or an API key | yes |
| Inspect evals with Anthropic or OpenAI models | yes |
| Other tools on the official Anthropic or OpenAI SDKs | yes |
| Codex signed in with ChatGPT | no: it talks to ChatGPT's own backend, not the OpenAI API |

Your own login or key passes through unchanged. Things to know:

- **It takes a reboot.** New logins get the variables at once; Orca's server,
  which outlives your logins, gets them after a reboot. The setup says so when
  it has changed them.
- **When the guard stops a request** ("API Error: 400 A sentinel ended this
  run"), the credential is still in that conversation, which goes with every
  later request: the rest of that session is stopped too. Start a new one
  (`/clear`, or a new `claude`), without the credential.
- **When the proxy is down, calls through it fail** rather than skip it. Look
  at it with `sudo docker compose -p sentinel-proxy ps` (or `logs`). For one
  command without it: `env -u ANTHROPIC_BASE_URL claude`.
- **Its logs may hold prompts.** They stay on the VM, capped at 5 files of
  10 MB per container.
- **To turn it off (or on),** delete the `sentinel-proxy=` line from
  `~/.config/workstation-vm-setup/answers`, run the setup again and answer the
  question. Off removes the variables, the containers and `/opt/sentinel-proxy`.
- **To move to another commit** of inspect_sentinel:
  `SENTINEL_PROXY_COMMIT=<full sha> ./setup.sh`.

## Orca

Orca's server runs on the VM as a service of yours. It starts when you log in
to the VM's desktop and runs until you log out, so log in to the VM before you
connect from the Mac. To have it up as soon as the VM boots, turn on automatic
login in Ubuntu's Settings, under System, Users. (On a VM with no desktop it
starts at boot and runs while you're logged out.) The Orca app on your Mac
connects to it directly, over the private network the Mac shares with its VMs;
the server accepts local addresses only.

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

Orca's command on Linux is `orca-ide`, because Ubuntu Desktop has another
`orca`: GNOME's screen reader. Orca's skills and scripts call it `orca`, so the
setup makes `orca` choose between the two: with a command word first
(`orca pair`, `orca orchestration ...`) it is Orca's; with options only, or
nothing (`orca`, `orca --replace`), it is the screen reader. For Orca's own
options, use `orca-ide --help`.

## Memory limits

Running out of memory must not freeze the VM, so the biggest process dies and
the rest carries on:

- Swap is brought up to 16 GB in all (`/swapfile` adds to what the installer
  set up).
- Your processes are throttled past 85% of RAM and OOM-killed inside their own
  slice past 92%. Your desktop session is one of them.
- earlyoom kills the largest process before the machine thrashes, and never the
  desktop itself or sshd.
- systemd-oomd, the killer that Ubuntu Desktop and Fedora ship, is turned off:
  it kills a whole terminal or service at a time, with every agent in it. To
  turn it back on:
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

## License

[MIT](LICENSE).
