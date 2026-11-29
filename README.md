# make-me-awesome

Fresh installs are spiritually unfinished.

This script installs the stuff you actually want, hardens the stuff attackers want, and configures the shell so your terminal stops looking like a default Docker container from 2014.

It asks you everything **up front**, shows you the plan, then gets on with it while you go and get coffee. No babysitting a wall of `[Y/n]` prompts halfway through an apt upgrade.

## Install

### The cyber cowboy one-liner

For the self-declared cyber cowboys. Reading code is for cowards:

```bash
curl -fsSL https://github.com/PhilippRieth/make-me-awesome/releases/latest/download/make-me-awesome.sh | sudo bash
```

The questions still work through the pipe. It reads your keyboard from `/dev/tty`, not from the pipe, because it is not an animal.

### The grown-up way

You are about to run a stranger's script as root on a fresh box. Act like it:

```bash
base=https://github.com/PhilippRieth/make-me-awesome/releases/latest/download
curl -fsSLO "$base/make-me-awesome.sh" -O "$base/SHA256SUMS"
sha256sum -c SHA256SUMS                    # did it arrive intact?
less make-me-awesome.sh                    # the survival instinct part
sudo bash make-me-awesome.sh
```

Paranoid, correctly? Check it was built by this repo's release workflow and not uploaded by someone who stole my laptop:

```bash
gh attestation verify make-me-awesome.sh --repo PhilippRieth/make-me-awesome
```

### Trust, but verify

| What | Protects you from |
|---|---|
| `SHA256SUMS` | Truncated or corrupted downloads. It lives next to the script, so on its own it proves integrity, not origin. |
| Build provenance attestation | Tampered releases. Every release is built from a tagged commit by [GitHub Actions](.github/workflows/release.yml) and signed via Sigstore, keylessly, into a public transparency log. `gh attestation verify` checks that signature. |
| The whole script is one `{ }` block | `curl \| bash` cut off halfway. Bash parses the entire block before running line one, so a partial download runs nothing. |
| SHA-pinned Actions + Dependabot | Someone moving a tag on a third-party action to slip code into the release pipeline. |
| ShellCheck in CI | Me. |

Honest limits: it still pulls Oh My Zsh, Powerlevel10k, Oh My Tmux, fzf and the zsh plugins from their latest upstream commits with `git clone`. No more piping their installers into a shell, but you are trusting those projects too.

## How it works

1. **The interrogation.** First: glow-up, hardening, or both. Only want a pretty terminal? Say no to hardening and it skips every security question. Then about 20 yes/no questions. Every default is the secure option, so mashing Enter is a perfectly valid life strategy.
2. **The plan.** You get a checklist of exactly what is about to happen. Last chance to bail.
3. **Lean back.** Each step gets a spinner, a running timer, a rough "usually takes" estimate and one dim line showing what it is doing right now. The full noisy output goes to a log file instead of your face.
4. **The receipt.** Lynis hardening score, anything that went wrong, and the few things you still need to do yourself.

## Profiles

Not every box wants the same treatment. A pentest box that auto-reboots at 3am mid-engagement is a resume-generating event.

| | Server | Jump box | Pentest box |
|---|---|---|---|
| Who it is for | Boring, safe, the way servers should be | Admins SSH through it to reach other things | Needs to listen, pivot and generally misbehave |
| Auto reboot after kernel updates | Yes | Yes | **No** |
| SSH port forwarding / ProxyJump | No | Local only | Full (pivots need `-R`) |
| IP forwarding | Off | Off | Left alone |
| Block USB storage | Yes | Yes | No |
| Boot to console (no desktop) | Yes | Yes | No |
| Remove telnet, tftp, rsh, etc. | Yes | Yes | No, those are tools here |
| Compilers root only | Yes | Yes | No, you compile exploits for a living |
| Idle shell timeout (15 min) | Yes | Yes | No |
| AIDE + rkhunter | Yes | Yes | No, your tools would set them off daily |

Kali gets the pentest profile by default because we have all seen what lives in `/opt` on a Kali box.

You can still override any of it in the questions. The profile just changes which answer Enter picks.

## What it does

