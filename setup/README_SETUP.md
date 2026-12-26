# Setup

> Cross-platform, data-driven setup for Ubuntu, Debian, Fedora, Arch, CachyOS, and macOS through Ansible, and for Windows natively through PowerShell.

---

### Where else to look

---

For configuration tasks and toggle reference, see [configuration.md](configuration.md). For the full software
catalogue, see [software.md](software.md). For where to look up versions across every package manager and direct-URL
source, see [version_sources.md](version_sources.md). Authoritative per-OS package mappings live in
[ansible/vars/](ansible/vars/). After the install, record the machine for agents with
[bootstrap_machine_prompt.md](bootstrap_machine_prompt.md), see
[After the install: record the machine for agents](#after-the-install-record-the-machine-for-agents).

### Using the setup script

---

The setup script detects your OS and runs an interactive checklist for software selection. On Linux and macOS it installs Ansible and the required Galaxy collections first, then drives the playbook. On Windows it installs everything natively instead, see the breakdown below.

The wizard uses `gum` (charm.sh) on Linux and macOS and `Microsoft.PowerShell.ConsoleGuiTools` on Windows for
filter-as-you-type pickers. Both are installed automatically on first run.

Run it as your regular user. Do not use `sudo`.

The run asks for your sudo password once, at the start, before anything that needs root. It is asked
by this script rather than by Ansible, checked against `sudo` on the spot so a typo is caught in the
first second instead of twenty seconds into the playbook, and then written into a file that both
ansible-playbook processes read through `--become-password-file`. That file is mode 0600, inside a
private mode 0700 directory made by `mktemp -d`, it exists only while the run does, and a trap
removes the whole directory when the script stops, whether it finished or was interrupted. A machine
whose sudo needs no password is detected with `sudo -n true` and is never asked at all, so a NOPASSWD
workstation behaves the same as a container without anyone passing a flag.

It used to ask twice, once for the install playbook and once for the verification playbook, because
Ansible's `-K` prompt lives inside a single ansible-playbook process and this script runs two of them.
The second prompt arrived on an otherwise silent screen, since the verification's own output goes to a
log file rather than the terminal, and a run was lost that way on 2026-08-28.

It never changes your screen lock, idle or session-restore settings, on any platform. That is a rule
rather than a default, and [e2e/tier1/desktop_settings.sh](../e2e/tier1/desktop_settings.sh) fails the
build if anything here starts doing it, including a setting smuggled in inside the konsave archive.

Linux / macOS:

```bash
bash setup/setup.sh
```

Windows (PowerShell 7 or newer, in a non-elevated session, not "Run as Administrator"):

```powershell
pwsh setup/setup.ps1
```

On Windows, `setup.ps1` installs npm-based CLIs (Claude Code, OpenCode, OpenSpec, Codex, Grok, Bruno CLI) globally via `npm install -g`. Running it from an elevated PowerShell window writes those packages into `%ProgramFiles%\nodejs\node_modules` and executes lifecycle scripts with Administrator rights, which is a wider blast radius than necessary. From a normal user session, `npm install -g` lands in `%AppData%\Roaming\npm` and runs unprivileged. The steps that legitimately need elevation ask for it themselves, with one UAC prompt per elevated step, so there is no benefit to pre-elevating the whole run.

What `setup.sh` does on Linux and macOS:

1. Detects the OS and distribution.
2. Installs Ansible via the matching package manager if it is missing.
3. Installs `gum` if missing.
4. Installs the Galaxy collections pinned in [setup/ansible/requirements.yaml](ansible/requirements.yaml) (`community.general`, `community.windows`, `ansible.windows`, `ansible.posix`, `community.docker`, `kewlfft.aur`). Re-runs are no-ops.
5. Presents an interactive menu for the desktop environment.
6. Optionally lets you review individual software and feature toggles in a filter-as-you-type grid.
7. Runs the playbook with your selections, prompting for sudo when needed.

What `setup.ps1` does on Windows: it never runs the Ansible playbook, because a playbook run from inside WSL would configure the WSL distribution rather than Windows, see [docs/regression_ledger.md](../docs/regression_ledger.md). Instead it:

1. Installs winget first when the machine has none, which happens only on old or stripped Windows builds without App Installer. It prints `winget was not found on this machine, so it is being installed now`, then follows the two Microsoft pages [Use WinGet](https://learn.microsoft.com/en-us/windows/package-manager/winget/) and [Troubleshooting](https://learn.microsoft.com/en-us/windows/package-manager/winget/troubleshooting). First it registers App Installer for your user with `Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe`, which downloads nothing, and stops there when `winget --version` answers. Otherwise it installs the NuGet provider and the `Microsoft.WinGet.Client` module for your user (`-Scope CurrentUser`) from the PowerShell Gallery, and runs `Repair-WinGetPackageManager -Force -Latest` without `-AllUsers`, which needs an administrator. When winget is then not on the PATH of the running session, it adds `%LOCALAPPDATA%\Microsoft\WindowsApps` to that session's PATH only, never to your saved PATH, and asks `winget --version`. When any of that fails the run stops there, before the upgrade and before any package, with what failed and what to do by hand. A failed repair names the administrator form, `Repair-WinGetPackageManager -AllUsers` in an elevated PowerShell. Then it upgrades already-installed winget and Chocolatey packages on every run, a picked-apps run included, unless `-SkipSystemUpgrade` is given.
2. Installs `Microsoft.PowerShell.ConsoleGuiTools` if missing.
3. Presents an interactive picker for software and the three Windows system settings together, or applies `group_vars` defaults non-interactively.
4. Installs the selected software natively through winget, Chocolatey and npm, from [setup/windows/](windows/). winget programs go machine-wide wherever a working machine-wide route exists, and per user only where none does, see [software.md](software.md#how-to-read-this-file). Syncthing is a machine-wide portable install, which winget performs only when winget itself is elevated, so Windows asks for consent for that winget call. Slack and Claude Desktop install per user: their machine-wide msix was refused on Windows Server in GitHub sweep 38130934506, so they stay per user until a Windows 11 test proves that route, see [e2e/manual_test_matrix.md](../e2e/manual_test_matrix.md). Every step that needs an administrator, that winget call, the Chocolatey batch, the optional features and the Syncthing firewall rules, opens its own consent prompt. A refused prompt is reported by the step it belongs to. Syncthing then gets a per-user Startup folder shortcut and its firewall ports, see [software.md](software.md#utilities). Every package install, by winget, Chocolatey and npm, and the apt, dnf or pacman steps that install Ansible inside WSL, follows the retry rule [setup/ansible/tasks/install_role_packages.yaml](ansible/tasks/install_role_packages.yaml) uses: a first attempt with no refresh, then up to three retries twenty seconds apart, each after refreshing that manager's own package list. For winget that is `winget source update --name <source>`, for Chocolatey `choco cache remove`, which empties the cached feed answers, and npm has nothing to refresh, so it only waits. A package still missing after the last attempt is named in the summary with what its attempts said. A timeout or a refused consent prompt is not retried.
5. Empties the winget and Chocolatey download caches, printing what that freed and how much is left on the system drive, except in a picked-apps run. Here rather than at the end, because the two steps after it are the ones that need the room: the Android SDK unzips into the temporary directory and `wsl --install` fetches a distribution image, and both have failed for want of disk. Chocolatey is what fills it, since it installs from its own download directory and leaves the file there.
6. Runs the installs no single package can express (Java, Node.js, Flutter, the Android SDK, Gridcoin), then writes the development environment variables that point at what they just installed. Gradle comes from the Chocolatey package `gradle`, which brings no JDK, so a run with `install_gradle` on and `install_java` off installs the JDK of the `default_java` pin alone through winget and points `JAVA_HOME` at it, owner decision 61. It writes `JAVA_HOME` once, and in such a run leaves alone a `JAVA_HOME` that already names a folder on the machine. `-PrintPlan`, a scripted run and the confirmation screen say so before the run in a line of their own: `Java: brought in by Gradle, which needs it on this machine, so this run also installs the default Java.` The verification then asks for that JDK. Each entry has one owning toggle, in the table `Get-WindowsDevEnvironmentEntry` of [setup/windows/WindowsCustomInstalls.ps1](windows/WindowsCustomInstalls.ps1): the Android variables and the three Android PATH entries belong to `install_android_sdk`, `GRADLE_USER_HOME` to `install_gradle`, `DOCKER_CONFIG` to `install_docker`, `M2_HOME` to `install_maven`, and `KUBECONFIG` to any of `install_kubectl`, `install_minikube`, `install_k3d`, `install_helm` and `install_lens`, as on Linux, owner decision 49. The `apps_config` and `Projects` folders and `PROJECTS_DIR` belong to no app. A full run writes the shared entries and the entries of every app whose toggle is on, and never the variable of an app it does not install. A picked-apps run writes only the entries its picked apps own, and none of the shared ones.
7. Applies the three Windows system settings natively: the optional features, WSL registration, and the desktop wallpaper.
8. Installs Ansible inside WSL, because the toggle wants that tool available there. Nothing else in WSL is touched. A picked-apps run skips it.
9. Asks the machine what actually landed, per application, and exits 3 when something the run asked for is not there. It queries winget, Chocolatey, npm and the disk itself, installs and changes nothing, and writes the full per-application verdict to `installation_verify.log` in your user profile. Gradle counts as installed only when it starts: Chocolatey listing `gradle` is not enough, so the verification runs `gradle --version` through `cmd` in a new process with the environment a new terminal gets, the machine and user variables `JAVA_HOME` and `PATH` from the registry included, and stops it after 120 seconds. The gradle row names the Gradle version and the JVM it printed, and reads `DOES NOT START` with the exit code and its last two lines when it exits non-zero or names no version or no JVM, which fails the run like a missing package, owner decision of 2026-11-21. There is no flag to turn it off, the same way there is none on the Linux side.
10. Backs up every configuration file before its first change in the run, and lists at the end, under "Configuration changed by this run", every file it changed or created and every registry value it changed, with the value it held before. The copy goes to `%LOCALAPPDATA%\installation-helper\backup\<the start time in UTC>\<the full path without the drive colon>`, so `C:\Users\me\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\Syncthing.lnk` is copied to `...\backup\2026-11-13T17-40-37Z\C\Users\me\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\Syncthing.lnk`, the same shape of name the Linux backup uses. The time is UTC because local time repeats an hour when the clocks go back, and a run whose folder exists already stops before it changes anything rather than mix its copies with another run's. A file the run creates has nothing to copy. The registry values are the user environment variables in `HKCU\Environment`, `JAVA_HOME`, `PATH` and the development variables, and the wallpaper in `HKCU\Control Panel\Desktop`. A user environment variable is read and written as the registry holds it, so a `PATH` that names `%USERPROFILE%` or `%NVM_HOME%` keeps those names and stays an expandable value, and the summary shows the value as it was held. A value that was not set reads "(not set)" and an empty one "(empty)". The summary prints even when the run stops on an error. Restore a file by copying it back. Every write goes through [setup/windows/WindowsConfigBackup.ps1](windows/WindowsConfigBackup.ps1), and the Pester suite fails a write that does not.

#### Script options

---

Both entrypoints support non-interactive flags for scripted runs (CI, Packer, live USB).

Show usage:

```bash
bash setup/setup.sh --help
```

Apply a preset profile and skip the wizard:

```bash
bash setup/setup.sh --profile linux_live --non-interactive
```

Accepted on Windows too, so the same command keeps working, but `-Profile` selects nothing there: profiles are Ansible variable overrides for the Linux side, and `setup.ps1` no longer runs the playbook. Only `-NonInteractive` has any effect, skipping the picker in favour of `group_vars` defaults:

```powershell
pwsh setup/setup.ps1 -Profile linux_live -NonInteractive
```

Get help in PowerShell:

```powershell
Get-Help .\setup\setup.ps1 -Full
```

Disable themed output (also honoured via `NO_COLOR=1`):

```bash
bash setup/setup.sh --no-color
```

Skip the pre-Ansible system upgrade (apt / dnf / pacman / brew full-upgrade). Useful for CI, live USB, or when you've
just upgraded:

```bash
bash setup/setup.sh --skip-system-upgrade
```

PowerShell equivalent:

```powershell
pwsh setup/setup.ps1 -SkipSystemUpgrade
```

#### Picking single apps

`--software defaults|all|none` sets the starting point for every key the checklist offers, `--enable` turns keys on and `--disable` turns keys off, and `--list-software` prints every key they accept. `--software none` with one or more `--enable` keys is a picked-apps run: it installs what it names and leaves the rest of the machine alone. Install KiCad 9 and nothing else:

```bash
bash setup/setup.sh --non-interactive --desktop-environment skip --software none --enable install_kicad9
```

Print the playbook command that run resolves to, without running it:

```bash
bash setup/setup.sh --print-command --software none --enable install_kicad9
```

A picked-apps run still does what the installs need:

1. The system upgrade `setup.sh` runs before Ansible, unless `--skip-system-upgrade` is given.
2. The temporary passwordless sudo entry, removed at the end of the run.
3. The package database refresh. On Arch and CachyOS that is the sync with the full upgrade in `arch_core`, because a package installed against a refreshed database without the upgrade is a partial upgrade, which Arch does not support.
4. The tools the installs use, and only those a picked app needs, owner decision 42. Homebrew and coreutils on macOS always, because every macOS install goes through Homebrew and every long task is bounded with the `gtimeout` of coreutils. On Linux each base package, the contrib and non-free sources on Debian, multilib and paru on Arch, and the Flathub remote come in only when a picked app, or an app it brings in, needs them: flatpak and the Flathub remote for a Flatpak app, curl, unzip and zip for SDKMAN and Java, gpg for a vendor repository key on Debian and Ubuntu, the certificates for anything fetched over HTTPS, multilib for Steam on Arch, and paru for an Arch User Repository package. So `--software none --enable install_gradle` installs unzip, zip, curl and the certificates on Debian and Ubuntu, unzip and zip on Fedora, and nothing more on Arch and CachyOS, where Gradle is a package. The list is `picked_apps_base_needs` in `setup/ansible/group_vars/all.yaml`, which says for each piece which toggles and which package managers need it, and a full run does all of it.
5. The temporary installation folder `~/.lukkInstall`, removed at the end, and the private staging folder `/var/cache/installation_helper`.
6. The part of the `env_variables` role a picked app needs, only when one does: Node.js, Java, Python, Flutter, the Android SDK, LM Studio, JetBrains Toolbox, Docker, Maven, Gradle or a Kubernetes tool. The list is `env_variables_dependent_toggles` in `setup/ansible/group_vars/all.yaml`. The step that installs each app writes only that app's own marked block, into the environment.d file the machine already uses: `~/.config/environment.d/50-dev.conf` where it exists, otherwise `~/.config/environment.d/990-dev.conf`, see "Shell and environment layout" in [configuration.md](configuration.md#shell-and-environment-layout). `env_variables` writes only the import that makes zsh or bash read that folder, and only where that shell has no import yet. It never moves or removes a file in a picked-apps run. Every file it changes is backed up first, see [Configuration file backup](#configuration-file-backup).
7. The shell init of NVM, SDKMAN or Pyenv when that tool was picked, owner decision 50: its own marked block in `~/.bashrc` on Linux and in the `.zshrc` zsh reads, `~/.config/zsh/.zshrc` where zsh is set up and `~/.zshrc` otherwise, written once. Before it adds the block to a file it reads the file, and leaves the file alone when a line of its own already initializes the tool, such as the lines the vendor installer appended, a line sourcing `nvm.sh` or `sdkman-init.sh`, `eval "$(pyenv init - bash)"`, or the Oh My Zsh `nvm` or `pyenv` plugin. The patterns are `sdk_manager_shell_init` in `setup/ansible/roles/sdk_manager/defaults/main.yaml`. The blocks of tools that were not picked are not touched, and every file it changes is backed up first and named in the summary at the end. A full run asks the same before it writes these blocks, after it has removed the lines the NVM and SDKMAN installers appended, so it writes their blocks in place of those lines and leaves alone a file whose own line already initializes Pyenv or a tool.
8. The verification at the end, which asks for the picked apps and for the tools above that the run installed, flatpak and the Flathub remote among them when a picked app needed them.
9. What a picked app needs from a toggle that is off, owner decision 55. Gradle on Debian, Ubuntu and Fedora comes from SDKMAN and needs a JDK, so picking `install_gradle` there also installs SDKMAN and the `default_java` pin, sets that Java as the default, and writes the SDKMAN block with `JAVA_HOME` beside the Gradle block with `GRADLE_USER_HOME`, and the SDKMAN shell init, each backed up first and named in the summary at the end. The other Java versions stay out unless `install_java` is picked as well. Arch, CachyOS and macOS install Gradle as a package, so nothing is brought in there. The plan `setup.sh` prints before the run, and `--print-command`, say so in a line of their own: `Java: brought in by Gradle, which needs it on this machine, so this run also installs SDKMAN and the default Java.` A full run with `install_gradle` on and `install_java` off does the same. The verification then asks for SDKMAN and for the `default_java` pin alone, and prints the other three Java versions as `not requested`. On every system it also runs `gradle --version` as you, from a login shell on Linux and macOS, with a timeout of 120 seconds, and counts Gradle installed only when it exits 0 and names a Gradle version and a JVM, which its row of the report names. On Windows the Chocolatey Gradle brings no JDK either, so `setup.ps1` installs the default Java alone, item 6 of what `setup.ps1` does above, owner decision 61. The list is `toggle_prerequisites` in `setup/ansible/group_vars/all.yaml`, read by `setup.sh`, by `setup/ansible/tasks/toggle_prerequisites.yaml` and, through its `windows_brings`, by `setup/windows/WindowsSoftware.ps1`.

A picked-apps run leaves out everything that configures the machine whatever was picked:

1. The `env_variables` role, when no picked app needs it, and when one does, its `PROJECTS_DIR` block, its two folders, `~/apps_config` and the projects folder, and its migrations, the removal of the old `ANSIBLE DEV APPS CONFIG` block among them.
2. The system settings of `system_core`: the hardware clock in UTC, the locales and `/tmp` in RAM, and its full system upgrade with `apt-get autoremove` on Debian.
3. `/etc/profile.d/sbin-path.sh` on Debian.
4. The `linux_security` role, which sets up hibernation, and the `systemd_boot` role.
5. The cache cleanup at the end: Flatpak's unused runtimes and per-user caches, old Snap revisions and the Snap download cache, the Homebrew cache, and the apt, pacman and dnf caches.
6. The removal of the lines the NVM, SDKMAN, LM Studio and JetBrains Toolbox installers appended to `~/.bashrc`, `~/.profile`, `~/.zshrc` and the other shell startup files in earlier installs. A full run removes them, and a picked-apps run keeps them and so writes no second init beside them.

`--software none` with no key left on is a configure-only run, and it runs all of those. So does every run with `--software defaults` or `--software all`, and every `--profile` run. `setup.sh` marks a picked-apps run by passing the picked keys as `ih_picked_apps`, and `ih_picked_apps_run` in `setup/ansible/group_vars/all.yaml` is the one variable the roles read.

`setup.ps1` follows the same rule, with the same trigger: `-Software none` with one or more `-EnableKey` keys left on is a picked-apps run, decided once by `Resolve-WindowsRunScope` in [setup/setup.ps1](setup.ps1). Install KiCad 9 and nothing else:

```powershell
pwsh setup/setup.ps1 -Software none -EnableKey install_kicad9
```

Print what that run would do, without doing it:

```powershell
pwsh setup/setup.ps1 -Software none -EnableKey install_kicad9 -PrintPlan
```

On Windows a picked-apps run installs the picked apps through winget, Chocolatey, npm or their own installer, setting up winget and Chocolatey first when they are missing, and applies a picked system setting. Like `setup.sh`, it still upgrades the installed winget and Chocolatey packages unless `-SkipSystemUpgrade` is given. It writes only the environment variables and PATH entries its picked apps own, which with today's table means only for `install_android_sdk`, and it still verifies what landed. It leaves out the package cache cleanup and Ansible inside WSL. The Pester suite in [e2e/tier1/windows/WindowsSoftware.Tests.ps1](../e2e/tier1/windows/WindowsSoftware.Tests.ps1) fails a step on the main path of `setup.ps1` that neither takes the selection nor checks the run scope.

Requirements:

- Linux (Ubuntu / Debian, Fedora, Arch, CachyOS) or macOS, with an internet connection and `sudo`.
- Devuan is not supported for the Docker, Tailscale and HashiCorp vendor repositories, by the owner's decision of 2026-10-18. Its `/etc/os-release` names only its own release, such as `daedalus`, and no Debian codename, and download.docker.com, pkgs.tailscale.com and apt.releases.hashicorp.com all answer 404 for that name, so none of the three repositories can be added there. The record is entry 10.114 of [docs/regression_ledger.md](../docs/regression_ledger.md).
- On macOS, bash 4 or newer, which macOS does not ship. Apple froze `/bin/bash` at 3.2, the last
  version under the older licence, and the wizard uses two bash 4 constructs. Install one with
  `brew install bash` and the wizard finds it by itself, re-executing into Homebrew's copy. Without
  it the wizard refuses and says so rather than failing later with a misleading error, which is what
  it used to do: it died reporting an unbound variable at a line where nothing was wrong.
- Windows: PowerShell 7+. winget is not needed beforehand: when it is missing, `setup.ps1` installs it first, as step 1 of "What `setup.ps1` does on Windows" above says, which needs an internet connection. WSL (`wsl --install -d Ubuntu`) is optional, used only so `setup.ps1` can install Ansible inside it for later use, and its absence does not stop the rest of the run.

### Manual run

---

Use this only if you prefer to drive Ansible directly. All commands run from [setup/ansible/](ansible/).

#### 1. Install Ansible

Ubuntu, Pop!_OS and Linux Mint. The Ansible PPA publishes only for Ubuntu release names, and Linux Mint's own `add-apt-repository` has no `--update` option, so the update is its own step:

```bash
sudo apt update
```

```bash
sudo apt install -y software-properties-common
```

```bash
sudo add-apt-repository --yes ppa:ansible/ansible
```

```bash
sudo apt update
```

```bash
sudo apt install -y ansible
```

Debian. The PPA has no Debian release, so Ansible comes from Debian's own repository, which on trixie carries ansible-core 2.19:

```bash
sudo apt update
```

```bash
sudo apt install -y ansible
```

Fedora:

```bash
sudo dnf install -y ansible
```

Arch Linux:

```bash
sudo pacman -S --noconfirm ansible
```

macOS:

```bash
brew install ansible
```

Windows: install WSL, open Ubuntu, then follow the Ubuntu / Debian steps above. Ansible does not run natively on
Windows.

```powershell
wsl --install -d Ubuntu
```

##### Arch Linux: enable multilib for Steam

Steam needs the multilib repo. Without it, the playbook skips Steam with a warning.

```bash
sudo sed -i '/^#\[multilib\]/{s/^#//;n;s/^#//}' /etc/pacman.conf
```

```bash
sudo pacman -Sy
```

#### 2. Move into the Ansible directory

```bash
cd setup/ansible
```

#### 3. Install Galaxy collections

```bash
ansible-galaxy collection install -r requirements.yaml
```

#### 4. Configure toggles

Review [group_vars/all.yaml](ansible/group_vars/all.yaml) and the OS-specific files under
[group_vars/](ansible/group_vars/). Set the toggles you want enabled. To override values from a profile, point
Ansible at [profiles/<name>.yaml](ansible/profiles/) at runtime.

#### 5. Run the playbook

The `-K` flag prompts for the sudo password.

Standard run:

```bash
ansible-playbook site.yaml -i localhost, -c local -K
```

Linux Live / USB profile:

```bash
ansible-playbook site.yaml -i localhost, -c local -e "@profiles/linux_live.yaml" -K
```

### Logging

---

Every run writes four log files in your home directory:

| Log file | Contents |
|---|---|
| `~/installation_full.log` | Complete playbook output, phase separators, per-task duration, and an end-of-run grouped summary (installed, already-present, skipped, tolerated failures, failed). A package whose first attempt failed and a retry installed is listed once, under installed, as `docker (after 2 retries)`. A package that failed every attempt stays a failure. |
| `~/installation_errors.log` | Only FAILED tasks and `unreachable` hosts. |
| `~/installation_warnings.log` | Only WARNING-level entries (deprecations, captured stderr, etc.). |
| `~/installation_skipped.log` | Per-item skips with the reason category (toggle disabled, condition not met, ...). A skip that only the operating system decided, such as a Fedora task on Debian, is left out of this file and of `~/installation_full.log`. A skip where a toggle or another choice of yours was false, on a machine the task is written for, is always listed, even when the same condition also tests the operating system. |

All four files are overwritten on each run. Captured stdout / stderr from any single task is truncated after 30 lines
so license dumps and verbose installer chatter don't bloat the log. A truncated block keeps its first and last lines and
up to ten lines between them that report an error (`error:`, `Error:`, `ERROR`, `BUILD FAILED`, `FAILURE:`, `fatal:`,
apt's `E: `), so a failed build still says why.

The terminal shows only what installs, changes or fails: a changed, failed or unreachable task with its reason, a retried
attempt, a `[WARN]` or `[ERROR]` message from the playbook, the task and phase headers above them, and the end-of-run
summary. Tasks that were already done or were skipped are written to `~/installation_full.log` alone, except the skips
for another operating system, which no log keeps. The terminal summary lists only what the run was asked to install,
and says how many items were skipped and that each is listed with its reason in `~/installation_skipped.log`.

#### Configuration file backup

---

On Linux and macOS every run, full or picked-apps, copies each configuration file it may change before it changes it,
without asking. The copy keeps the file's original absolute path below a folder named after the time the run started,
in UTC, so the hour the clocks repeat in autumn cannot give two runs the same folder:

```text
~/.local/state/installation-helper/backup/<YYYY-MM-DDTHH-MM-SSZ>/<original absolute path>
```

`~/.zshenv` of a run started at 13:05:09 UTC on 2026-11-13 is kept as
`~/.local/state/installation-helper/backup/2026-11-13T13-05-09Z/home/<user>/.zshenv`, and `/etc/fstab` as
`.../2026-11-13T13-05-09Z/etc/fstab`. A run whose folder exists already stops before it changes anything. A file the
run creates has nothing to copy. At its end the run compares each file's content, mode, owner and group with what they
were, keeps the copies of the files it changed or removed and deletes the rest, and both the terminal summary and
`~/installation_full.log` list every configuration file it touched, with the backup folder:

```text
═══ CONFIGURATION FILES (2 changed, 1 permissions changed, 1 created, 0 removed) ═══
  changed: /home/<user>/.bashrc
  changed: /home/<user>/.config/environment.d/50-dev.conf
  permissions changed: /home/<user>/.profile
  created: /home/<user>/.config/zsh/.zshenv
  backup of every file changed or removed, as it was before this run: /home/<user>/.local/state/installation-helper/backup/2026-11-13T13-05-09Z
```

"permissions changed" means the content is the same and the mode, owner or group is not. No task forces a mode on a
file or folder in your home directory that exists already, so this line names a change a tool made, and the copy keeps
what it was. The copies and their folders are the run's own records, so they never count as a change in the task
results, and a second run that changes nothing reports nothing changed. A run under `--check` copies and reports
nothing.

A run that stops before its end prints a warning naming the backup folder instead, which then holds every file it
copied. Put a file back with `cp -a`. The files are listed in `ih_config_files` in
[ansible/group_vars/all.yaml](ansible/group_vars/all.yaml), and a role that learns a path only while it runs, the
Konsave profile, the systemd-boot files on the EFI partition and the GRUB EFI folder, backs it up through the same
[ansible/tasks/config_backup.yaml](ansible/tasks/config_backup.yaml) before it writes. A path that is a symbolic link
is kept in the backup as the link itself, and the file it points to is kept under its own absolute path, so the
summary names the link when a tool replaces it with a file and names the file it points to when a tool writes through
it. For the Konsave profile the backup takes every file of both sections of its `conf.yaml`. What konsave does with
them is read from its source, konsave 2.3.0, whose copy code is unchanged since 2.0.2,
https://raw.githubusercontent.com/Prayag2/konsave/v2.3.0/konsave/funcs.py:

1. `konsave -i` copies the export section, the theme, icon and wallpaper files, into `~/.local/share` and the home
   folder, and `konsave -a` copies only the save section, the configuration files.
2. It never deletes a folder. Each file replaces the file of the same name, which konsave removes first, and every
   other file in the folder stays as it was.
3. A top-level entry that is a plain file is copied over the old one in place, so it writes through a symbolic link.
4. A symbolic link with the name of a file inside a folder is removed and replaced by a regular file.
5. Each new file gets the mode your umask gives, and each new folder 0777 less the umask.

A file of the export section that already holds exactly what konsave writes, the same bytes, that mode and your owner
and group, is left out, because konsave cannot change it and the profile carries thousands of icon files. Where an
export file does not exist yet, the summary lists the first folder or file on the way to it that the run created, so
one created folder stands for every file konsave put in it. Not copied: the user and group account files, which
`useradd` and `usermod` on Linux back up themselves as `/etc/passwd-` and the like, and the files packages install
under `/etc`. `e2e/tier1/config_backup_coverage.sh` fails when a task writes a file in a home directory or under
`/etc` that nothing backs up, when the Konsave listing leaves out a file either section of the profile writes, when
the backup loses a link or fails under `--check`, when a task forces a mode in the home directory, and when a task
ends the play before the summary.

#### Watching progress live

---

A task that runs longer than two seconds shows one live status line at the bottom of the terminal, with its running
time, its name and the last line of the tool's own log, rewritten in place every few seconds:

```text
⏳ [00m42s] software_installer : Install a package set one package at a time  ↳ Unpacking ripgrep (14.1.1-1) ...
```

The status line is erased when the task ends and before any other line is printed, so a task that ends ok or skipped
leaves nothing on the terminal. It appears only on a terminal, because only a terminal can erase it, and not when the
output goes to a pipe or a file. `~/installation_full.log` keeps the permanent record in either case:

```text
  ⏳ running: software_installer : Install a package set one package at a time, first attempt without refreshing the package index
  ↳ [00m08s] Unpacking ripgrep (14.1.1-1) ...
  ↳ [06m15s] still working… (log unchanged)
```

A `↳` line is written on every progress change. The `still working… (log unchanged)` line is written every 5 minutes
when the underlying tool stops printing. Three of those in a row is a real stall (network dead, mirror unreachable),
otherwise the install is just slow.

For verbose live output from the underlying tool, open a second terminal and tail the per-tool log directly:

```bash
tail -f /var/log/installation-packages.log
```

The available log files match the running task:

| Task | Log file |
|---|---|
| `Install a package set one package at a time, first attempt without refreshing the package index` (every apt, dnf, pacman, flatpak and snap install, the software set and every role alike) | `/var/log/installation-packages.log` |
| `Retry each package that failed, refreshing the package index first where the manager keeps one` (the retries of the same installs, with each index refresh) | `/var/log/installation-packages.log` |
| `Full system upgrade and autoremove (Debian, via raw)` | `/var/log/installation-apt-upgrade.log` |

Homebrew installs run as the user and write no log file. Their output is in the playbook's own log.

These logs and tables only apply when the playbook runs, which on Windows means the Manual run section above, driven by hand inside WSL. `setup.ps1` never runs the playbook itself, see [docs/regression_ledger.md](../docs/regression_ledger.md). If you do run it that way, the same files live under WSL's filesystem. Tail them from PowerShell with:

```powershell
wsl -d Ubuntu tail -f /var/log/installation-packages.log
```

The heartbeat tick (default 5s) and idle-ping window (default 300s) are tunable:

```bash
DUAL_LOGGER_HEARTBEAT_SEC=10 DUAL_LOGGER_IDLE_PING_SEC=120 ansible-playbook site.yaml -i localhost, -c local -K
```

PowerShell equivalent inside WSL:

```powershell
wsl -d Ubuntu bash -c "DUAL_LOGGER_HEARTBEAT_SEC=10 DUAL_LOGGER_IDLE_PING_SEC=120 ansible-playbook /mnt/d/path/to/setup/ansible/site.yaml -i localhost, -c local -K"
```

`Ctrl+C` interrupts the whole playbook, not a single task. If a specific install is stuck and you want to abort
cleanly, kill the playbook then re-run. Every task uses `creates:` or other idempotency guards and skips finished
work.

#### Troubleshooting log errors

---

If the playbook fails with:

```text
FATAL: Cannot open log files in /home/<you>: ...
```

First check that your user has write access to the home directory. If you genuinely need to run without file logging,
set the following in [group_vars/all.yaml](ansible/group_vars/all.yaml):

```yaml
allow_callback_failure: true
```

Or pass it inline for a single run:

```bash
ansible-playbook site.yaml -i localhost, -c local -K --extra-vars "allow_callback_failure=true"
```

### Surgical re-runs with tags

---

The playbook supports tag-based partial runs. After a failure, you can re-run only the failed subsystem instead of
the full 30 to 50 minute playbook. Full taxonomy in [setup/ansible/tags.md](ansible/tags.md).

Examples:

```bash
ansible-playbook site.yaml --tags docker -i localhost, -c local -K
```

```bash
ansible-playbook site.yaml --tags fvm,nvm -i localhost, -c local -K
```

List every available tag:

```bash
ansible-playbook --list-tags site.yaml -i localhost, -c local
```

### Desktop environments (Linux)

---

The file [group_vars/linux.yaml](ansible/group_vars/linux.yaml) separates install from configure so you can theme a
pre-installed DE (Fedora KDE Spin, etc.) without reinstalling it:

- `install_kde_plasma: true` installs KDE via the system package manager.
- `configure_kde_plasma: true` applies themes, widgets, and shortcuts.
- Equivalent toggles exist for GNOME: `install_gnome`, `configure_gnome`.

#### Konsave profile management (KDE)

---

Save the current KDE Plasma configuration:

```bash
konsave -s lukk_desktop_profile
```

Export to `lukk_desktop_profile.knsv`:

```bash
konsave -e lukk_desktop_profile
```

Re-exporting to an existing file requires `-f`, otherwise konsave refuses to overwrite:

```bash
konsave -e lukk_desktop_profile -f
```

Import a profile:

```bash
konsave -i config/lukk_desktop_profile.knsv
```

Apply it:

```bash
konsave -a lukk_desktop_profile
```

Applying a profile replaces the config files in its manifest, it does not merge them. Anything you had
set in one of those files is gone afterwards, with no warning and no backup, which is how a machine
configured never to lock its screen quietly went back to Plasma's five minute default. The screen
locker and session manager settings were removed from the shipped profile on 2026-08-28 for exactly
that reason. If you re-export your own profile, check what `conf.yaml` inside the `.knsv` lists before
committing it. Importing a profile with `konsave -i` also copies the themes, icons and wallpapers of its export
section over the files of the same name. Run by hand, neither command keeps a copy. When the playbook applies the
profile it backs up every file of both sections first, as "Configuration file backup" above describes. konsave reports its own errors as a `Konsave: ` line and still exits 0, so the playbook fails the run on any such line that is not one of its progress lines, rather than passing with a profile half applied. `konsave -i` also refuses a profile whose name it has stored already, with `Konsave: A profile with this name already exists` and exit 0, so on every run after the first the playbook backs up the copy stored in `~/.config/konsave/profiles/lukk_desktop_profile`, a profile of that name you saved with `konsave -s` included, removes it with `konsave -r lukk_desktop_profile` and imports the profile fresh. Until 2026-11-14 a second run applied the stored copy and never copied the export section again.

#### Wi-Fi power saving follows the power profile

---

Power Save in the Plasma power switch turns Wi-Fi power saving on, Balanced and Performance turn it off. A systemd service listens for profile changes, and a NetworkManager dispatcher script applies the setting again after each Wi-Fi connect. The playbook does not install this, it is a manual step.

It needs:

- `power-profiles-daemon`, which holds the active profile.
- NetworkManager, which runs the dispatcher script.
- systemd, and Bash at `/usr/bin/bash`.
- The commands `busctl`, `gdbus` and `iw`. The script stops with an error when one of them is missing.

The three files are in [scripts/wifi-follow-power-profile/](scripts/wifi-follow-power-profile/). Run the install commands from the repository root.

Install the script:

```bash
sudo install -m 755 setup/scripts/wifi-follow-power-profile/wifi-follow-power-profile /usr/local/bin/
```

Install the service:

```bash
sudo install -m 644 setup/scripts/wifi-follow-power-profile/wifi-follow-power-profile.service /etc/systemd/system/
```

Install the dispatcher script:

```bash
sudo install -m 755 setup/scripts/wifi-follow-power-profile/90-wifi-power-profile /etc/NetworkManager/dispatcher.d/
```

Load the new service:

```bash
sudo systemctl daemon-reload
```

Start it now and at every boot:

```bash
sudo systemctl enable --now wifi-follow-power-profile.service
```

To check it, find the name of the Wi-Fi interface:

```bash
iw dev
```

Read the setting, with your interface name in place of `wlan0`, then switch the profile and read it again:

```bash
iw dev wlan0 get power_save
```

Read what the service did since boot:

```bash
journalctl -b -u wifi-follow-power-profile.service
```

To undo it, stop the service:

```bash
sudo systemctl disable --now wifi-follow-power-profile.service
```

Remove the three files:

```bash
sudo rm /usr/local/bin/wifi-follow-power-profile /etc/systemd/system/wifi-follow-power-profile.service /etc/NetworkManager/dispatcher.d/90-wifi-power-profile
```

Make systemd forget the service:

```bash
sudo systemctl daemon-reload
```

### Complex roles

---

Some installations cannot be abstracted through a single package manager and have their own role:

- [ai_tools](ansible/roles/ai_tools/): npm and Go binaries (Claude Code, OpenCode, OpenSpec, Cowork Service) plus
  Claude Desktop per platform.
- [sdk_manager](ansible/roles/sdk_manager/): Pyenv, NVM, SDKMAN, FVM, Android SDK, Dart.
- [linux_crypto_hardware](ansible/roles/linux_crypto_hardware/): udev rules for Trezor and Ledger.
- [waydroid](ansible/roles/waydroid/): kernel parameters and custom GDM files for the Wayland container.
- [system_core](ansible/roles/system_core/): system upgrade, tmpfs, GRUB timeout, RTC fix, locale.
- [virtualization_config](ansible/roles/virtualization_config/): QEMU/KVM, virt-manager, and virtiofsd on Linux.
  Auto-installs `spice-vdagent` inside a VM guest. macOS gets UTM (Apple Virtualization) and VirtualBox from Homebrew casks. Windows uses VirtualBox via winget, installed natively by [setup/windows/](windows/), not by this Ansible role. VMware Workstation Player auto-install is currently broken (Broadcom moved the download behind a portal login), install manually or use VirtualBox.

### Non-standard installation methods

---

The entries below do not come from the default package manager for the OS. Each uses a custom path because of
packaging limits or a missing official distro package. Authoritative mappings live in
[ansible/vars/](ansible/vars/); these tables are illustrative, not exhaustive.

#### AI tools

---

Source role: [roles/ai_tools/](ansible/roles/ai_tools/).

| Software | Ubuntu / Debian | Arch | Fedora | macOS | Windows |
|---|---|---|---|---|---|
| **Claude Code CLI** | `npm install -g @anthropic-ai/claude-code` | same | same | same | same |
| **Claude Desktop** | on by default, `sudo apt-get install -y claude-desktop` from Anthropic's own apt repository | on by default, AUR `claude-desktop` through `paru`, which compiles nothing: it downloads Anthropic's own `.deb`, checks its pinned SHA-256 and unpacks it | not installed, the vendor does not support Fedora | `brew install --cask claude` | `winget install -e --id Anthropic.Claude`, installed natively by [setup/windows/](windows/), the `ai_tools` role's Windows task file for it can never run |
| **Claude Cowork** | Build from source via `go` and `make install` | same | same | same | not available |
| **OpenCode** | `npm install -g @opencode/cli`, after `npm uninstall -g opencode-ai` removes that older package, which claims the same `opencode` command | same | same | same | same |
| **Kilo Code CLI** | `npm install -g @kilocode/cli`, the `kilo` command | same | same | same | same |
| **OpenSpec** | `npm install -g @fission-ai/openspec` | same | same | same | same |
| **Codex CLI** | `npm install -g @openai/codex` | same | same | same | same |
| **Grok CLI** | `npm install -g @xai-official/grok` | same | same | same | same |
| **ChatGPT desktop** | no official Linux build | no official Linux build | no official Linux build | `brew install --cask chatgpt` | `winget install -e --id 9PLM9XGG6VKS --source msstore` |
| **OpenCode desktop** | version 2 from the vendor `.deb`, see URL-based package installs below | `paru -S opencode-desktop-bin` | version 2 from the vendor `.rpm`, see URL-based package installs below | `brew install --cask opencode-desktop` | version 2 from the vendor installer, `setup/windows/WindowsCustomInstalls.ps1` runs it with `/S` |

#### Virtualization tools

---

| Software | Ubuntu / Debian | Arch | Fedora | macOS | Windows |
|---|---|---|---|---|---|
| **QEMU/KVM + virt-manager** | `sudo apt-get install -y qemu-kvm libvirt-daemon-system virt-manager virtinst bridge-utils virtiofsd` | `sudo pacman -S --needed virt-manager qemu-full libvirt dnsmasq nftables bridge-utils virtiofsd` | `sudo dnf install -y qemu-kvm libvirt virt-manager virt-install bridge-utils virtiofsd` | not available | not available |
| **UTM** | not available | not available | not available | `brew install --cask utm` | not available |
| **VirtualBox** | not available | not available | not available | `brew install --cask virtualbox` | `winget install -e --id Oracle.VirtualBox` |
| **VMware** | not available | not available | not available | not available, the `vmware-fusion` cask no longer exists | `choco install vmware-workstation-player -y` |
| **Docker** | `sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin` (repo first) | `sudo pacman -S --needed docker` | `sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin` (repo first) | `brew install --cask docker-desktop` | `winget install -e --id Docker.DockerDesktop` |

#### SDK managers

---

Source role: [roles/sdk_manager/](ansible/roles/sdk_manager/).

| Software | Ubuntu / Debian | Arch | Fedora | macOS | Windows |
|---|---|---|---|---|---|
| **NVM** | `curl -fsSL -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.4/install.sh \| bash` | same | same | same | `choco install nvm` (nvm-windows), then `nvm install lts` and `nvm use lts` |
| **Pyenv** | `curl -fsSL https://pyenv.run \| bash` | same | same | same | no Pyenv equivalent, installs a single interpreter instead, `winget install -e --id Python.Python.3.11`, kept in sync with `default_python` |
| **SDKMAN** | `curl -fsSL https://get.sdkman.io \| bash` | same | same | same | not available, Java itself installs through [setup/windows/](windows/) directly, four Temurin builds plus a discovered `JAVA_HOME` |
| **Dart SDK** | `sudo apt-get install -y dart` | `sudo pacman -S --needed dart` | `sudo dnf install -y dart` | `brew install dart` | manual from [dart.dev](https://dart.dev/get-dart) |
| **FVM (Flutter)** | `curl -fsSL https://fvm.app/install.sh \| bash` | same | same | same | `choco install fvm`, then `fvm install <channel>` and `fvm global <channel>`, channel pinned by `flutter_channel` in `pinned_values.toml` |
| **Android SDK** | `sdkmanager "platform-tools" "build-tools;35.0.0"` after the cmdline-tools zip is unpacked | same | same | same | `winget install -e --id Google.AndroidStudio` |

#### URL-based package installs

---

Source role: [roles/software_installer/](ansible/roles/software_installer/). These entries use direct download URLs
(via the `url:` field on a software mapping, dispatched by the `apt_url` and `dnf_url` managers) because no official
distro package exists or the repo version is too old. Pinned versions and URL templates live in
[pinned_values.toml](pinned_values/pinned_values.toml).

| Software | Ubuntu / Debian | Arch | Fedora |
|---|---|---|---|
| **Minikube** | `curl -fsSLo /tmp/minikube.deb https://github.com/kubernetes/minikube/releases/download/v1.38.1/minikube_1.38.1-0_amd64.deb && sudo apt-get install -y /tmp/minikube.deb` | `sudo pacman -S --needed minikube` | `sudo dnf install -y https://github.com/kubernetes/minikube/releases/download/v1.38.1/minikube-1.38.1-0.x86_64.rpm` |
| **Balena Etcher** | `curl -fsSLo /tmp/balena-etcher.deb https://github.com/balena-io/etcher/releases/download/v2.1.6/balena-etcher_2.1.6_amd64.deb && sudo apt-get install -y /tmp/balena-etcher.deb` | not installed, the AUR package conflicts with nodejs | `sudo dnf install -y https://github.com/balena-io/etcher/releases/download/v2.1.6/balena-etcher-2.1.6-1.x86_64.rpm` |
| **Veracrypt** | `curl -fsSLo /tmp/veracrypt.deb https://launchpad.net/veracrypt/trunk/1.26.24/+download/veracrypt-1.26.24-Ubuntu-24.04-amd64.deb && sudo apt-get install -y /tmp/veracrypt.deb` | `sudo pacman -S --needed veracrypt` | `sudo dnf install -y https://launchpad.net/veracrypt/trunk/1.26.24/+download/veracrypt-1.26.24-CentOS-8-x86_64.rpm` |
| **TeamViewer** | `curl -fsSLo /tmp/teamviewer.deb https://download.teamviewer.com/download/linux/teamviewer_amd64.deb && sudo apt-get install -y /tmp/teamviewer.deb` | `paru -S teamviewer` | `sudo dnf install -y https://download.teamviewer.com/download/linux/teamviewer.x86_64.rpm` |
| **OpenCode desktop** | `curl -fsSLo /tmp/opencode-desktop.deb https://opencode.ai/files/bin/2.0.29/opencode-desktop-linux-amd64.deb && sudo apt-get install -y /tmp/opencode-desktop.deb` | `paru -S opencode-desktop-bin` | `sudo dnf install -y https://opencode.ai/files/bin/2.0.29/opencode-desktop-linux-x86_64.rpm` |
| **AppImageLauncher** | `curl -fsSLo /tmp/appimagelauncher.deb https://github.com/TheAssassin/AppImageLauncher/releases/download/v2.2.0/appimagelauncher_2.2.0-travis995.0f91801.bionic_amd64.deb && sudo apt-get install -y /tmp/appimagelauncher.deb` | `paru -S appimagelauncher` | `curl -fsSLo /tmp/appimagelauncher.rpm https://github.com/TheAssassin/AppImageLauncher/releases/download/v2.2.0/appimagelauncher-2.2.0-travis995.0f91801.x86_64.rpm && sudo rpm --install --nodigest /tmp/appimagelauncher.rpm` |
| **Chrome** | `sudo apt-get install -y google-chrome-stable` (repo first) | `paru -S google-chrome` | `sudo dnf install -y google-chrome-stable` (repo first) |
| **Brave** | `sudo apt-get install -y brave-browser` (repo first) | `paru -S brave-bin` | `sudo dnf install -y brave-browser` (repo first) |
| **VS Code** | `sudo apt-get install -y code` (repo first) | `paru -S visual-studio-code-bin` | `sudo dnf install -y code` (repo first) |
| **Sublime Text** | `sudo apt-get install -y sublime-text` (repo first) | `paru -S sublime-text-4` | `sudo dnf install -y sublime-text` (repo first) |
| **kubectl** | `sudo apt-get install -y kubectl` (repo first, minor pinned in `pinned_values.toml`) | `sudo pacman -S --needed kubectl` | `sudo dnf install -y kubectl` (repo first) |
| **Helm** | `sudo apt-get install -y helm` (repo first) | `sudo pacman -S --needed helm` | `sudo dnf install -y helm` |
| **Terraform** | `sudo apt-get install -y terraform` (repo first) | `sudo pacman -S --needed terraform` | `sudo dnf install -y terraform` (repo first) |
| **GitHub CLI (gh)** | `sudo apt-get install -y gh` (repo first) | `sudo pacman -S --needed github-cli` | `sudo dnf install -y gh` |
| **Syncthing** | `sudo apt-get install -y syncthing` (repo first) | `sudo pacman -S --needed syncthing` | `sudo dnf install -y syncthing` |
| **Tailscale** | `sudo apt-get install -y tailscale` (repo first) | `sudo pacman -S --needed tailscale` | `sudo dnf install -y tailscale` (repo first) |
| **Docker** | `sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin` (repo first) | `sudo pacman -S --needed docker` | `sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin` (repo first) |

Repo keyrings, GPG keys, and `*.repo` and `*.list` files are provisioned automatically by
[debian_repos.yaml](ansible/roles/software_installer/tasks/debian_repos.yaml) and
[fedora_repos.yaml](ansible/roles/software_installer/tasks/fedora_repos.yaml) before the batched apt / dnf install
runs.

#### Download integrity (optional)

---

The `[checksums]` table in [pinned_values.toml](pinned_values/pinned_values.toml) holds the download verification
keys, injected into Ansible as `download_checksums` by the vars plugin. To enforce sha256 verification on `get_url`
tasks (e.g. AppImage downloads, custom DMG / EXE installers), add an entry:

```toml
[checksums]
jetbrains_toolbox = "sha256:0123abcd..."
gputest = "sha256:..."
gridcoin_macos = "sha256:..."
gridcoin_flatpak = "sha256:..."
```

Leaving an entry absent disables checksum enforcement for that download (Ansible uses `omit`).

#### Crypto hardware

---

Source role: [roles/linux_crypto_hardware/](ansible/roles/linux_crypto_hardware/).

| Software | Ubuntu / Debian | Arch | Fedora |
|---|---|---|---|
| **Ledger udev rules** | `wget` script from LedgerHQ GitHub | same | same |
| **Trezor udev rules** | Official `.deb` from trezor.io | AUR: `trezor-udev` | Direct rules file from trezor.io + `udevadm reload` |
| **boot-repair** | PPA `yannubuntu/boot-repair` then apt (via `system_core`) | not available; use `grub-install` from base `grub` package | `grubby` (default Fedora GRUB management CLI) |

### Installing without the playbook, from a generated manifest

Three files under [manifests](manifests) hold the same software set the playbook would install, in
the format each vendor's own tool understands. They exist for the case where you want the
applications on a machine without running Ansible at all: a work laptop you do not control, a
machine you are only borrowing, or a Windows box where you want the packages and none of the system
settings.

macOS, every formula and cask the playbook would install:

```bash
brew bundle install --file setup/manifests/Brewfile
```

Windows, the winget half, from an elevated shell:

```powershell
winget configure -f setup\manifests\configuration.winget --accept-configuration-agreements --disable-interactivity
```

Windows, the seven applications winget cannot serve, also elevated:

```powershell
choco install setup\manifests\packages.config -y --no-progress
```

They are generated, never edited by hand:

```bash
python3 setup/manifests/generate.py
```

```powershell
python setup/manifests/generate.py
```

Change a toggle or a mapping and the gate fails until you regenerate, which is `e2e/tier1/manifests.sh`
comparing the committed files against what the generator produces now. That check runs in the tier 1
gate, so it is also the first job of every continuous integration sweep.

What they cannot do, stated plainly, because a package list is not a configuration tool. No version
is pinned, and the reasoning is at the top of the generator. Nothing that arrives through SDKMAN,
Pyenv, NVM, FVM, the Android SDK or npm is there, which is every language runtime and every command
line tool the `sdk_manager` and `ai_tools` roles install. Neither are the applications the playbook
fetches directly from a vendor. And none of the system configuration is: no WSL, no Hyper-V, no
shell setup, no environment variables, no groups, no services, no desktop environment.

---

### After the install: record the machine for agents

The playbook configures a machine and then forgets it. An agent that later changes disks, boot, drivers, audio or
system packages on that machine has nothing to read, so it guesses. Fix that once, as the last step of a first install
and again after any large change:

1. Open any agent (Claude Code, Codex, OpenCode, Kilo Code or GitHub Copilot) in your home directory.
2. Paste [bootstrap_machine_prompt.md](bootstrap_machine_prompt.md) into the session, or tell the agent to read it and
   follow it. It asks you a short numbered list first (projects folder, disks that must never be touched, backups), then
   discovers the machine read-only. It never runs `sudo` and lists every command that needs root for you to run.
3. The result is `MACHINE.md` in `~/.config/agents/` on Linux and macOS, or `%USERPROFILE%\.config\agents\` on Windows,
   built from the template [MACHINE.md.example](MACHINE.md.example). The file is not loaded into every session. The
   prompt ends by asking whether to add one line to your global instruction file that makes an agent read it only when
   a task touches the machine itself.

The projects folder it asks about is the one this playbook already created and exported: `projects_dir` in
[ansible/group_vars/all.yaml](ansible/group_vars/all.yaml), `~/Projects` on Linux and macOS and
`%USERPROFILE%\Projects` on Windows, available to every shell as `PROJECTS_DIR`. Give the prompt that answer.

---

### Docs map

---

| Doc | What's in it |
| --- | --- |
| [../README.md](../README.md) | Project overview, quick start, repo structure |
| [configuration.md](configuration.md) | Toggle reference per OS |
| [software.md](software.md) | Full per-OS software catalogue with install methods |
| [../docs/tool_usage.md](../docs/tool_usage.md) | How to use the installed tools that are not self-explanatory |
| [version_sources.md](version_sources.md) | Where to look up the latest version for every pinned package |
| [bootstrap_machine_prompt.md](bootstrap_machine_prompt.md) | Prompt that makes an agent discover this machine read-only and write `MACHINE.md` |
| [MACHINE.md.example](MACHINE.md.example) | Template that prompt fills in, kept under the name of the file it produces |
| [ansible/tags.md](ansible/tags.md) | Ansible `--tags` taxonomy for surgical partial runs |
| [ansible/ansible_architecture.md](ansible/ansible_architecture.md) | How the playbook is put together, how a toggle becomes a package, the package manager order per OS, and the ansible-core deserialization workaround |
| [../docs/AGENT_TOOLING.md](../docs/AGENT_TOOLING.md) | Agent-standards, OpenSpec, per-agent integration notes |
| [../docs/MCP_SETUP.md](../docs/MCP_SETUP.md) | MCP server setup for the six servers this project declares |