**Shell glow-up** for terminal goblins
- Zsh + Oh My Zsh + Powerlevel10k + autosuggestions + syntax highlighting
- tmux + Oh My Tmux
- fzf, ripgrep, fd, btop, jq, ncdu and friends

**SSH**, bring keys, not vibes
- Keys only, no root login, modern crypto (post-quantum key exchange where OpenSSH supports it, auto-detected so older boxes do not explode)
- Only members of `sshusers` can log in. Anyone who already has a key is added automatically, so you do not lock out Dave
- Restrict SSH to your management subnet. It guesses your subnet from your current session
- Legal banner, because lawyers like banners

**Firewall and brute force**
- UFW: deny everything inbound except SSH from where you said
- fail2ban with escalating ban times for repeat offenders

**Updates**, the tiny robot janitor
- Unattended security upgrades, optional automatic reboot at a time you pick
- needrestart restarts services after library updates

**System hardening**
- sysctl kernel and network hardening
- Unused protocols (dccp, sctp, rds, tipc) and firewire blocked, USB storage optional
- Core dumps off, umask 027, sudo logging with `use_pty`, tightened cron and sudoers permissions
- Avahi, CUPS, Bluetooth and friends masked. Insecure packages evicted
- Root password locked (only once your user can actually sudo)
- Correct hypervisor guest tools installed (VMware, KVM/QEMU, Hyper-V)

**Logging and detection**
- auditd logs every command a human runs, plus changes to users, sudoers and SSH config
- Persistent journal, process accounting, sysstat
- AIDE file integrity baseline + rkhunter daily scans
- Lynis audit at the end so you get a number to brag about

## Things it will not let you do

Because surprise lockouts are clown shoes:

- **Lock yourself out of the firewall.** If your current SSH IP is not in the allowed list, it refuses and asks again.
- **Disable password login with no key.** No `authorized_keys`? Passwords stay on and it tells you to fix that.
- **Lock root with no way back.** Root only gets locked if your user has a password for sudo.
- **Break sshd.** Every SSH and sudoers change is validated first. A bad config gets rolled back automatically.
- **Reboot on you by default.** Test a new SSH login first. Rebooting into a broken config is how legends are made, and not the good kind.

## Options

```text
-y, --yes               No questions, take the secure defaults (for automation)
--profile NAME          server | jumpbox | pentest
--user USER             The human who logs in (default: whoever ran sudo)
--ssh-port PORT         SSH port (default: 22)
--ssh-from CIDR         Allowed SSH source, repeatable. "any" = everywhere
--dry-run               Ask the questions, show the plan, change nothing
--glow-only             Just the shell glow-up, no security changes
--harden-only           Just the hardening, leave the shell alone
-h, --help              Help. Shocking, I know.
```

Unattended, for when you have more servers than patience:

```bash
curl -fsSL https://github.com/PhilippRieth/make-me-awesome/releases/latest/download/make-me-awesome.sh \
  | sudo bash -s -- --yes --profile jumpbox --ssh-from 10.0.0.0/24
```

## Supported

Debian 12/13, Ubuntu 22.04/24.04, Kali. Anything else with `apt` and a Debian heritage will probably work. Anything without `apt` gets politely told to leave.

## Where stuff ends up

| What | Where |
|---|---|
| Full log | `/var/log/make-me-awesome.log` |
| Backups of every file it changed | `/var/backups/make-me-awesome/<timestamp>/` |
| SSH config | `/etc/ssh/sshd_config.d/00-make-me-awesome.conf` |
| Everything else | Files with `make-me-awesome` in the name, so you can find and blame them |

Safe to re-run. Files only get rewritten when something actually changed, and an existing AIDE baseline is left alone.

## After it finishes

1. Open a **new** SSH session and check login and sudo work. Do not YOLO your only session.
2. Reboot, so the module blacklist and audit rules load.
3. `exec zsh`, then `p10k configure` to make the prompt pretty.

Extra credit it does not do for you: a GRUB password, shipping logs to a remote syslog/SIEM, and MFA on SSH.

---
Licensed under the MIT License.

If this script bricks your server at 3am, that is now part of your character development arc.
