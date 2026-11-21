# End-to-end harness

> Runs the real playbook against real distributions in containers and asserts the state it produced, so a regression is caught before it reaches a machine you care about.

---

### Why this exists

Every entry in [docs/regression_ledger.md](../docs/regression_ledger.md) reached a real machine because nothing ran the playbook end to end before it shipped. A syntax check cannot tell you that a group name does not exist on Arch, and reading a diff cannot tell you that a toggle installs nothing. Both of those had happened before this directory existed.

The harness answers one question per tier, cheapest first.

| Tier | Question | Cost | Needs |
|---|---|---|---|
| 1 | Does the working tree contradict itself? | 3 minutes 39 seconds, measured on Linux on 2026-10-15 | Docker |
| 2 | Do the package names still exist upstream? | 7 minutes 57 seconds, measured on Linux on 2026-10-15 | Docker and network, and a `gh` login for winget |
| 3 | Does the playbook actually produce the right machine? | 90 minutes to 5 hours by declared ceiling | Docker |

Tier 1 is the pre-commit gate. Tier 3 is what catches the bugs that matter, and it is slow because installing software is slow.

Every tier runs inside the gate container, and nothing in this directory runs on the machine that starts it. Docker is the only thing the host needs.

---

### Quick start

Run the gate. This is the one to run after any change to the playbook or the wizard. The same command works from a Linux shell, from Git Bash with Docker Desktop running, and from WSL when Docker Desktop has integration enabled for it.

```bash
bash e2e/run.sh
```

From a PowerShell prompt, the same gate through WSL:

```powershell
wsl -d Ubuntu bash -c "cd /mnt/d/Development/projekty-IT/InstallationHelper && bash e2e/run.sh"
```

The path of one run:

```text
your shell                         gate container (e2e/gate/Dockerfile)
----------                         ------------------------------------
bash e2e/run.sh --tier N
  lib/gate.sh: docker build  --->  image, every tool pinned
  lib/gate.sh: docker run    --->  entrypoint.sh, as root: joins the Docker socket's group
     -v <repo>:/source:ro            drops to the user "gate"
     -v <repo>/e2e/runs              copies /source to /repo, without e2e/runs
     -v docker.sock                  sets the gate switch
                                     bash /repo/e2e/run.sh --tier N
                                       tier 1: the checks, against /repo
                                       tier 2: probe containers beside the gate
                                       tier 3: scenario containers beside the gate, only on a
                                               GitHub-hosted runner
  exit status  <-------------------  the run's own status
  e2e/runs/    <-------------------  the only thing written back
```

The image carries everything a check calls: Python, ansible-core and the collections in `setup/ansible/requirements.yaml`, ShellCheck, PowerShell 7 and Pester 5, yamllint, ansible-lint, Node, git, gh and the Docker client. Every version is pinned in `setup/pinned_values/pinned_values.toml` or by digest in the Dockerfile, and [gate/provision.sh](gate/provision.sh) refuses a download whose SHA-256 does not match. So no check skips for a missing tool and the tally is the same from every shell. The one skip left is a toggle coverage assertion the gate reports on purpose. `run.sh` rebuilds the image before every run, which takes a second when nothing changed and about a minute from nothing.

Every check refuses to run outside the gate container. Started directly, `bash e2e/tier1/<check>.sh` prints `REFUSED` and runs nothing, because [lib/common.sh](lib/common.sh) asks for the gate switch before anything else: the variable `E2E_INSIDE_GATE_CONTAINER=1` and the marker file `/etc/installationhelper-e2e-gate`, both of them, which only the gate's own entry point and build set. `run.sh` and `tier3/container.sh` are the two entry points that move themselves into the gate instead of refusing, through [lib/gate.sh](lib/gate.sh). Started inside some other container, they refuse too, because a host path read from inside a container names nothing the daemon can mount.

Start the gate from the main checkout or from a full clone, never from a linked worktree made with `git worktree add`. A linked worktree's `.git` is a file pointing at `.git/worktrees/<name>` inside the main checkout, which is outside the folder the gate mounts, so every check that runs `git ls-files` would fail with `fatal: not a git repository` (docs/regression_ledger.md 10.231). So both entry points, `run.sh` and `tier3/container.sh`, refuse such a tree before they lend a GitHub token, build the image or start any container: `gate_refuse_linked_worktree` in [lib/gate.sh](lib/gate.sh), which `gate_lend_github_token` and `gate_enter` ask first, finds a `.git` that is a file rather than a folder at the repository root, prints `REFUSED: the gate cannot run from a git worktree`, names the folder, says to run it from the main checkout or a full clone, and exits 2. `bash e2e/run.sh --help` still prints the usage from a worktree, because it answers before the gate library is asked anything. [tier1/linked_worktree_refusal.sh](tier1/linked_worktree_refusal.sh) starts every route from a scratch worktree and fails the gate if one is not refused. To test a change apart from the working tree, clone the repository into a scratch folder, apply the change there and run the gate from that clone.

Tier 2 starts the same way:

```bash
bash e2e/run.sh --tier 2
```

### Tier 3 runs only on a GitHub-hosted runner

A tier 3 scenario container is privileged, and privileged means no user namespace, so it shares the kernel of whatever machine runs the Docker daemon. Run on the owner's computer, scenario containers changed the owner's own kernel: the binary format table, udev, and the units that act on both, recorded as entries 10.126 to 10.129 of [../docs/regression_ledger.md](../docs/regression_ledger.md). The owner's decision 76 is that nothing may change his computer, and his decision 79 is that tier 3 runs on a GitHub-hosted runner and nowhere else. No other virtual machine qualifies, a local one made for the purpose, WSL 2 and Docker Desktop alike.

[lib/throwaway_machine.sh](lib/throwaway_machine.sh) decides, from inside the gate container, before any scenario container starts. A GitHub-hosted runner is one where `GITHUB_ACTIONS=true`, `RUNNER_OS=Linux` and `RUNNER_ENVIRONMENT=github-hosted` are all set. The runner sets all three for every step. A self-hosted runner reports `self-hosted` and does not qualify. [lib/gate.sh](lib/gate.sh) hands those three variables to the gate container when they are set. Nothing else is asked. A GitHub-hosted runner is itself a virtual machine, so asking the machine whether it is one would only open a second route.

Anywhere else, `run.sh --tier 3`, `run.sh --tier all` and `tier3/container.sh` print `REFUSED`, show what the machine answered, name the commands below and exit 2. The launcher asks first, in a short foreground gate container, so a `--queue` run is refused on the terminal and nothing is queued. `run.sh` and `container.sh` ask again inside the gate, so no route around the launcher reaches a scenario container. `container.sh --collect` starts nothing and is not refused. There is no override. [tier1/throwaway_machine_only.sh](tier1/throwaway_machine_only.sh) fails the gate when any part of the refusal is removed or weakened.

From the owner's computer, dispatch the run to a GitHub-hosted runner. One distribution, the defaults configuration:

```bash
gh workflow run e2e-manual.yaml -f target_platform=debian -f software_mode=defaults
```

One named scenario on one distribution, which also runs stage 1 and the macOS and Windows jobs of stage 3:

```bash
gh workflow run e2e-matrix.yml -f scenario=idempotency -f distro=debian
```

Every scenario on every distribution:

```bash
gh workflow run e2e-matrix.yml
```

On a GitHub-hosted runner the workflows run the tier 3 commands in the rest of this document for you. Anywhere else those commands exit 2 with the refusal above.

Tier 2 reads winget manifests through `gh` when no winget can run, and the gate container has no `gh` login of its own. For tier 2 only, the launcher lends it yours: it writes the token to a temporary file only you can read, mounts that file read-only, and the entry point reads it into `GH_TOKEN` for its own processes. The token is never in the container's settings, so `docker inspect` cannot show it, and never on a command line. The launcher deletes the file when the run ends, or for a `--queue` run as soon as the container reports it has read it. Without a `gh` login the three winget assertions report SKIP.

Nothing has to be prefixed or exported from Git Bash. Under MSYS the shell rewrites any argument that looks like an absolute POSIX path before a Windows executable sees it, which turns `-v /sys/fs/cgroup:/sys/fs/cgroup:rw` into `mkdir C:\Program Files\Git\sys: Access is denied` and `-w /work/setup/ansible` into `Cwd must be an absolute path`. So [lib/host.sh](lib/host.sh) wraps `docker` in a function that disables the rewriting for the whole command, and every argument that names a location on this machine, rather than one inside a container, goes through its `host_path` helper and comes out as a Windows path. That covers the harness. If you ever call `docker` yourself from Git Bash, prefix `MSYS_NO_PATHCONV=1` and pass every host path through `cygpath -w`.

See what scenarios exist and what each covers.

```bash
bash e2e/run.sh --list
```

The commands below are what a GitHub-hosted runner runs, and the workflows run them for you. The cheapest container scenario that installs anything is defaults. There is no fast one: defaults carries a 180 minute ceiling, which is the honest cost of proving anything inside a container, and it is the configuration a user actually gets. Anywhere but a GitHub-hosted runner every command in this block exits 2 with the refusal above.

```bash
bash e2e/run.sh --tier 3 --scenario defaults
```

Run it on a different distribution.

```bash
bash e2e/run.sh --tier 3 --scenario defaults --os debian
```

Run every scenario, sequentially. Budget most of a day.

```bash
bash e2e/run.sh --tier 3 --scenario all
```

---

### CI matrix sweep vs single platform runs

The nine scenarios above cross six Linux distributions, which is 54 combinations. Nobody runs all 54 on one machine, so the harness is split across two places that prove different things.

[.github/workflows/e2e-matrix.yml](../.github/workflows/e2e-matrix.yml) runs the full sweep: every scenario against every distribution, dispatch-only, on GitHub's own standard runners. Public repositories get those for free, and each cell is an isolated virtual machine with its own 4 processors, 16 GB of memory and 14 GB of free disk, so 54 jobs do not contend with each other for host resources the way `--jobs` on a local machine does. Those 54 are 54 separate jobs rather than one matrix, each calling [.github/workflows/e2e-linux-cell.yml](../.github/workflows/e2e-linux-cell.yml), because GitHub's run graph collapses a matrix into a single node that names neither the distribution nor the scenario. It calls the exact same harness this document describes, one `e2e/run.sh --tier 3 --scenario <name> --os <distro>` per cell, so nothing about the harness itself is different in CI.

Runs of the single platform workflow, `e2e-manual.yaml`, and of the sweep narrowed to one scenario and one distribution stay scoped to one scenario on one platform or distribution at a time. That is the right shape for developing a change: feedback on the distribution and scenario a change actually touches, without waiting on the others. A tier 3 run happens only on a GitHub-hosted runner, so the scoped run and the broad one are both dispatched.

What each side proves, and does not:

| | Proves | Does not prove |
|---|---|---|
| CI matrix sweep | The full cross product passes on GitHub's own infrastructure, including a distro/scenario pairing nobody happened to run locally | Correctness on the hardware you actually deploy to. A hosted runner's disk, memory and privileged-container behaviour differ from a personal Docker Desktop or WSL setup, and the sweep has not been observed to catch a defect that a local run would have missed, because it has not run yet |
| Single platform run | The harness works on a GitHub-hosted runner for the one scenario and distribution you are actively changing | The other combinations still pass, unless you run them too |

Dispatch the sweep from the Actions tab, or narrow it to one scenario or one distribution from the same form.

```bash
gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=debian
```

Run everything.

```bash
gh workflow run e2e-matrix.yml -f scenario=all -f distro=all
```

#### Nothing starts on its own

Every workflow file in [.github/workflows/](../.github/workflows/) is dispatch-only or call-only, deliberately. [.github/workflows/e2e-manual.yaml](../.github/workflows/e2e-manual.yaml) states the rule in its own header: "No workflow in this repository may start on push or on any other automatic event: every run here is a deliberate, explicit action by whoever clicks 'Run workflow', exactly the same decision as running setup/setup.sh or setup/setup.ps1 by hand, just on a throwaway runner or throwaway container instead of a real machine."

So choosing between the two workflows is a decision you make, not one the repository makes for you. Reach for the single platform workflow when the change touches one operating system, which is most changes. Reach for the sweep when the change is broad enough that one distribution cannot answer for the rest. An earlier version of the agent instructions described the local tiers at length and mentioned the dispatch workflows twice in passing, and an agent reading it concluded a sweep was the only thing on offer and dispatched one for a Linux change.

#### One operating system

[.github/workflows/e2e-manual.yaml](../.github/workflows/e2e-manual.yaml), named "E2E - single platform" in the Actions tab, takes one `target_platform` and runs that and nothing else. Its platform jobs are gated on the plan job's `run_linux`, `run_macos` and `run_windows` outputs, so the platforms you did not ask for never start.

```bash
gh workflow run e2e-manual.yaml -f target_platform=debian
```

`arch`, `debian`, `ubuntu`, `fedora`, `cachyos` and `popos` never touch the runner itself. Each one builds the gate image and runs `e2e/run.sh --tier 3` against a systemd container built from `e2e/tier3/<distro>.Dockerfile`, so a Linux dispatch is the only way to run that harness at all. `macos` and `windows` have no container to run in, so they run the real wizard directly on the runner, `setup/setup.sh` on `macos-26` and `setup/setup.ps1` on `windows-latest`. Before the Windows wizard, the `windows-wizard` job runs the Windows unit tests, the same step as the sweep's stage 1 job "Windows unit tests", and a failed test stops the job before anything is installed. The workflow's own header explains the rest, including why both of those jobs are always non-interactive and what a hosted Windows runner's disabled User Account Control does to `Assert-NotAdmin`.

Eight inputs, and one of them is a trap. `skip_system_upgrade` defaults to true, so a dispatch that leaves it alone never runs the system upgrade `setup.sh` performs before Ansible starts. Turn it back on when that upgrade is the part you changed:

```bash
gh workflow run e2e-manual.yaml -f target_platform=debian -f skip_system_upgrade=false
```

| Input | Default | What it does |
|---|---|---|
| `target_platform` | `arch` | `arch`, `debian`, `ubuntu`, `fedora`, `cachyos`, `popos`, `macos` or `windows` |
| `desktop_environment` | `skip` | `skip`, `kde` or `gnome`. Anything but `skip` is refused on `macos` and `windows` |
| `desktop_action` | `full` | `full`, `install` or `configure`, read only when `desktop_environment` is not `skip` |
| `software_mode` | `unset` | `unset`, `defaults`, `all` or `none`. `unset` passes no flag at all, leaving the `group_vars` toggles as they are |
| `profile_name` | empty | a file under `setup/ansible/profiles/`, without the extension. Refused alongside `software_mode` on Linux and macOS, a documented no-op on Windows |
| `enable_keys` | empty | comma-separated toggle keys forced on. A key in neither `group_vars/all.yaml` nor `group_vars/linux.yaml` fails the job rather than being quietly ignored |
| `disable_keys` | empty | comma-separated toggle keys forced off, applied after `enable_keys`, so a key named in both ends up off |
| `skip_system_upgrade` | `true` | see above |

#### The whole sweep

[.github/workflows/e2e-matrix.yml](../.github/workflows/e2e-matrix.yml) is three gated stages, cheapest first, and it costs hours rather than minutes. Its inputs default to `start_from_stage: stage-1`, `scenario: all` and `distro: all`, so a dispatch with nothing filled in is the whole sweep:

```bash
gh workflow run e2e-matrix.yml
```

Three things about it are not visible on the dispatch form:

1. `distro` narrows stage 2 and only stage 2. The macOS and Windows jobs live in stage 3, and no value of `distro` reaches them. A dispatch with a `scenario` and a `distro` therefore runs stage 1, that one stage 2 cell, and stage 3.
2. A stage skipped by `start_from_stage` counts as passed, so the stage after it still runs. Starting at stage 3 does not require stage 1 and stage 2 to have run in the same dispatch.
3. Its concurrency group, `e2e-matrix-sweep`, does not cancel, so a second dispatch queues behind a sweep that is still open instead of replacing it. A run sitting at `pending` with no jobs of its own is usually that rather than a slow start, defect class 13 in [docs/regression_ledger.md](../docs/regression_ledger.md). Before dispatching a sweep, check whether one is already open and decide whether it still has anything to prove.

Both workflows upload their logs as run artefacts.

#### Watching a run, every ten minutes

A container scenario takes 90 to 300 minutes by declared ceiling and a sweep takes hours. Neither tells you it is stuck, and a run that has hung looks exactly like a run that is working until you go and ask. So ask, roughly every ten minutes. A tier 3 scenario runs only on a GitHub-hosted runner, so it is watched through the workflow runs:

```bash
gh run list --workflow e2e-manual.yaml --limit 5
```

```bash
gh run list --workflow e2e-matrix.yml --limit 5
```

The jobs of one run, and which of them are still going, where `<run-id>` is the first column of the list above:

```bash
gh run view <run-id>
```

A queued tier 1 or tier 2 run on your own machine is watched through the containers and the queue log:

```bash
docker ps --filter name=e2e --format '{{.Names}}\t{{.Status}}'
```

```bash
tail -5 e2e/runs/queue.log
```

Watching only for completion is the mistake. A queue that died leaves no notification, and one that did exactly that started two scenarios of three, exited, and nobody noticed for four hours. Check progress rather than presence: the same status ten minutes later is a stall, and a container being alive proves nothing about whether the playbook inside it is still doing anything.

---

### What to run when you change something

The complete map. Tier 1 is not optional for anything under `setup/`, and the rest of this table
says what else the change owes. The last column is the part that matters most when a run comes back
green: what that run still does not tell you.

| If you changed | Run | What it still cannot prove |
|---|---|---|
| a toggle in `group_vars/*.yaml` | `./e2e/run.sh` | that the application behind the toggle installs, only that something is wired to install it |
| a mapping in `setup/ansible/vars/*.yaml` | `./e2e/run.sh` then `./e2e/run.sh --tier 2` | that the package installs cleanly, only that the name resolves in that distribution's index |
| a package name written directly into a role task | `./e2e/run.sh --tier 2` | the same, and nothing at all for a name built at run time from a variable |
| a pinned value in `setup/pinned_values/pinned_values.toml` | `./e2e/run.sh` then `./e2e/run.sh --tier 2` | that the pinned version is the right version, only that it resolves and that its download location answers |
| the pinned values reader or any of its adapters | `./e2e/run.sh`, whose `windows_pester` check runs the adapter tests, then the defaults scenario, `gh workflow run e2e-manual.yaml -f target_platform=debian -f software_mode=defaults` | nothing about macOS, which has no container tier |
| anything in `roles/` touching groups, systemd units or per-distribution behaviour | the defaults scenario on every distribution, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=all` | anything needing a graphical session, a real kernel module, or hardware |
| a task's `changed_when`, a `creates` guard, or anything about whether a task reports work it did not do | `./e2e/run.sh`, whose `changed_when_truth` check fails a task that changes the machine under `changed_when: false`, then `gh workflow run e2e-matrix.yml -f scenario=idempotency -f distro=debian` | whether the task is idempotent on any distribution other than the one you ran, because a guard that is right on apt can be missing entirely on pacman |
| a rescue, a `failed_when`, an `ignore_errors`, `any_role_failed`, the callback plugin's failure rendering, or `verify_install.yaml`'s assertions | `gh workflow run e2e-matrix.yml -f scenario=forced-failure -f distro=debian` | that a real defect would be caught, only that a failure which does happen is reported in all four places, and it is the cheapest container scenario so there is no excuse for skipping it |
| the desktop environment roles | `gh workflow run e2e-matrix.yml -f scenario=kde-full -f distro=debian` and the same with `scenario=gnome-full`, or one platform at a time with `gh workflow run e2e-manual.yaml -f target_platform=debian -f desktop_environment=kde -f desktop_action=full` and the same with `desktop_environment=gnome` | that the desktop actually starts, since no container has a display |
| what a picked-apps run touches: `ih_picked_apps_run` or `ih_env_variables_run` in `group_vars/all.yaml`, a role or task that reads either, or the custom install block of `dynamic_install.yaml` | `./e2e/run.sh`, whose `picked_apps_scope` check reads them and whose `picked_apps_shell_init` check runs the shell init tasks of sdk_manager, then `gh workflow run e2e-matrix.yml -f scenario=picked-apps -f distro=cachyos` | what a picked-apps run does on macOS, which has no container tier, and that the apps picked on a real machine need nothing the run left out |
| `toggle_prerequisites` in `group_vars/all.yaml`, [../setup/ansible/tasks/toggle_prerequisites.yaml](../setup/ansible/tasks/toggle_prerequisites.yaml), a task that reads `ih_toggles_brought_in`, or `Get-WindowsTogglePrerequisite`, `Resolve-WindowsBroughtInToggle` or `Install-TemurinJdk` in `setup/windows/` | `./e2e/run.sh`, whose `toggle_prerequisites` check runs the shipped tasks with a fake SDKMAN and the plan of `setup.sh`, then a picked-apps run of the brought-in case on each system it applies to, `gh workflow run e2e-manual.yaml -f target_platform=debian -f software_mode=none -f enable_keys=install_gradle` and the same with `target_platform=ubuntu` and `target_platform=fedora`. For Windows, the `windows_pester` check of the same gate, which runs the Pester tests of the Java Gradle brings in, then `gh workflow run e2e-manual.yaml -f target_platform=windows -f software_mode=none -f enable_keys=install_gradle`, whose verification asks for the default JDK | that a JDK reaches Gradle on macOS, which has no container tier, and that the Gradle the real SDKMAN or Chocolatey installs builds a project with that JDK |
| `picked_apps_base_needs` in `group_vars/all.yaml`, a package list or a condition on `ih_base_needed` in `system_core`, `debian_core` or `arch_core`, or a task that calls git, curl, gpg, unzip or zip | `./e2e/run.sh`, whose `picked_apps_base_needs` check runs the base work of those roles for picked and full runs, then a picked-apps run on each system, `gh workflow run e2e-manual.yaml -f target_platform=debian -f software_mode=none -f enable_keys=install_gradle` and the same with `target_platform=ubuntu`, `fedora`, `arch` and `cachyos` | that a picked app needs nothing the list leaves out on a real machine, which only the install and the verification of that app in such a run show, and anything on macOS, which has no container tier |
| the Gradle start check: the tasks around "Ask Gradle to start as the user, from a login shell" in `verify_install.yaml`, `ih_start_checks`, [tier1/gradle_version_fixtures/](tier1/gradle_version_fixtures/), or `Get-GradleStartVerdict`, `ConvertFrom-GradleVersionOutput`, `Invoke-UserEnvironmentCommand`, `Get-WindowsUserEnvironment` or `Get-WindowsSignInPath` in `setup/windows/` | `./e2e/run.sh`, whose `gradle_starts` check runs the shipped tasks against a fake `gradle` and whose `windows_pester` check runs the Windows half on the same cases, then a picked-apps run of Gradle on each system, `gh workflow run e2e-manual.yaml -f target_platform=debian -f software_mode=none -f enable_keys=install_gradle` and the same with `target_platform=ubuntu`, `fedora`, `arch`, `cachyos` and `windows`, and the defaults scenario, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=all` | that the real `gradle --version` of Gradle 9.7.0 prints the lines the fixtures were written from, which only those runs show, and anything on macOS, which has no container tier |
| a task that writes a block into the environment.d file, `env_variables_dependent_toggles` in `group_vars/all.yaml`, `Get-WindowsDevEnvironmentEntry` in `setup/windows/WindowsCustomInstalls.ps1`, or the desktop session tasks of `verify_install.yaml` | `./e2e/run.sh`, whose `app_env_owners` check reads them and runs the environment tasks of `env_unix.yaml` and `app_environment.yaml` and whose `session_env_path` check runs the desktop session comparison on what the generator prints, then the defaults scenario, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=debian`, whose desktop session assertion asks the real generator | that a desktop session on macOS sees the file, since macOS has no systemd and no container tier |
| a task that writes a file in a home directory or under `/etc`, `ih_config_files` in `group_vars/all.yaml`, `tasks/config_backup.yaml`, `tasks/config_backup_report.yaml` or the configuration files summary of the callback plugin | `./e2e/run.sh`, whose `config_backup_coverage` check reads them, then the defaults scenario, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=debian`, whose `installation_full.log` ends with the summary | that a shell or command task writes only the files [tier1/config_backup_targets.txt](tier1/config_backup_targets.txt) says it writes, and anything about the theme, icon and wallpaper files of the Konsave export section, which the backup leaves out |
| the removal of a distribution's GRUB, [../setup/ansible/roles/systemd_boot/tasks/remove_grub.yaml](../setup/ansible/roles/systemd_boot/tasks/remove_grub.yaml) | `./e2e/run.sh`, whose `grub_nvram_ids` check runs the NVRAM tasks against a fake `efibootmgr`, then the `setup_systemd_boot` row of [manual_test_matrix.md](manual_test_matrix.md) on a UEFI virtual machine | anything on real firmware, because every container suppresses the bootloader roles and no tier 3 scenario reaches these tasks |
| a regex filter or test under `setup/ansible/`, `regex_search`, `regex_replace`, `regex_findall`, `search`, `match` or `regex` | `./e2e/run.sh`, whose `jinja_regex_backslashes` check reads every string literal handed to one | that the regex matches what it should, which only a check that runs the task on real text shows |
| a read of a fact anywhere under `setup/ansible/`, or a fixture that hands a lifted task facts | `./e2e/run.sh`, whose `top_level_facts` check fails a top-level `ansible_<fact>` read and a fact a task returns, such as `getent_group`, read as a variable of its own, and whose every lifted task runs with `ANSIBLE_INJECT_FACT_VARS=False`, then the defaults scenario of every system whose tasks the read is in, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=all` | that a fact key the gate's Debian facts carry is there on another system, and anything on macOS, which has no container tier |
| the skip labels of the callback plugin, `OS_VARIABLES` or `OS_FACT_KEYS` in it, [../setup/ansible/tasks/derive_os_facts.yaml](../setup/ansible/tasks/derive_os_facts.yaml), or a `when` condition that tests the operating system | `./e2e/run.sh`, whose `os_skip_labels` check drives the callback with those conditions and runs a real play through it and whose `top_level_facts` check compares the names the callback declares with the names the conditions read, then the defaults scenario, `gh workflow run e2e-matrix.yml -f scenario=defaults -f distro=all`, whose copied `installation_full.log` of each system must hold no `skipping:` line for a task of another family and must hold the `toggle disabled` skips of the toggles the scenario leaves off | what a run on macOS writes into its logs, which has no container tier, and `installation_skipped.log`, which no run copies out |
| `profiles/linux_live.yaml` | `gh workflow run e2e-matrix.yml -f scenario=live-profile -f distro=debian` | that a real live USB behaves the same, since the container has a writable root |
| `setup/setup.sh` | `./e2e/run.sh`, then any one tier 3 scenario end to end, `gh workflow run e2e-manual.yaml -f target_platform=debian -f skip_system_upgrade=false` | the interactive screens, which need a terminal no test has |
| `setup/setup.ps1` or anything in `setup/windows/` | `./e2e/run.sh` for the logic, then `pwsh e2e/windows-sandbox/Invoke-WindowsSandbox.ps1` for a real install | anything needing a reboot, WSL, or a hypervisor, none of which a sandbox has |
| what a Windows picked-apps run touches, `Resolve-WindowsRunScope` or a step of `Invoke-Main` or `Invoke-WindowsRun` in `setup/setup.ps1`, or a write of a configuration file or a registry value in `setup/setup.ps1` or `setup/windows/` | `./e2e/run.sh`, whose `windows_pester` check fails a step that neither takes the selection nor checks the run scope and a write that skips [../setup/windows/WindowsConfigBackup.ps1](../setup/windows/WindowsConfigBackup.ps1), then `gh workflow run e2e-manual.yaml -f target_platform=windows -f software_mode=none -f enable_keys=install_git` | that the copies in `%LOCALAPPDATA%\installation-helper\backup` restore a working file, and that nothing outside the two scanned functions changed the machine, since the check reads the source and the run log shows only what the wizard printed |
| `setup/ansible/verify_install.yaml` | `./e2e/run.sh`, then `gh workflow run e2e-matrix.yml -f scenario=forced-failure -f distro=debian`, then any one passing scenario | nothing, if the gate and both scenarios pass, this is the best covered file in the repository. The forced-failure scenario is the half that matters: it proves the play refuses over a broken machine, which no passing scenario can show |
| a tier 1 check, or anything under `e2e/` | prove the check fails against a copy of the tree carrying the defect, then `bash e2e/run.sh`, and from Git Bash and from WSL as well when the change touches `lib/gate.sh`, `lib/host.sh` or `gate/`, because the launcher is the only part that differs between them | that the check is testing the thing rather than its own implementation, which only the failure proof shows |
| `gate/Dockerfile` or `gate/provision.sh` | `bash e2e/run.sh` then `bash e2e/run.sh --tier 2`, both of which rebuild the image first | that the image builds on an architecture other than the one it was built on, x86_64 on 2026-10-15 |
| a distribution Dockerfile, or a new distribution | `gh workflow run e2e-manual.yaml -f target_platform=<name> -f software_mode=defaults`, after adding a new one to that workflow's `target_platform` choices | that the distribution's derivatives behave the same, since only the named one runs |
| anything that only affects macOS | `./e2e/run.sh` and `./e2e/run.sh --tier 2` | everything that executes, because a Darwin container cannot run on a Linux or Windows kernel and the only executing macOS test is the `macos` target of the dispatch workflow |
| `.github/workflows/e2e-manual.yaml`, named "E2E - single platform" in the Actions tab | dispatch it from the Actions tab, one target platform at a time | nothing locally |
| `.github/workflows/e2e-matrix.yml`, named "E2E - test software install and configuration on every OS" in the Actions tab | dispatch it from the Actions tab, the full sweep or narrowed to one scenario or one distribution | nothing locally |
| `.github/actions/windows-pester/action.yml`, the Windows unit tests step both workflows call, or `e2e/tier1/windows_pester.ps1`, the script it and the `windows_pester` check both start to run the suite and judge the run | `bash e2e/run.sh`, whose `workflow_windows_pester` reads both and whose `windows_pester` runs the script, then `gh workflow run e2e-manual.yaml -f target_platform=windows`, which runs it before the wizard | that the suite passes on Windows, that the action downloads the pinned Pester package there, finds the SHA-256 `gate_pester_sha256` pins and imports the copy it unpacked, and that the script judges a run there as it does in the gate, since the gate runs it only on Linux, under the pinned Pester, through `windows_pester` |
| `.github/actions/remove-runner-gradle-java/action.yml`, the step every Windows job that installs software runs before `setup.ps1` to take away the Gradle and the Java the runner image ships | `bash e2e/run.sh`, whose `workflow_windows_runner_gradle` reads the action and every such job, then `gh workflow run e2e-manual.yaml -f target_platform=windows -f software_mode=none -f enable_keys=install_gradle`, whose log must say Chocolatey installed `1/1` packages for gradle and whose verification must start Gradle on the Java the wizard brought in | that the step finds nothing left on the runner image of the day, which only its own output on a hosted runner shows, since the gate reads the step and never runs it |
| a `uses:` of an action or a reusable workflow from another repository, in `.github/workflows/` or `.github/actions/` | `bash e2e/run.sh`, whose `workflow_action_pins` fails a reference that is not a 40 character commit SHA on its own line ending in `# vX.Y.Z`, then one dispatch of every workflow that uses it, for the actions of the Windows jobs `gh workflow run e2e-manual.yaml -f target_platform=windows -f software_mode=none -f enable_keys=install_gradle` | that the comment names the release the SHA really is, which `gh api repos/<owner>/<repo>/git/ref/tags/<tag>` answers, and that the release still runs on the runner, which only a dispatch shows |
| `homelab/` or `local-dev/` | `bash e2e/run.sh`, whose `compose_and_docs` resolves every compose file and checks the links, whose `compose_log_limits` checks that every homelab service caps its log, and whose `internal_names_parity` checks that every list of `.internal` names matches the setup table | everything a running service does, because no tier starts either stack |

Four rules that are easy to miss.

Every row that names a tier 3 scenario runs on a GitHub-hosted runner through the command it shows, and nowhere else. `bash e2e/run.sh --tier 3 --scenario <name> --os <distro>` exits 2 on any other machine, the owner's computer and every virtual machine included.

There is no cheap container row. Most rows that name a scenario name defaults, at a 180 minute ceiling rather than the 45 the removed smoke scenario declared, and the two that name something else name it because that scenario asks a question defaults cannot: forced-failure is the cheapest of them, measured at 46 minutes on debian against a 90 minute ceiling, and it is still not a pre-commit gate. The smoke scenario is gone because every toggle it enabled was already true in defaults, so it was the same test with most of the toggles taken away, and a 20 to 30 minute run was never cheap enough either. Tier 1 is the thing that runs in seconds.

A change that touches more than one row owes every row it touches. A pinned value that is also read by a role task is both the fourth row and the third.

A tier that cannot run is not a tier that passed. Every tier needs a Docker daemon that answers and a shell that can hand it a host path, which `require_docker_host` in [lib/host.sh](lib/host.sh) checks in that order and names whichever one is missing. From Windows, Git Bash satisfies both whenever Docker Desktop is running. WSL satisfies both only when Docker Desktop has integration enabled for that distribution, and with it off there is no socket in there at all, so the guard refuses and points at the other shell. Either way the correct response is to run the tier from a shell where it works, not to record the change as verified.

---

### Long runs, and why they detach

The playbook always runs detached inside the container, writing its own log and exit code there, and the runner only watches it. So a run does not die with the shell that started it. That is not a nicety: the all-software scenario takes hours, and a run tied to a terminal session throws away the whole thing on an ordinary disconnect.

Everything in this section starts or watches tier 3 scenario containers, so it applies on a GitHub-hosted runner, where the workflows use it. Anywhere else `container.sh` refuses every mode but `--collect` with exit 2, and a GitHub-hosted run is watched with `gh run list --workflow e2e-matrix.yml --limit 5` instead.

Start a scenario and get your prompt back immediately.

```bash
./e2e/tier3/container.sh e2e/tier3/scenarios/02-all-software.yaml --detach
```

Watch it, from any shell, as many times as you like.

```bash
docker exec <container-name> tail -f /work/playbook.log
```

`playbook.log` gets no heartbeat or ok and skipped lines any more, so to watch progress live, follow `installation_full.log` in the run user's home instead.

Then verify, record and tear down, whenever it has finished.

```bash
./e2e/tier3/container.sh --collect e2e/runs/<run-id>
```

Collecting a run that has not finished yet is safe. It reports the task currently executing and exits 3 without touching anything. Both commands move themselves into the gate container for as long as they run, like `run.sh` does, so name the scenario file and the run directory relative to the repository root. The run directory `run.sh` prints, `/repo/e2e/runs/<run-id>`, is the same directory seen from inside the gate, and is accepted too.

One infrastructure failure is worth knowing about, because it looks like a hung scenario. `setup/` is copied into each container rather than bind-mounted, and with three scenarios running that copy occasionally fails mid-archive with `archive/tar: missed writing N bytes` followed by `unexpected EOF`. The repository reached the old queue container over a drvfs bind mount and that mount stumbled under load, at the same moments `wsl.exe` starts answering `Wsl/Service/0x8007274c`. It cost one run of the smoke scenario, since removed: nothing checked the copy, the playbook launched against a `/work` that did not exist, and the container sat idle while the queue waited for an exit code that was never coming. The copy now retries three times, asserts that `site.yaml`, `all.yaml` and at least a hundred files actually arrived, and on failure removes the container and writes a `result.txt` saying the run proves nothing and must be rerun. A copy that half succeeded is the dangerous case, because the tree looks plausible and the run dies somewhere unrelated an hour later. The gate container now copies the repository once, when it starts, so the copy into each scenario container reads from the gate's own filesystem rather than across that mount.

A run that has to outlive the terminal goes into the queue, which is the gate container started detached under the name `e2e-queue`. Its entry point writes the whole run to `e2e/runs/queue.log`, captures the run's status before it writes anything else, ends the file with `QUEUE_EXIT=<status>` and exits with that same status. That order matters: the hand-written queue command this replaced appended an `echo` after the run, and a sweep where three of the seven scenarios that existed then failed came back `Exited (0)`, which a queue whose exit code is meant to be alarmed on or chained behind cannot afford.

```bash
bash e2e/run.sh --queue --tier 3 --scenario all --jobs 3
```

On the owner's computer the queue holds tiers 1 and 2 only. A queued tier 3 run is asked whether the machine is thrown away in the foreground, before the queue container starts, and is refused there with exit 2:

```bash
bash e2e/run.sh --queue --tier 2
```

The container stays after it exits, so its status stays readable, and the next `--queue` refuses to start until it is removed:

```bash
docker rm e2e-queue
```

A scenario takes roughly 5 GB of memory, measured on the owner's computer before tier 3 was moved off it. A GitHub-hosted Linux runner has 16 GB and each cell of the sweep runs one scenario on a runner of its own, so the figure decides nothing there. It matters only when `--jobs` is raised inside one runner, where each extra slot adds roughly 5 GB against the runner's 16.

---

### The exact order every pipeline runs in

Three stages, and nothing in a later stage starts until the stage before it has passed. Twenty jobs
run at once, which is every concurrent job GitHub Free allows, with at most five of those on macOS,
which is its own separate cap.

Every job that installs anything ends by verifying, and uploads two logs: what the run did, and what
the machine looks like afterwards. Those are different claims, and only the second one is evidence.

Stage 1, static and parse only. Nothing is installed anywhere. Five jobs, all finish inside about
five minutes, and the whole sweep stops here if any of them fails. Before them, the Gate image job builds the
gate image once for the whole run, and the tier 1 job and every stage 2 cell load it instead of building their
own. A build took about a minute on Linux on 2026-10-15, and has not been timed on a runner since.

| Order | Job | Runner | What it proves |
|---|---|---|---|
| 1 | tier 1 gate | ubuntu-latest | the whole static gate, every check, from a clean checkout, inside the gate container exactly as on a developer machine |
| 2 | Windows unit tests | windows-latest | the Pester suite over the Windows installer's own logic |
| 3 | Linux wizard plan | ubuntu-latest | `setup.sh --print-command` resolves a real selection into a real playbook command |
| 4 | macOS wizard plan | macos-26 | the same on Darwin, where the toggle files and the OS dictionary differ |
| 5 | Windows wizard plan | windows-latest | `setup.ps1 -PrintPlan` resolves without installing |

Jobs 3 to 5 are what "parse only" means: the wizard runs its own resolution, prints the command or
plan it would execute, and exits. They cost seconds and they catch a broken toggle file, a renamed
option or a wizard that no longer agrees with the YAML, before anything spends an hour installing.

Stage 2, the container sweep. Fifty-four jobs, twenty at a time. Linux goes before the other two
platforms because it is where the playbook does the most and where a real defect is most likely.

The order inside the stage is deliberate. Defaults runs first on all six distributions, because it
is the configuration people actually get and a breakage in it is the one that matters most, and the
rest run longest first, because a long job started late is what decides when the sweep ends. Three
scenarios share a ceiling with an existing one, and each was appended to the end of its own tie
group rather than inserted into it, so adding them moved nothing that was already there.

| Order | Scenario | Distributions | Ceiling |
|---|---|---|---|
| 6 to 11 | defaults | debian, ubuntu, popos, fedora, arch, cachyos | 180 minutes |
| 12 to 17 | all-software | the same six | 300 minutes |
| 18 to 23 | kde-full | the same six | 300 minutes |
| 24 to 29 | gnome-full | the same six | 300 minutes |
| 30 to 35 | idempotency | the same six | 300 minutes, for two passes |
| 36 to 41 | live-profile | the same six | 120 minutes |
| 42 to 47 | kde-configure-only | the same six | 90 minutes |
| 48 to 53 | forced-failure | the same six | 90 minutes |
| 54 to 59 | picked-apps | the same six | 90 minutes |

Stage 3, the short real installs on the other two platforms. Seven jobs, each a real wizard run on a
real machine, each ending in verification. The stage took 78, 95 and 123 minutes across the three full
sweeps measured in [run_durations.md](run_durations.md), and Windows sets that pace: the slowest
`Windows all apps` cell took 122 minutes against its 150 minute ceiling. macOS sits at three, under
its own cap of five concurrent macOS jobs.

| Order | Job | Runner | Selection |
|---|---|---|---|
| 60 | macOS default apps | macos-26 | the toggles as they ship |
| 61 | macOS all apps | macos-26 | every selectable toggle on |
| 62 | macOS four apps only | macos-26 | every toggle off, then four enabled by name |
| 63 | Windows default apps | windows-latest | the toggles as they ship |
| 64 | Windows all apps | windows-latest | every selectable toggle on |
| 65 | Windows picked apps only | windows-latest | every toggle off, then four, Java and the Android SDK enabled by name |
| 66 | Windows settings only | windows-latest | the three native system settings, no software |

Sixty-six jobs in total, beside the Gate image job and the two jobs that only decide, Gate: checks passed and Verdict: Linux installs. Those ceilings are timeouts rather than measurements. Three full sweeps have
run on GitHub runners, and the measured time of every cell, with its average, fastest and slowest,
is in [run_durations.md](run_durations.md).

Pop!_OS is the sixth, and it is not what the other five are. System76 publishes no container image, so
that one is Ubuntu carrying Pop's own identity, both `/etc/os-release` and the `/etc/lsb-release` that
`pop-default-settings` diverts, generated from the base image's own version fields so the result is a
machine that could exist. It proves the playbook on a machine whose ID is neither ubuntu nor debian,
and it is the canary for the day Ansible's family table or Pop's identity changes. It proves nothing
about System76's own packages, and no container can. The image asserts its own identity at build time
and refuses to become Ubuntu wearing a different tag.

How long the sweep takes. Adding the ceilings gives 1770 minutes of work per distribution, which is
180 plus 300 plus 300 plus 300 plus 300 plus 120 plus 90 plus 90 plus 90, and 10620 minutes across all six.
At twenty concurrent that is 531 minutes, just under nine hours, in the worst case, and the real figure should
be well under it, because every ceiling is generous and the three newest scenarios are the three least
likely to reach theirs: the second pass of the idempotency run has nothing to download, the
forced-failure run stops the software installer at its first batch, which on debian measured 45m 55s
against its 90 minute ceiling, and the picked-apps run installs KiCad 9 alone, with none of the SDKs and none of the software set. Stage 1 and stage 3 are small enough that concurrency never binds
them.

---

### What tier 1 checks, and which bug each check exists for

| Check | Guards against |
|---|---|
| [tier1/wizard_parse.sh](tier1/wizard_parse.sh) | The wizard showing a toggle in the wrong state, or dropping it, or the bash and PowerShell wizards disagreeing about which toggles exist |
| [tier1/toggle_coverage.sh](tier1/toggle_coverage.sh) | A toggle enabled with no mapping and no task, so the user asks for software and gets a successful run with nothing installed. For Windows it accepts only the three native installers, because a Windows-gated Ansible task cannot run and counting one as coverage is what hid eleven empty toggles. A mapping in a derivative file under `setup/ansible/vars/derivatives/` with no toggle Linux loads fails it too |
| [tier1/windows_mapping.sh](tier1/windows_mapping.sh) | The PowerShell installer and `vars/Windows.yaml` disagreeing about a package, a manager, a source, a scope, an installer type or a pinned version, a mapping with no toggle to select it, and the Windows Python mapping drifting away from `default_python` |
| [tier1/windows_npm_parity.sh](tier1/windows_npm_parity.sh) | The native npm tool list and the `ai_tools` role it replaces drifting apart, which is the same two-lists problem the two wizards already had, and either side removing the package a tool replaces without installing it again when the new one fails |
| [tier1/verify_spec_parity.sh](tier1/verify_spec_parity.sh) | A capability spec understating what its run proves. Every container scenario shares one `verify.yaml`, so an assertion added there belongs in every container spec, and two had already gone unrecorded. It also fails a scenario under `tier3/scenarios/` that no container spec links, which the picked-apps scenario nearly was, docs/regression_ledger.md 10.290 |
| [tier1/verify_wiring.sh](tier1/verify_wiring.sh) | The verification play using a module that changes the machine, a `command` or `shell` read without `changed_when: false`, [tier3/verify.yaml](tier3/verify.yaml) carrying assertions of its own instead of importing the play, a wizard run path that ends without verifying, the verification handed a selection resolved a second time instead of the playbook's own, or run under the logging callback that would erase the run's log. The Windows wizard running [../setup/windows/WindowsVerify.ps1](../setup/windows/WindowsVerify.ps1) before the phases that install, that script changing the machine, or its answer not reaching exit code 3. A role install under a toggle that the verification does not check and [tier1/unverified_role_installs.txt](tier1/unverified_role_installs.txt) does not name. A custom install of the software installer under a toggle that no row of `ih_outside_pm_tools` in the verification expects on its platform and [tier1/unverified_custom_installs.txt](tier1/unverified_custom_installs.txt) does not name. A package manager the software installer, install_role_packages.yaml or setup/windows/WindowsSoftware.ps1 installs through that the verification does not check |
| [tier1/failed_key_reads.sh](tier1/failed_key_reads.sh) | Any task deciding something from a result's `failed` key, which `failed_when` rewrites. A collector selecting on `failed == true` was dead code from the day it was written and counted three AUR builds that exited rc 1 as successes |
| [tier1/os_family_derivation.sh](tier1/os_family_derivation.sh) | A task branching on Ansible's own `os_family` instead of the derived `ih_family`, and the derivation itself misreading a distribution. Ansible resolves the family through one fixed table and falls back to the distribution's own name for anything absent from it, so on Nobara every family condition here was false and the run stopped with nothing installed. The derivation is now the single point of failure for every distribution, so it is run against one real `/etc/os-release` per distribution in [tier1/os_release_fixtures/](tier1/os_release_fixtures/), openSUSE included, which must resolve to none of the five families rather than be rounded up to RedHat. It also fails any task file other than `setup/ansible/tasks/load_os_dict.yaml` that loads `vars/{{ ih_family }}.yaml` itself, because that play would miss a derivative's overrides |
| [tier1/derivative_merge.sh](tier1/derivative_merge.sh) | `derivative_package_names_for` in [lib/package_probe.sh](lib/package_probe.sh), the bash copy of the merge rule in `setup/ansible/tasks/load_os_dict.yaml` that tier 2 resolves a derivative's packages with, giving different package names per manager than the real merge, which [tier1/derivative_merge.yaml](tier1/derivative_merge.yaml) runs through the shipped loader against the os-release fixtures. Two copies of one rule drift, AGENTS.md defect class 2 |
| [tier1/apt_vendor_repositories.sh](tier1/apt_vendor_repositories.sh) | An apt repository written under the derivative's own release name, which no vendor publishes. Docker, Tailscale and HashiCorp were written with Ansible's own release, `zara` on Linux Mint 22.2 and `gigi` on LMDE 7, and all three answer 404 for both. It fails a task file other than [../setup/ansible/tasks/derive_os_facts.yaml](../setup/ansible/tasks/derive_os_facts.yaml) that reads the release itself, renders every repository line and key location out of the shipped task files against seven os-release fixtures with the facts the shipped derivation gives, and fails a Docker, Tailscale or HashiCorp line without the vendor's ubuntu or debian path and the parent's codename, a line naming a derivative's own codename, and a `docs/manual/debian-ubuntu/install.sh` whose `UPSTREAM_DISTRO` and `UPSTREAM_CODENAME` give a different answer |
| [tier1/windows_cache_cleanup.sh](tier1/windows_cache_cleanup.sh) | The Windows wizard losing the step that empties the winget and Chocolatey download caches, or having it moved out of the window between the packages and the SDK installers, which is where a hosted runner ran out of disk with `wsl --install` failing at `Wsl/InstallDistro/0x80070070` |
| [tier1/ansible_static.sh](tier1/ansible_static.sh) | The playbook failing to parse, warning noise growing to the point where a real warning cannot be seen, the callback dropping a line the playbook marked `[ERROR]`, the callback leaving no trace of a failed attempt that a retry then hid, the end-of-run summary listing a package that installed on a retry under both TOLERATED FAILURES and INSTALLED, the terminal printing ok and skipped results or the applications whose toggle is off, a truncation dropping the error lines of a failed build, a skip labelled as a disabled toggle when a registered value, a fact or a task name decided it, a failure printing `(traceback unavailable)` on the terminal, the heartbeat leaving a permanent `running:` line on the terminal for a task that ended ok, and `installation_full.log` holding the `PLAY` line twice for one play |
| [tier1/sigpipe_pipelines.sh](tier1/sigpipe_pipelines.sh) | A command fed from `yes`, which the kernel kills with SIGPIPE when the reader exits, so under `set -o pipefail` the pipeline reports 141 whatever the real command did. It happened to the Android SDK licence task, was fixed there, and was then written again into the CachyOS graphics alignment task, where it failed a run on a real machine on 2026-08-28 over a pacman that had succeeded. It also fails on a shell script under e2e/ or setup/, or any string in the YAML under setup/, that pipes into `head`, `read`, `grep -q`, `grep -m`, `grep -l` or an awk program that calls exit before its END block, which exit early, so the writer dies of SIGPIPE at random and pipefail fails the pipeline, as manual_linux_install.sh did on 2026-10-23 |
| [tier1/unreachable_tasks.sh](tier1/unreachable_tasks.sh) | A task gated on a toggle the container limits switch off on every image that could run it, which is a task the entire suite never executes. That is how the CachyOS alignment task shipped untested: it was pinned to the one image where `install_steam` was suppressed. A task gated on a fact derived from toggles, such as `ih_steam_requested`, counts as dead only when every toggle behind the fact is suppressed, `install_steam` plus the toggle of every mapping marked `brings_steam: true` in the vars files, and the check fails when the file that sets the fact stops reading exactly the toggles and the mapping attribute it maps it to. Deliberate cases are listed with what they cost in [tier1/uncovered_toggles_allowed.txt](tier1/uncovered_toggles_allowed.txt), and a stale line there fails too |
| [tier1/keycloak_realm_import.sh](tier1/keycloak_realm_import.sh) | The committed Keycloak realm export acquiring something Keycloak's own import path will not take, losing the client or the user the readme promises, or the image quietly ceasing to seed itself from it at all. A JavaScript authorization policy in that realm crash looped the container for four minutes on `Script upload is disabled` while the health check said `starting`, and `--import-realm` never touches an existing realm, so any machine whose database predates the fix still holds the policy and re-exports it |
| [tier1/desktop_settings.sh](tier1/desktop_settings.sh) | Anything here changing a screen lock, idle or session-restore setting on any platform. The konsave profile carried a `kscreenlockerrc` holding nothing but a version stanza, and applying it replaced rather than merged, so a machine set never to lock went back to Plasma's five minute default with no warning. The check reads inside the `.knsv` archive, which no grep over the tree would ever have found |
| [tier1/paru_consumers.sh](tier1/paru_consumers.sh) | A task that calls paru without reading `paru_available`, which since the paru build stopped being critical bootstrap would call a paru that is not there after a failed build, and a second place deciding whether paru is usable. Only [../setup/ansible/tasks/paru_availability.yaml](../setup/ansible/tasks/paru_availability.yaml) decides it. Also a package a role installs through paru that the verification does not expect, and any task using yay while `install_yay` still makes it optional |
| [tier1/availability_facts.sh](tier1/availability_facts.sh) | A third-party repository, the CachyOS 32-bit graphics alignment or env_variables being decided in a second place, or a task that installs or configures what they serve without reading the one fact: `unavailable_repositories`, `steam_graphics_stack_aligned` or `env_variables_available`. Also a repository block that does not fetch its own repository, a Fedora `yum_repository` whose id `repo_ids` does not name, and a first apt cache refresh that does not check the third-party repositories already on the machine one at a time, a sources or `.repo` file written under `setup/` that no entry names, and a refresh that does not set aside, for the run only, a sources file this project does not manage whose repository does not answer. Before 2026-10-10 each of those three failures stopped far more of the run than the step it was |
| [tier1/rescue_coverage.sh](tier1/rescue_coverage.sh) | A role in site.yaml outside a block of its own, apart from the five core roles, or an SDK, AI tool, vendor download or AUR helper build step in arch_core without a rescue that sets `any_role_failed` and names the step with an `[ERROR]` line, so one failure skips everything after it or ends the run green |
| [tier1/heartbeat_log_files.sh](tier1/heartbeat_log_files.sh) | A per-task log file named by the callback's heartbeat table, the setup hub or the container harness that no current task writes, or a heartbeat prefix that matches no task name. All three still named the batched apt and Flatpak logs after both managers moved to one package per call |
| [tier1/wizard_root_refusal.sh](tier1/wizard_root_refusal.sh) | The bash wizard no longer refusing a run as root, or refusing it only after it has detected the OS, read the toggles or called sudo. Nothing had ever run that refusal before this check. It starts `setup.sh` as uid 0 through passwordless sudo inside the gate container, never through a namespace tool |
| [tier1/zshrc_env_block.sh](tier1/zshrc_env_block.sh) | `setup/config/zsh/.zshrc` setting environment outside a comment, an `export` or a PATH assignment, which a desktop session never sees because Plasma's login zsh is non-interactive. shell_zsh writing that file other than as one marked block read from the file, the shape that made a second run insert a block again in GitHub sweep run 38107292439 on Arch idempotency. Its `ZSH=` line naming a different directory from `shell_zsh_oh_my_zsh_dir`. And the zsh environment import in `env_unix.yaml` importing `~/.config/environment.d` before `typeset -U path PATH`, so a nested shell repeats every PATH entry. And `dev_env_file`, or an `environment.d` file a manual install page appends PATH to, named so it sorts before `99-environment.conf`, the link to `/etc/environment` that resets PATH on Ubuntu and took all five PATH entries from the desktop session in the Ubuntu defaults scenario of 2026-10-18 |
| [tier1/vendor_installer_shell_init.sh](tier1/vendor_installer_shell_init.sh) | A task file that pipes a vendor installer into a shell behind a `creates` guard under the user's home and has no unconditional blockinfile beside it into `dev_env_file`, `~/.config/environment.d/50-dev.conf`, or into every file in `interactive_rc_files`, so the installer is the only thing wiring its tool into the shell and never runs again once its guard file exists. GitHub sweep run 38107292439 measured that on CachyOS GNOME full, where `sdk` and `java` were on disk and unreachable from zsh. Exceptions live in [tier1/vendor_installer_shell_init_allowed.txt](tier1/vendor_installer_shell_init_allowed.txt) with a reason, and a stale entry fails |
| [tier1/container_isolation.sh](tier1/container_isolation.sh) | A scenario container reaching the host kernel again: the host's cgroup namespace or `/sys/fs/cgroup`, no `container=docker`, a unit that acts on the host kernel left unmasked, `systemd-binfmt.service` masked, which fails AppImageLauncher's own install, a read-only `/proc/sys` or its mountinfo guard back in `container.sh` or `host_state.sh`, which fails every Flatpak that applies extra data, a changed kernel setting or module failing the run instead of being reported as information, a missing host state record, or a scenario allowed to rewrite the host's boot. Privileged containers registered AppImageLauncher in the owner's binary format table and triggered udev for every host device |
| [tier1/throwaway_machine_only.sh](tier1/throwaway_machine_only.sh) | Tier 3 starting anywhere but a GitHub-hosted runner: a verdict that admits a bare machine, any virtual machine (KVM, Hyper-V, VirtualBox, VMware, WSL 2, Docker Desktop, OrbStack), a self-hosted runner or a partial set of GitHub's variables, a library that asks the machine whether it is a virtual machine, a route through `run.sh` or `container.sh` that is not refused with exit 2 before docker is called, on a bare machine or in a KVM or Hyper-V guest, a launcher that queues or starts the run before its probe, a variable that overrides the decision, or a refusal that suggests a local tier 3 command. Privileged scenario containers changed the owner's own kernel, entries 10.126 to 10.129 |
| [tier1/host_container_privileges.sh](tier1/host_container_privileges.sh) | A `docker run`, `docker create` or `docker exec` anywhere under `e2e/` apart from [tier3/container.sh](tier3/container.sh) that asks for `--privileged`, `--security-opt`, `--cap-add`, the host's pid, network or user namespace, or runs `unshare`, `nsenter` or `sysctl -w`, or writes under `/proc` or `/sys`. Docker on the owner's computer does not remap users, so root in such a container is root of his kernel, and on 2026-10-19 an unconfined container wrote `kernel.sysrq` there. Outside a container command, any line under `e2e/` that runs `unshare` or `nsenter` fails as well, `container.sh` included, because a check runs inside the gate container on the owner's computer. Rule 7 of the owner's-computer section of [AGENTS.md](../AGENTS.md) |
| [tier1/snap_dependents_menu.sh](tier1/snap_dependents_menu.sh) | The wizard checklist not naming what turning Snapd off skips, compared with the mappings on every family and derivative, or saying it skips anything on Ubuntu itself, where snapd ships with the system, or nothing on Pop!_OS or Linux Mint, which follow `install_snapd` like Debian |
| [tier1/snap_dependents_summary.sh](tier1/snap_dependents_summary.sh) | `install_snapd` off still installing snapd or sending snap mappings to snap, and the end-of-run `[WARN]` missing. On Ubuntu itself, snapd installed or its socket touched by the playbook, or a snap mapping skipped, on Pop!_OS and Linux Mint a snap mapping not skipped, and anything that removes snapd |
| [tier1/flatpak_absent_warning.sh](tier1/flatpak_absent_warning.sh) | The end-of-run Flatpak `[WARN]` saying Flatpak reported success for an application whose install the shared install file had already named as failed, or a silently absent application no longer counted as failed |
| [tier1/gate_build_output.sh](tier1/gate_build_output.sh) | A gate image build in [lib/gate.sh](lib/gate.sh) that runs `docker build` with `-q` or `--quiet` or without `--progress=plain`, which drops every RUN step's output, or whose failure branch does not print the `curl:` and `provision:` lines before the tail. And `fetch_verified` in [gate/provision.sh](gate/provision.sh) that, run against a fake curl failing with 22, does not return 1, does not print `provision: downloading <url> failed, curl exited 22`, leaves the partial file, or does not ask curl to `--retry-all-errors`. GitHub sweep run 39850886667 lost three cells to `exit code: 22` in `provision.sh tools` with nothing naming the download |
| [tier1/agents_md_size.sh](tier1/agents_md_size.sh) | The agent instruction files growing past what an agent reads whole: a root [AGENTS.md](../AGENTS.md) of 200 lines or 32 KiB, which Codex stops reading at, a nested `AGENTS.md` of 60 lines, or a `CLAUDE.md` or `CLAUDE.local.md` anywhere, which switches off Claude Code's loading of the nested files. The root had reached 671 lines and 66,904 bytes. The scanner is [lib/check_agents_md.py](lib/check_agents_md.py), and the reasons are in [docs/decisions/0001_split_agents_md.md](../docs/decisions/0001_split_agents_md.md) |
| [tier1/compose_log_limits.sh](tier1/compose_log_limits.sh) | A service in a compose file under [../homelab/](../homelab/) without `logging` options carrying a `max-size`, so its container log grows until the disk is full. The uptime-kuma log had reached 24.7 GB on the homelab Docker VM |
| [tier1/internal_names_parity.sh](tier1/internal_names_parity.sh) | A list of the homelab's `.internal` names that differs from the one setup table in [../homelab/nginx_proxy_manager.md](../homelab/nginx_proxy_manager.md#every-internal-name): the `INTERNAL_DNS_NAMES` example in [../homelab/internal_ca.md](../homelab/internal_ca.md), the services table in [../homelab/README_HOMELAB.md](../homelab/README_HOMELAB.md), a name on the Homepage or Uptime Kuma page that the table lacks, or a second table of names on the proxy page. The page had spread the names over three tables and the services table had no `proxmox.internal` |
| [tier1/curl_into_shell.sh](tier1/curl_into_shell.sh) | An install script under [../setup/](../setup/) or [../docs/manual/](../docs/manual/) fetched with curl into a shell without `-f` or `-L`, a pipe from curl into a shell in a code file that runs without pipefail in its own shell, a `bash -c '...'` string included, or a `sh -c` or `bash -c` handed `"$(curl ...)"` directly. Each of those lets a failed fetch end with status 0. The k3d task fetched its script with `curl -s` inside a `bash -c` that pipefail did not reach, and the Oh My Zsh and Homebrew tasks ran `sh -c "$(curl ...)"` |
| [tier1/linked_worktree_refusal.sh](tier1/linked_worktree_refusal.sh) | A route into the gate that starts from a linked git worktree, whose `.git` is a file: `run.sh` at tier 1, 2 or 3, with `--queue`, and `tier3/container.sh` with a scenario, with `--detach` or with `--collect`, that does not exit 2 with `REFUSED: the gate cannot run from a git worktree` before it calls docker or gh, the same routes refused from a tree whose `.git` is a folder, or `run.sh --help` no longer answering from a worktree. The worktree's `.git` names a folder the gate does not mount, so every check that asks git failed with `fatal: not a git repository`, and `container.sh` did not refuse at all, docs/regression_ledger.md 10.231 |
| [tier1/line_number_citations.sh](tier1/line_number_citations.sh) | A file under `e2e/`, `setup/` or `docs/` that locates code in [../setup/setup.sh](../setup/setup.sh) or [../setup/setup.ps1](../setup/setup.ps1) by line number, such as `line <N> of setup.sh` or `setup.sh:<N>`, which the next edit above that line makes wrong. Two tier 1 header comments sent the reader to two line numbers of setup.sh that the code had since moved 184 lines away from, docs/regression_ledger.md 10.253. The ledger is left out by name, because its entries quote the tree of their day and old ledger text is never edited |
| [tier1/check_list_numbering.sh](tier1/check_list_numbering.sh) | An item of the numbered check list in [testing/10-wizard-toggle-parse-test.md](testing/10-wizard-toggle-parse-test.md) that does not start its own line, a number out of order, or a number missing without a line of [tier1/check_list_gaps_allowed.txt](tier1/check_list_gaps_allowed.txt) that intends it, and a line there that excuses nothing. An edit joined items 51 and 52 onto one line, so the rendered list had no item 52, docs/regression_ledger.md 10.254 |
| [tier1/tier3_ansible_core_range.sh](tier1/tier3_ansible_core_range.sh) | A copy of the accepted ansible-core range outside [../setup/setup.sh](../setup/setup.sh): a Dockerfile under `tier3/` that gives `ANSIBLE_CORE_MIN_VERSION` or `ANSIBLE_CORE_MAX_VERSION_EXCLUSIVE` a default or an `ENV`, or states either bound setup.sh declares, a Dockerfile that installs its own ansible-core without both bare `ARG` lines and one RUN that refuses a build missing either argument, names `e2e/run.sh --tier 3` and still checks the version once both are given, which the check runs with `sh` against the gate's own ansible-core, and a `docker build` under `e2e/` or `.github/`, other than the gate image's, that does not pass both as `--build-arg` from a variable in a file that calls `setup_sh_ansible_core_range`. The five Dockerfiles each carried their own copy of both bounds and nothing compared them with setup.sh, docs/regression_ledger.md 10.263 |
| [tier1/pester_path_separators.sh](tier1/pester_path_separators.sh) | A Pester test in `tier1/windows/*.Tests.ps1` that hands Join-Path a child holding a forward slash and then expects that forward slash in an assertion of the same `It` block: an operand of `-eq`, `-ne`, `-like`, `-notlike`, `-match` or `-notmatch`, or a string inside `Should`, its `-ParameterFilter` included. Join-Path writes the slash as a backslash on Windows and leaves it on Linux, so the KiCad 10 test of `Get-InstallExpression` passed in this gate and failed on the Windows runner of GitHub runs 42852802501 and 42852810353, docs/regression_ledger.md 10.270. The parser is [tier1/pester_path_separators.ps1](tier1/pester_path_separators.ps1) |
| [tier1/workflow_windows_pester.sh](tier1/workflow_windows_pester.sh) | A workflow job that starts `setup.ps1` to install, in a step of its own or in a local action it uses, without the Windows unit tests stopping it first: no step calling [../.github/actions/windows-pester/action.yml](../.github/actions/windows-pester/action.yml) before the wizard step and no job it needs that calls it, that step under `continue-on-error`, or a wizard step after it whose `if` holds `always()`, `failure()` or `cancelled()`. Also a workflow step or another local action that runs `Invoke-Pester`, `New-PesterConfiguration` or `windows_pester.ps1` itself, a shared action or a `windows_pester.sh` that runs Pester of its own instead of starting [tier1/windows_pester.ps1](tier1/windows_pester.ps1), and a `windows_pester.ps1` that no longer runs `WindowsSoftware.Tests.ps1` with exactly the Slow and Network tags excluded. Also a shared action or a `windows_pester.ps1` that stops reading `gate_pester_version` with `Get-PinnedValue`, picks Pester by anything but an exact match on it, accepts a newer or an older Pester, or writes a version number of its own, a script that reads any pin but `gate_pester_version` or answers a missing Pester with a skip, another workflow step or local action that installs Pester, and a pin that is not one exact version, owner decision 53, docs/regression_ledger.md 10.348. Also an action that reads any pin but `gate_pester_version`, `gate_pester_url` and `gate_pester_sha256`, installs Pester any other way than downloading the package `gate_pester_url` names once with `Invoke-WebRequest`, checking it with `Get-FileHash -Algorithm SHA256` against `gate_pester_sha256`, throwing with both hashes on a mismatch and only then unpacking it with `Expand-Archive` into `Pester/<version>` on the CurrentUser module path, or writes an address or a SHA-256 of its own, owner decision 54, docs/regression_ledger.md 10.359. Until 2026-11-13 only the sweep's stage 1 job ran the suite on Windows, so the single platform workflow installed at its `windows` target with no Windows run of the suite, and the KiCad 10 test of docs/regression_ledger.md 10.270 failed only there |
| [tier1/picked_apps_scope.sh](tier1/picked_apps_scope.sh) | A picked-apps run, `setup.sh --software none --enable <key>`, that changes more than the apps it picked: setup.sh not naming the picked keys in `ih_picked_apps`, or naming any for a full or configure-only run, a role [../setup/ansible/site.yaml](../setup/ansible/site.yaml) imports that no picked key, `ih_picked_apps_run` or `ih_env_variables_run` gates and that [tier1/picked_apps_allowed.txt](tier1/picked_apps_allowed.txt) does not list as an install step, a cache cleanup in the post_tasks that does not read `ih_picked_apps_run`, a custom install include put back under the condition on `software_installer_packages` or left without a rescue of its own, a file task that can set a mode on the home directory, `zsh_config_dir` no longer following the ZDOTDIR stub in `~/.zshenv`, a `dev_env_file` writer outside env_variables whose toggle `env_variables_dependent_toggles` does not list, a writer that names `dev_env_file` rather than `dev_env_file_in_use`, and a task of env_variables that runs in a picked-apps run without being named as an env task in the same list, or that removes a file, writes a block no picked toggle asks for, or writes a shell import without asking whether one exists, and a removal of a line or a file anywhere in the playbook that a picked-apps run reaches without the same list naming it. The owner's `--software none --enable install_kicad9` installed no KiCad, set mode 0755 on his home directory, wrote the zsh import into `~/.zshenv` and ran the cache cleanup, docs/regression_ledger.md 10.285, 10.287, 10.288 and 10.289, and its picked env_variables run moved 50-dev.conf aside and wrote 990-dev.conf, 10.304 |
| [tier1/picked_apps_shell_init.sh](tier1/picked_apps_shell_init.sh) | A picked-apps run or a full run of NVM, SDKMAN or Pyenv that adds the project's shell init block to an rc file that already initializes the tool by a line of its own, the vendor's lines a picked-apps run keeps or a line of the user's, so a terminal loads the tool twice, docs/regression_ledger.md 10.339 and 10.344. Also a full run of NVM or SDKMAN that keeps the vendor's lines beside its block, one that leaves an rc file without the block when nothing in it initializes the tool, writes the block twice, changes the blocks of another tool, changes anything on a second run, or takes an rc file it cannot read for one that initializes nothing. It runs the shipped tasks of the three task files with ansible-playbook against a fixture home directory, once as each kind of run, owner decision 50 |
| [tier1/app_env_owners.sh](tier1/app_env_owners.sh) | An app's environment variable written when its toggle is off, owner decision 49: `env_variables` writing anything into `~/.config/environment.d/990-dev.conf` but `PROJECTS_DIR`, a task outside it writing the file under no toggle of `env_variables_dependent_toggles`, a variable written by two tasks, `Get-WindowsDevEnvironmentEntry` or the desktop session check of [../setup/ansible/verify_install.yaml](../setup/ansible/verify_install.yaml) naming other owning toggles than the task that writes the variable, the task that writes a variable and the verification reading `unavailable_repositories` for different repositories, a full run of the `env_unix.yaml` tasks leaving the old `ANSIBLE DEV APPS CONFIG` block or its variables behind or a picked-apps run changing the file, and `app_environment.yaml` of software_installer writing a variable for a toggle that does not own it, or for an app whose third-party repository could not be added, and the shell import question of `env_unix.yaml` asking zsh about one `.zshenv` twice, 10.365. Until 2026-11-14 a full run wrote `GRADLE_USER_HOME`, `DOCKER_CONFIG`, `M2_HOME`, `KUBECONFIG` and the Android SDK and Flutter blocks whatever the toggles said |
| [tier1/toggle_prerequisites.sh](tier1/toggle_prerequisites.sh) | A toggle whose app needs another toggle's tool installing nothing because that toggle is off, owner decision 55: `toggle_prerequisites` in `group_vars/all.yaml` losing the entry that gives `install_gradle` the needs `install_java`, `site.yaml`, `verify_install.yaml`, the SDKMAN block of `sdk_manager` or the list `site.yaml` names when `env_variables` failed not reading [../setup/ansible/tasks/toggle_prerequisites.yaml](../setup/ansible/tasks/toggle_prerequisites.yaml), a full or picked-apps run with `install_gradle` on and `install_java` off on Debian, Ubuntu or Fedora that does not install the default Java alone and Gradle through SDKMAN, write `JAVA_HOME`, `GRADLE_USER_HOME` and the SDKMAN shell init and expect SDKMAN, Java and Gradle in the verification, or that brings anything in on Arch, CachyOS or macOS, the verification not asking for all four per-version Java rows with `install_java` on and for the row of the `default_java` pin alone where Gradle brought Java in, and the plan `setup.sh` prints not naming Java as brought in by Gradle on exactly those systems. Until 2026-11-16 such a run installed no Gradle and no Java and reported nothing, `docs/regression_ledger.md` 10.351, and until 2026-11-21 its verification printed the default Java it had installed as `not requested`, 10.367 |
| [tier1/picked_apps_base_needs.sh](tier1/picked_apps_base_needs.sh) | A picked-apps run that does base work no picked app needs, owner decision 42: `picked_apps_base_needs` in `group_vars/all.yaml` naming an undeclared toggle or an unknown manager, missing a package of `companion_packages.system_core`, of the literal lists of `debian_core` and `arch_core`, contrib-non-free, multilib or paru, or holding a key nothing reads, a lifted run of the base work of `system_core`, `debian_core` and `arch_core` that installs or does more or less than a picked Gradle, Steam or Arch User Repository app and a full run need on Debian, Ubuntu, Fedora, Arch, CachyOS and macOS, `verify_install.yaml` asking for Flathub when no picked app needed it, and a task that calls git, curl, gpg, unzip or zip in a picked-apps run under no toggle that needs the tool, unless [tier1/picked_apps_base_needs_allowed.txt](tier1/picked_apps_base_needs_allowed.txt) says why. Until 2026-11-21 `--software none --enable install_gradle` also installed gnupg, flatpak, git and locales on Debian and Ubuntu and five packages on Fedora, and added Flathub, `docs/regression_ledger.md` 10.363 |
| [tier1/changed_when_truth.sh](tier1/changed_when_truth.sh) | A task with `changed_when: false` that runs a command holding a word that changes the machine, or a module that changes it, without a line of [tier1/changed_when_false_allowed.txt](tier1/changed_when_false_allowed.txt) saying why the claim is true, a stale line of that file, and one of the fourteen tasks 10.364 fixed losing the register its `changed_when` reads. Until 2026-11-21 the Flathub remote, the runtime, snap revision, Homebrew version and orphan removals of the cleanup, the udev reload and several desktop settings reported ok when they changed the machine, `docs/regression_ledger.md` 10.364 |
| [tier1/gradle_starts.sh](tier1/gradle_starts.sh) | A verification that counts Gradle as installed when `gradle --version` does not start, owner decision of 2026-11-21: `verify_install.yaml` losing the one task that runs `gradle --version` as `non_root_user` from a login shell under `ih_timeout` with its input closed, the task that reads it into `ih_start_checks`, the assertion "Assert Gradle starts and names its version and the JVM it runs on", the `start_check` of the `gradle (via SDKMAN)` row, or the `DOES NOT START` of the per-application table and the outside-package-manager report, and those tasks, run as shipped against a fake `gradle` for every case of [tier1/gradle_version_fixtures/cases.txt](tier1/gradle_version_fixtures/cases.txt), a hung one and `install_gradle` off, giving another answer, note, assertion result or row. Until 2026-11-21 a Gradle with no usable Java passed the verification on every system, `docs/regression_ledger.md` 10.368 |
| [tier1/grub_nvram_ids.sh](tier1/grub_nvram_ids.sh) | Removing a distribution's GRUB leaving the NVRAM boot entries that load it, or deleting another: "Map distro to its GRUB EFI directory name" and the tasks from "Dump NVRAM boot entries verbosely" to "Remove stale GRUB NVRAM entries for this distro" in [../setup/ansible/roles/systemd_boot/tasks/remove_grub.yaml](../setup/ansible/roles/systemd_boot/tasks/remove_grub.yaml), run as shipped for Ubuntu, Debian, Arch Linux, Fedora, CentOS and Linux Mint against a fake `efibootmgr` proven to be the one the play finds, finding other Boot IDs than those whose loader path lies in `\EFI\<the distribution's folder>\`, in the `File(...)` form efivar wrote before 38 or the bare form after, or deleting other entries. Until 2026-11-21 the task doubled its backslashes and deleted nothing on any machine, `docs/regression_ledger.md` 10.371 |
| [tier1/session_env_path.sh](tier1/session_env_path.sh) | "Name what the desktop session environment would be missing" in [../setup/ansible/verify_install.yaml](../setup/ansible/verify_install.yaml), run as shipped on the lines the Debian trixie systemd environment generator printed, naming other variables or PATH entries as missing than those absent, for a quoted PATH, an unquoted one or none. Until 2026-11-21 a PATH holding a space came back quoted and every PATH entry was named missing, `docs/regression_ledger.md` 10.373 |
| [tier1/jinja_regex_backslashes.sh](tier1/jinja_regex_backslashes.sh) | A Jinja string literal in a YAML file or template under `setup/ansible/`, read the way YAML reads it, that a regex filter or test gets with an even run of backslashes before a digit or `g<`, or with four backslashes or more. A Jinja literal keeps every backslash in every ansible-core `setup/setup.sh` accepts, so such a literal is never the group reference or the single backslash it was meant to be, defect class 23 of `docs/regression_ledger.md`, 10.370 to 10.373 |
| [tier1/top_level_facts.sh](tier1/top_level_facts.sh) | A fact read as a top-level `ansible_<fact>` variable in a YAML file or template under `setup/ansible/`, `tier1/` or `tier3/`, parsed with Jinja's own parser: a bare name, a name read through `hostvars`, `vars` or `lookup('vars')`, an `ansible_facts` key with the `ansible_` prefix, a `set_fact`, `vars`, `register` or `loop_var` that defines such a name, and a fixture under `lib/` or `tier1/` that hands a lifted task one. A name is allowed only when it is a magic or connection variable of the Ansible documentation, a name in `MAGIC_VARIABLE_MAPPING` of the installed ansible-core, or `ansible_failed_task` or `ansible_failed_result`. It fails a name of `OS_VARIABLES` or a key of `OS_FACT_KEYS` in [../setup/ansible/callback_plugins/dual_logger.py](../setup/ansible/callback_plugins/dual_logger.py) that no `when` condition of the playbook reads, a variable of `OS_VARIABLES` that [../setup/ansible/tasks/derive_os_facts.yaml](../setup/ansible/tasks/derive_os_facts.yaml) does not set, and a name that file sets or an `ansible_facts` key that a condition reads and the callback does not declare, `docs/regression_ledger.md` 10.384 and 10.385. It also runs ansible-playbook with `ANSIBLE_INJECT_FACT_VARS=False`, which [lib/common.sh](lib/common.sh) exports for every check, so every lifted task any check runs reads facts the way ansible-core 2.24 will give them, and fails when the setting is not in force, when [../setup/ansible/ansible.cfg](../setup/ansible/ansible.cfg) alone, the file every run setup.sh starts reads, leaves the facts injected, when `non_root_user` of `group_vars/all.yaml` does not render, when a key the playbook reads through `ansible_facts` is not one the gate's facts carry, and when a top-level name the reader found resolves. GitHub runs 44334164246 and 44334171501 printed `INJECT_FACTS_AS_VARS default to True is deprecated` for `group_vars/all.yaml:199:16`, and eighteen reads would have stopped the play, `docs/regression_ledger.md` 10.379. A fact a task gets back from its module carries no prefix, `getent_group` from getent and `pkg_mgr` from the dnf action, so the check resolves the module of every task with the plugin loader of the installed ansible-core, takes the names it returns from the module's RETURN documentation under `ansible_facts` and from the constant keys the module or its action plugin hands back there, and fails such a name read as a variable of its own, through `hostvars`, `vars` or `lookup('vars')`. A third play derives the OS names and loads `os_dict` through the shipped tasks, runs every getent task of `setup/ansible/` and `tier3/` as written without its `when` and `become`, and fails when a fact it returned is a variable of its own or a read of one does not render. GitHub run 44888888366 stopped on `'getent_group' is undefined` on five systems, `docs/regression_ledger.md` 10.389 |
| [tier1/os_skip_labels.sh](tier1/os_skip_labels.sh) | A skip the callback leaves out of `installation_full.log` and `installation_skipped.log` as not for this OS when something other than the operating system decided it, and a skip the operating system alone decided that reaches either log. It drives the real hooks of [../setup/ansible/callback_plugins/dual_logger.py](../setup/ansible/callback_plugins/dual_logger.py) with conditions that read only OS names, toggles, an OS test joined to a toggle with either side false, a false condition handed as a list, a task named after a package manager and a loop whose every item was for another OS, hands it every `when` condition under `setup/ansible/`, and runs a real play through the callback with the shipped `derive_os_facts.yaml`. The callback hid none of the 193 conditions that test the family through `ih_family` or `ih_base` and none of the 60 that test only `ansible_facts['system']`, and hid every skip of a task named after a package manager whatever its condition said, `docs/regression_ledger.md` 10.385 and 10.387 |
| [tier1/owner_facing_messages.sh](tier1/owner_facing_messages.sh) | A message the playbook writes for the owner that reaches only `installation_full.log`: a command, shell, raw or script task named Show, Print or Display, whose ok output the callback never puts on the terminal, a debug task named Show, Print, Display, Surface or Warn, or a debug task in a rescue, whose message carries no `[WARN]`, `[ERROR]` or `[FATAL]`. After commit 37aeb15 pacman's record of an AUR package that claimed success and was absent, and twelve role rescue messages in site.yaml, no longer reached the terminal, docs/regression_ledger.md 10.294 |
| [tier1/polkit_admin_group.sh](tier1/polkit_admin_group.sh) | A PolicyKit rule under setup/ansible that names its group as a quoted literal rather than `"{{ os_dict.<key> }}"`, or a Linux family dictionary in `vars/` that does not define the key such a rule reads. The hibernation rule allowed `sudo`, a group Arch, CachyOS and Fedora do not have, so it never matched there, docs/regression_ledger.md 10.295 |
| [tier1/run_records_table.sh](tier1/run_records_table.sh) | A file [tier3/container.sh](tier3/container.sh) writes into a tier 3 run directory with no row in "Run records" below, or a row for a file it never writes. The table named five of the nineteen, docs/regression_ledger.md 10.297 |
| [tier1/workflow_file_names.sh](tier1/workflow_file_names.sh) | A file anywhere in the repository that names a workflow under [../.github/workflows/](../.github/workflows/) with `.yml` or `.yaml` when its file has the other extension, which leads a reader to a file that does not exist and gives `gh workflow run` a name it cannot find. The header of [../.github/workflows/e2e-matrix.yml](../.github/workflows/e2e-matrix.yml) gave the single platform workflow the wrong extension seven times, docs/regression_ledger.md 10.284 and 10.299. The ledger is left out by name, because its entries quote the tree of their day |
| [tier1/repeated_comment_blocks.sh](tier1/repeated_comment_blocks.sh) | A comment block in a script, workflow or Dockerfile under `.github/`, `e2e/` or `setup/` that repeats the block right before it, with only blank lines between them or as the same lines twice over in one block. The `linux-e2e` job of [../.github/workflows/e2e-manual.yaml](../.github/workflows/e2e-manual.yaml) carried its unix_chkpwd AppArmor comment twice in a row, docs/regression_ledger.md 10.284 and 10.299 |
| [tier1/workflow_windows_backup_artefact.sh](tier1/workflow_windows_backup_artefact.sh) | A workflow job that starts `setup.ps1` to install, found the way `workflow_windows_pester` finds it, with no later step under `if: always()` that copies `%LOCALAPPDATA%\installation-helper\backup`, or with no `actions/upload-artifact` step after that copy, under `if: always()`, whose path ends in a folder the copy step names. Until 2026-11-13 no Windows job kept the configuration backup a run made, so it was lost with the runner, docs/regression_ledger.md 10.334 and 10.336 |
| [tier1/workflow_windows_runner_gradle.sh](tier1/workflow_windows_runner_gradle.sh) | A workflow job that installs software with `setup.ps1`, found the way `workflow_windows_pester` finds it, that does not run [../.github/actions/remove-runner-gradle-java/action.yml](../.github/actions/remove-runner-gradle-java/action.yml) before the wizard, or runs it under `continue-on-error` or an `if`, and an action that stops uninstalling the Chocolatey gradle, clearing `JAVA_HOME` and `GRADLE_HOME` or throwing when `Get-Command` still finds gradle or java. A run with `-Software none` and no `install_` key installs no software and needs none. The runner image ships Gradle 9.8.2 through Chocolatey and five JDKs, so the Gradle-only Windows run 44334176847 printed `gradle v9.8.2 already installed.` and `Chocolatey installed 0/1 packages.`, docs/regression_ledger.md 10.377 |
| [tier1/workflow_triggers.sh](tier1/workflow_triggers.sh) | A workflow under `.github/workflows/`, or a workflow a fenced YAML block of a markdown file shows, that starts on anything but `workflow_dispatch` or `workflow_call`, or that has no `on:`. The ledger and the agent tooling folders generated from agent-standards are left out by name. The CI sketch of [../openspec/schemas/e2e-runbooks/INTEGRATION.md](../openspec/schemas/e2e-runbooks/INTEGRATION.md), which a project copies, started its sweep on a daily `schedule:` beside `workflow_dispatch`, `docs/regression_ledger.md` 10.382 |
| [tier1/workflow_action_pins.sh](tier1/workflow_action_pins.sh) | A `uses:` under `.github/workflows/` or `.github/actions/` that names an action or a reusable workflow of another repository by a tag, a branch or a short SHA, or by a 40 character commit SHA on a line that does not end in `# vX.Y.Z`. Every workflow named `actions/checkout`, `actions/upload-artifact` and `actions/download-artifact` by the moving tag `v4`, which runs on Node.js 20, so every job of run 44334176847 warned `Node.js 20 is deprecated`, docs/regression_ledger.md 10.376 |
| [tier1/config_backup_coverage.sh](tier1/config_backup_coverage.sh) | A task under `setup/ansible/` that writes a file in a home directory or under `/etc` with no copy of it in the run's configuration backup: a path that `ih_config_files` in [../setup/ansible/group_vars/all.yaml](../setup/ansible/group_vars/all.yaml), the repository sets and the includes of [../setup/ansible/tasks/config_backup.yaml](../setup/ansible/tasks/config_backup.yaml) do not name and [tier1/config_backup_targets.txt](tier1/config_backup_targets.txt) does not explain, an entry no task writes, a stale line of that file, the backup or its report unwired from [../setup/ansible/site.yaml](../setup/ansible/site.yaml) or the run summary, a task that forces a mode on a file or folder in the home directory, and a task that ends the play with `end_host`, `end_play` or `end_batch` before the sudoers grant is removed and the summary is printed. A run changed `~/.zshenv`, moved 50-dev.conf aside and wrote 990-dev.conf with no copy and no notice, docs/regression_ledger.md 10.303, and 34 tasks forced a mode on such files, 10.309. It also runs the Konsave listing of `configure_kde.yaml` on the shipped profile in throwaway home folders and fails when it leaves out a file the save or export section writes, or names an export file that already holds what konsave writes, because the backup read the save section alone until 2026-11-14, 10.349. It runs that listing, the backup and the report with ansible-playbook on a fixture home and fails when a run under `--check` fails or writes a backup, 10.355, or when a symbolic link the run replaces is not kept as that link or the file a run writes through a link is not the one listed, 10.357, or when a link the run points elsewhere is not kept as the link it was and listed as changed, 10.372 |
| [tier1/konsave_apply_errors.sh](tier1/konsave_apply_errors.sh) | "Import and apply Konsave profile" in [../setup/ansible/roles/kde_plasma_setup/tasks/configure_kde.yaml](../setup/ansible/roles/kde_plasma_setup/tasks/configure_kde.yaml) passing when konsave reported a failure. konsave catches its own errors, prints them as `Konsave: <error>` and exits 0, and the task read the exit code alone and ran the apply after a failed import, docs/regression_ledger.md 10.356. The check runs the shipped task against a fake konsave proven to be the one PATH finds, and the task must pass on the output of a real run, pass twice in a row with the second run removing and importing the profile again, 10.358, and fail on an error line on either stream or a failed import |
| [tier1/forced_failure_assertions.sh](tier1/forced_failure_assertions.sh) | A forced-failure assertion in [tier3/container.sh](tier3/container.sh) that fails over a rescue that worked. GitHub sweep run 38107292439 failed that scenario on Arch, CachyOS and Fedora that way: Lens was matched as the whole skipped-repository sentence when tailscale was in the same list, and the paru injection let the Arch User Repository server decide whether the clone or the build failed. It drives `log_list_names` from container.sh over that run's own lines and requires the paru address to be under `.invalid` |
| [tier1/winget_scope_pins.sh](tier1/winget_scope_pins.sh) | A winget mapping that leaves the installer to winget although its manifest offers a user and a machine installer, or a user one beside unscoped ones. The wizard runs elevated, and Bruno, CurseForge and then Lens in GitHub sweep run 38107292439 failed while winget chose. The list of such packages is [tier1/winget_scoped_packages.txt](tier1/winget_scoped_packages.txt), which tier 2 reads again from winget-pkgs. It also fails a machine pin whose `installer_type` is missing or differs from the type winget selects for `--scope machine`, because that type decides whether the wizard runs winget elevated, and an msix or portable sent to an unelevated winget dies on `APPINSTALLER_CLI_ERROR_COMMAND_REQUIRES_ADMIN`. Last, it runs the tier 2 selection model offline against a stand-in `gh` and two manifest fixtures, and fails unless a user-scope appx wins over a machine nullsoft with no type requested, as Bitwarden 2026.11.0's did in runs 44888888366 and 44888890545, and a requested `--installer-type` filters every other type out, docs/regression_ledger.md 10.392 |
| [tier1/repo_metadata_keys.sh](tier1/repo_metadata_keys.sh) | A dnf repository with `repo_gpgcheck` whose metadata check would stop at a key prompt, or whose key would be accepted unchecked. Every `dnf makecache` must pass `-y`, which GitHub sweep run 38107292439 lacked on every Fedora scenario, and because `-y` accepts any key, `gpgkey` must be a local file that the same block downloaded from a pin and compared by fingerprint with a pin before the repository is written |
| [tier1/manual_windows_install.sh](tier1/manual_windows_install.sh) | The by-hand Windows route drifting from [../setup/ansible/vars/Windows.yaml](../setup/ansible/vars/Windows.yaml). By 2026-10-11 [../docs/manual/windows/install.ps1](../docs/manual/windows/install.ps1) still installed BillStewart.SyncthingWindowsSetup, ShiningLight.OpenSSL.Light and a retired Store id, missed fourteen mapped packages and pinned no scope at all. It fails when the script's package table differs from the mappings on by default in id, manager, source, scope, installer type, version or machine condition, when the script's elevated installer types, Syncthing firewall rules or logon shortcut arguments differ from setup/windows/WindowsSoftware.ps1, when [../docs/manual/windows/windows_manual_install.md](../docs/manual/windows/windows_manual_install.md) lacks the exact install command of a mapping, `--installer-type` included for a mapping that names one (docs/regression_ledger.md 10.391), or carries one for a package or flag the mapping file does not name, such as a Chocolatey version no mapping pins, when a row whose install needs an elevated winget does not say so, when a Windows command in [../setup/software.md](../setup/software.md) names a package neither the mapping file nor setup/windows/WindowsCustomInstalls.ps1 installs, and when anything under `setup/`, `docs/manual/`, the workflows, tier 2, tier 3, the Pester suite or the manual test matrix passes `--local-only`, which Chocolatey 2 removed from `choco list` |
| [tier1/manual_linux_install.sh](tier1/manual_linux_install.sh) | The by-hand Linux route drifting from [../setup/ansible/vars/Archlinux.yaml](../setup/ansible/vars/Archlinux.yaml), [../setup/ansible/vars/Debian.yaml](../setup/ansible/vars/Debian.yaml) and [../setup/ansible/vars/RedHat.yaml](../setup/ansible/vars/RedHat.yaml), each with its derivatives merged over it. By 2026-10-15 none of the three scripts under [../docs/manual/](../docs/manual/) installed OpenCode desktop, the Arch and Fedora ones lacked PuTTY, none installed Podman Desktop or OpenRazer, and all three installed a Dart the playbook does not install on Linux. It fails when a script or its `*_manual_install.md` guide lacks a pacman, aur, apt, apt_url, dnf, dnf_url, flatpak or snap mapping that is on by default, comparing apt_url and dnf_url by the pinned download location, when a script installs a name no mapping on by default has, when a guide installs a name no mapping has at all, and when a line of [tier1/manual_linux_install_allowed.txt](tier1/manual_linux_install_allowed.txt), the documented differences, names a playbook file that no longer installs it or is used by nothing. It also fails a script or guide that installs Docker and never runs `sudo systemctl enable --now docker`, and a `usermod` or `systemctl` line in a script with no `|| printf '   Skipped: ...'`, which under `set -e` ends the script before it lists what did not install. It also fails a guide whose KiCad 9 menu entry, written with `printf`, differs from `kicad9_launchers` in [../setup/ansible/group_vars/all.yaml](../setup/ansible/group_vars/all.yaml) in Name, Comment, the arguments after the AppImage on its Exec line or StartupWMClass, and a guide that carries no such line |
| [tier1/batched_managers.sh](tier1/batched_managers.sh) | A package manager handed several packages in one call, in the software installer, in any other task file, or in the manual install scripts and the guides' fenced code blocks and inline commands under [../docs/manual/](../docs/manual/). One call has one exit code, so one package that fails loses the whole set and nothing can name it. The macOS manual script's single `brew install` installed nothing at all over one bad name, see the ledger's 10.25 |
| [tier1/pacman_partial_refresh.sh](tier1/pacman_partial_refresh.sh) | A pacman call that refreshes the package index and installs a package in the same invocation without upgrading the system, the partial upgrade the Arch wiki warns against, in any task file or shell script under `setup/`, or a refresh with no upgrade that a later install follows in a shell script or a fenced code block under [../docs/manual/](../docs/manual/) |
| [tier1/package_retry_rule.sh](tier1/package_retry_rule.sh) | A package manager that does not follow the one retry rule: an apt, dnf, pacman, flatpak, snap or Homebrew install under `setup/ansible` that does not go through `setup/ansible/tasks/install_role_packages.yaml`, a manager with no index to refresh (the AUR, npm, pip, SDKMAN, nvm, sdkmanager) that does not retry four times twenty seconds apart, the shared file running against fake managers and failing to try once without a refresh, wait, refresh that manager's index, retry, four attempts and name what never installed, an apt attempt whose maintainer script fails leaving dpkg unusable for the next package instead of running `dpkg --configure -a` and having apt remove and name what that cannot finish, or `install_one` in a `docs/manual/<os>/install.sh` doing any of that differently |
| [tier1/imported_agent_artifacts.sh](tier1/imported_agent_artifacts.sh) | A stale copy of what is pulled from agent-standards: the OpenCode and Kilo Code plugin treating the main thread as a subagent, not default-exporting `{ id, server, setup }` so OpenCode 2.x loads nothing, or a read-only subagent without `permission` deny for edit and bash. Found by measurement on 2026-10-13 after the three had shipped. It runs the real plugin when Node is installed and asserts a main-thread write is refused. |
| [tier1/checklist_labels.sh](tier1/checklist_labels.sh) | A comma in a label the bash wizard shows on its software checklist. gum splits the comma-joined `--selected` value on every comma, so the toggle shows unticked although it is on, and `setup_zsh`, on by default, was turned off by pressing Enter. It also compares `LABEL_OVERRIDES` in setup.sh with `$LabelOverrides` in setup.ps1: a key both wizards can show must carry the same label in both, a key a table carries that its own wizard can never offer fails by name, and a `$LabelOverrides` line that does not read as a single-quoted `'key' = 'label'` entry fails instead of being skipped. See docs/regression_ledger.md 10.36 |
| [tier1/name_lookup_retries.sh](tier1/name_lookup_retries.sh) | A tier 2 name check calling a name missing on anything but a definite 404 or 410 from the index, or a lookup that never got a definite answer passing quietly. `check_brew` once read a 503 from formulae.brew.sh as `1 of 19 names do not exist / minikube` while the same URL answered 200 right after. The real `check_brew` and `check_pacman` are sourced out of [tier2/resolve_packages.sh](tier2/resolve_packages.sh) and run against a stand-in curl that answers 503 then 200, a timeout then 200, 404, 503 on every attempt, and archlinux.org's throttled empty body |
| [tier1/capability_index_parity.sh](tier1/capability_index_parity.sh) | The tables in `openspec/changes/add-playbook-e2e-capability-tests/` (`test-spec.md`, `proposal.md`, `tasks-template.md`) naming a different set of capability numbers and names from the index in [testing/README.md](testing/README.md). They still described capability 30 as smoke and had no row for 90 after the index had changed both |
| [tier1/compose_and_docs.sh](tier1/compose_and_docs.sh) | A compose file under `local-dev/` or `homelab/` that docker refuses, a service with nothing to run, and a relative markdown link anywhere in the repository that names a file which does not exist, or a heading anchor no heading produces. Until 2026-10-15 it read only `local-dev/` and `homelab/` with grep, and pointed at the rest of the tree it found six links to four files deleted between 2026-08-20 and 2026-09-02, in `docs/` and `openspec/`. It reads every markdown file git would ship, tracked or new, so ignored trees such as `e2e/runs/` are never read. A path must match in case as well, because GitHub serves a case-sensitive tree. Files under `openspec/schemas/*/templates/` are left out by name, because their links resolve from where they are copied to. A link to a path an open change plans to create is listed in [tier1/doc_links_allowed.txt](tier1/doc_links_allowed.txt) with the reason, and an entry whose target exists or that nothing links any more fails |
| [tier1/shell_syntax.sh](tier1/shell_syntax.sh) | A shell script that does not parse under `bash -n`, or a ShellCheck warning, which passed every local run while ShellCheck was optional and failed the GitHub sweep. Nothing has to be installed: `pinned_shellcheck` in [lib/common.sh](lib/common.sh) uses a `shellcheck` on PATH only at the version pinned in `setup/pinned_values/pinned_values.toml`, and otherwise downloads that release for the current shell into the ignored `e2e/.cache/shellcheck/`, checks its pinned SHA-256 on every run and reuses it. With no network on the first run, or an archive that does not match, the assertion fails rather than skipping |
| [tier2/rpm_file_conflicts.sh](tier2/rpm_file_conflicts.sh) | Two packages of the default Fedora set claiming the same file, downloaded in fedora:44 and listed with `rpm -qp`, about 95 seconds. It runs only on a GitHub-hosted runner (owner decision 91), in the sweep's stage 1 job `Tier 1 checks` through `bash e2e/run.sh --tier 2 --only rpm_file_conflicts`, and anywhere else it reports one SKIP and downloads nothing, because its downloads filled the owner's Docker disk on 2026-10-22 |
| [tier2/pacman_database_check.sh](tier2/pacman_database_check.sh) | The software installer's pacman consistency check failing on CachyOS. It reads the task's own command out of `dynamic_install.yaml` and runs it in the pinned CachyOS image with CachyOS's `CACHY_UPDATE_NOTICE` marker in the local database: it must find no error there, leave the marker in place, and name `readline` as missing once that record is removed, while a bare `pacman -Dk` must still fail on the marker |
| [tier2/resolve_cask_downloads.sh](tier2/resolve_cask_downloads.sh) | A Homebrew cask the macOS mapping installs whose download is gone while the cask itself still exists. It reads every cask's entry on formulae.brew.sh, takes `url` and every macOS `url` under `variations` its `depends_on.arch` allows for macOS 14 Sonoma or newer, the oldest release this project supports, and fails on a 4xx answer naming the cask, the address and the status, and on a variation key that names no macOS release it knows. tor-browser 16.0 answered 302 and then 404 and failed GitHub-hosted macOS run 42791651164 while every name check passed, docs/regression_ledger.md 10.257 |
| [tier2/arch_ansible_core_range.sh](tier2/arch_ansible_core_range.sh) | Arch Linux shipping an ansible-core outside the range `setup/setup.sh` accepts, which refuses every Arch and CachyOS machine, because CachyOS takes ansible-core from Arch extra. It asks `https://archlinux.org/packages/search/json/?name=ansible-core` through `http_ask`, takes the `pkgver` of the entry in extra, compares it with `ANSIBLE_CORE_MIN_VERSION` and `ANSIBLE_CORE_MAX_VERSION_EXCLUSIVE` read out of setup.sh with setup.sh's own `version_lt`, and fails naming the version and the range. extra moved to 2.22.0-1 on 2026-11-03 under a ceiling of 2.22.0, and the tier 3 Arch image failed its base check on GitHub run 42791629177, docs/regression_ledger.md 10.263 |

That table is a selection, not the gate. The complete list, one paragraph per check with the defect it was written against, is [testing/10-wizard-toggle-parse-test.md](testing/10-wizard-toggle-parse-test.md), and the gate prints its own tally when it runs.

Each of these was written against a defect that had already shipped, and each was verified to fail on the code from before its fix. A check that has never been seen to fail is not a check, it is decoration.

Intended no-ops are listed with a reason in [tier1/documented_no_ops.txt](tier1/documented_no_ops.txt). Anything not listed there is treated as a defect. The check also flags stale entries, because forgiving a toggle that has since gained a real mapping would hide it breaking later.

---

### What tier 2 checks

Every package name in [setup/ansible/vars/](../setup/ansible/vars/) is resolved against the real index for its package manager, and so is every package name written directly into a role task. Nothing is installed anywhere.

Covered without a container: Arch official repositories, the Arch User Repository, Flathub, Homebrew formulae and casks, Chocolatey, and winget.

Those over HTTP call a name missing only on a definite answer, a 404 or a 410, or an empty results list from archlinux.org. A timeout, a 5xx, a 429 or archlinux.org's throttled empty body is asked again, up to four times with a growing pause, by `http_ask` in [lib/http_ask.sh](lib/http_ask.sh), and a lookup that never gets a definite answer fails as `could not be checked` with the URL and what came back. It used to be one request, so a 503 from formulae.brew.sh read as `Homebrew brew: 1 of 19 names do not exist / minikube` while the same URL answered 200 right after.

Covered inside a throwaway container: apt and dnf. Both need a package index, so the check queries it inside the same pinned base image the tier 3 scenarios use, read out of [tier3/](tier3/)'s Dockerfiles so the check and the scenarios cannot drift apart. The container is asked and thrown away, and nothing is installed in it.

Every apt repository the playbook writes is asked as well, by [tier2/resolve_apt_repositories.sh](tier2/resolve_apt_repositories.sh): each line that depends on the release or the lineage, and each signing key downloaded for one, is rendered for the Debian 13, Ubuntu 26.04, Linux Mint 22 and 22.2, LMDE 6 and 7 and Pop!_OS 22.04 fixtures through [lib/apt_repositories.sh](lib/apt_repositories.sh), the rendering tier 1's `apt_vendor_repositories` asserts on, and the vendor is asked for `dists/<suite>/InRelease`, then `Release`, or for the key itself. A derivative's own codename, `zara` or `gigi`, answers 404 at Docker, Tailscale and HashiCorp alike, and that is what this catches.

The ansible-core Arch ships is asked as well, by [tier2/arch_ansible_core_range.sh](tier2/arch_ansible_core_range.sh). Arch is rolling and CachyOS takes ansible-core from Arch extra, so the version extra carries is the one every Arch and CachyOS machine runs setup.sh with, and it must sit inside the range `ANSIBLE_CORE_MIN_VERSION` to `ANSIBLE_CORE_MAX_VERSION_EXCLUSIVE` that setup.sh accepts. The lookup goes through `http_ask` like the name checks, so a lookup with no definite answer fails as `could not be checked`.

One tier 2 check runs only on a GitHub-hosted runner: [tier2/rpm_file_conflicts.sh](tier2/rpm_file_conflicts.sh) downloads about two dozen Fedora packages, and on 2026-10-22 that filled the disk Docker writes to on the owner's computer. Anywhere else it reports one SKIP and downloads nothing. The sweep runs it alone in stage 1:

```bash
bash e2e/run.sh --tier 2 --only rpm_file_conflicts
```

A derivative's dictionary under [setup/ansible/vars/derivatives/](../setup/ansible/vars/derivatives/) is resolved the same way. CachyOS maps the gaming suite to `cachyos-gaming-applications` from its own repository, which archlinux.org does not carry, so the Arch pacman names with the CachyOS entries merged over them, the set [setup/ansible/tasks/load_os_dict.yaml](../setup/ansible/tasks/load_os_dict.yaml) hands the playbook, are asked with `pacman -Si` inside the CachyOS image. Flathub and AUR names in a derivative file go through the HTTP checks above. Every derivative is merged over `vars/Archlinux.yaml`, so one whose `e2e/tier3/<id>.Dockerfile` is missing or never runs pacman fails by name rather than being checked against the wrong family, and tier 1's `derivative_merge.sh` holds the bash merge to the real one.

This used to say apt and dnf were not covered on purpose, which left the 35 apt names and the 35 dnf names in the dictionaries resolved by nothing at all, on the two families most people run. The reasoning behind that gap was real: many of those names come from repositories the playbook adds while it runs, so asking a stock image about them reports failures for packages that are fine. The answer is [tier2/runtime_repo_packages.txt](tier2/runtime_repo_packages.txt), which forgives exactly those names with a reason each, and which is itself checked for entries that have gone stale in both directions, one that now resolves without the repository and one that nothing asks for any more.

Debian and Ubuntu are both asked, against their own images, because their answers differ. Debian trixie ships its own kubectl and Ubuntu 26.04 does not, and openrazer-meta is packaged by both while Fedora has no such package. Asking one of them and assuming the other is the mistake that put four entries in the regression ledger.

winget resolves two ways. The better one asks winget itself with `winget show --id <id> --exact`, which queries the source the installer will actually use, has no request budget, and answers the real question. It needs no setup and it is reachable from Git Bash and, measured on 2026-08-20, from WSL as well, because the Store `winget.exe` runs through interop and answers there. The check decides by running a candidate rather than by trusting a shell, so it takes that path wherever it works. The fallback looks for each manifest directory in `microsoft/winget-pkgs`, which needs an authenticated `gh` because unauthenticated GitHub allows 60 requests an hour and there are more ids than that.

```bash
gh auth login
```

With neither available the check reports SKIP and names the count it did not resolve. That mattered: WSL was the documented way to run the gate and `gh` was not authenticated, so all 82 mapped ids went unresolved by anything for as long as the check existed. Run from Git Bash it now resolves 75 manifest ids against the CLI, the other 7 being Microsoft Store product ids which are not winget manifests at all.

Note the two paths do not prove exactly the same thing. A manifest existing upstream is not quite the same as an id resolving on a machine, whose sources can be stale.

Every pinned download location in [../setup/pinned_values/pinned_values.toml](../setup/pinned_values/pinned_values.toml) is asked as well, by [tier2/resolve_pinned_urls.sh](tier2/resolve_pinned_urls.sh), with a HEAD request and then a one-byte ranged GET, and only a 404 or a 410 fails it. A pin ending `_base` or `_repo` is not a file and is not asked, so a location the playbook builds from such a pin is added by the check from the same sources the playbook reads: the six KiCad 9 icons, `kicad9_icon_base` followed by `/<tool>.svg` for each entry of `kicad9_launchers` in [../setup/ansible/group_vars/all.yaml](../setup/ansible/group_vars/all.yaml), as `custom_installs.yaml` downloads them (docs/regression_ledger.md 10.230).

The probe itself, the HEAD request, the ranged GET, the retry of a location that gave no answer and the statuses that read as alive or gone, is `url_verdict` in [lib/http_ask.sh](lib/http_ask.sh), and a second check uses it for the file every Homebrew cask downloads. [tier2/resolve_cask_downloads.sh](tier2/resolve_cask_downloads.sh) reads `https://formulae.brew.sh/api/cask/<token>.json` for every `brew_cask` mapping in [../setup/ansible/vars/Darwin.yaml](../setup/ansible/vars/Darwin.yaml) and every `companion_packages` name the cask index knows, takes `url` and the `url` of every macOS entry under `variations`, where the Apple Silicon and Intel builds and the macOS releases differ, and asks each address with the user agent, referer, headers and cookies the cask's `url_specs` ask brew to send. A 4xx answer to the ranged GET fails it, naming the cask, the address and the status, because brew downloads a cask with no session and gets the same answer. A variation whose name ends in `_linux` is not asked, because this project installs casks only on macOS, and neither is a variation for an architecture the cask's `depends_on.arch` rules out, which brew never downloads: lm-studio declares arm64 and still lists Intel addresses that answer 404. Nor is a variation for a macOS release older than macOS 14 Sonoma, the oldest release this project supports by the owner's decision of 2026-11-10, so slack's `big_sur` and `arm64_big_sur` addresses, which answer 403, are out of scope (docs/regression_ledger.md 10.261). Both kinds of variation not asked are named in a dim line. The release of each variation key comes from `MACOS_RELEASES` in the check, Homebrew's own table from `Library/Homebrew/macos_version.rb`, `big_sur` 11 to `golden_gate` 27 with or without the `arm64_` prefix, and a key that names no release there fails the check with the cask and the key, so a new macOS is added to the table rather than skipped unseen. A 429, a 5xx or a network fault is a SKIP naming the cask and the host. The name check above passes a cask whose file is gone, and on 2026-11-10 that was tor-browser 16.0, whose address answered 302 and then 404 on GitHub-hosted macOS run 42791651164 (docs/regression_ledger.md 10.257).

A Chocolatey mapping that pins a version, `kicad9` for one, is asked once more for that version, at the feed's own entry for it, `https://community.chocolatey.org/api/v2/Packages(Id='<id>',Version='<version>')`, and only an answer that names the version counts, because the wizard runs `choco install <id> --version <version> --pin` and a version the feed does not serve fails the install while the id still resolves.

winget scopes are read only one way, through `gh`, because `winget show` prints no scope. Tier 2 reads the newest installer manifest of every mapped winget id and fails when the packages that offer a choice of scope or pin one, or the installer type winget selects for each of them under `--scope machine` with the mapping's `installer_type` passed as `--installer-type`, differ from [tier1/winget_scoped_packages.txt](tier1/winget_scoped_packages.txt), printing the live list to replace it with. Without an authenticated `gh` that result is a SKIP.

---

### The tier 3 scenarios

Every scenario but forced-failure reproduces a configuration the wizard can actually produce. The first six in the table below between them cover the wizard's whole output space, which is the desktop environment choice crossed with the three software paths, and picked-apps is the one run that installs only what it names. idempotency and forced-failure, in the second table, ask something about the run itself rather than about a selection.

| Scenario | Wizard path it reproduces |
|---|---|
| defaults | Step 2 "defaults", desktop environment "skip". What pressing Enter through the wizard gives you, and what `setup.sh --non-interactive` runs |
| all-software | Step 2 "customise", then select-all in the checklist |
| kde-full | Desktop environment "kde", action "full" |
| gnome-full | Desktop environment "gnome", action "full" |
| live-profile | Step 2 "profile", the Linux Live entry. The path a USB or live-session install takes |
| kde-configure-only | Desktop environment "kde", action "configure". The only combination where the configure tasks cannot assume their own install step just ran |
| picked-apps | `setup.sh --software none --enable install_kicad9`. A picked-apps run of one custom install and no mapped app. Its control key `e2e_expect_picked_apps_run: true` makes [tier3/container.sh](tier3/container.sh) assert on the disk that env_variables and the cache cleanup in `site.yaml` stayed out of the run, and the verification asks for KiCad 9 and every one of its menu entries in `/usr/local/share/applications` |

The all-software toggle list is generated at run time from [group_vars/](../setup/ansible/group_vars/) rather than written into the scenario file, so a newly added toggle is covered with no edit here. The exact list used is written into the run directory.

Both carry a control key that changes what [tier3/container.sh](tier3/container.sh) does rather than what the playbook installs. idempotency is still a wizard path, the one defaults reproduces, applied twice. forced-failure is the only scenario that is not one, because it sets variables the wizard never writes.

| Scenario | Control key | What it asks |
|---|---|---|
| idempotency | `e2e_run_twice: true` | The defaults configuration applied twice in one container. The second pass must report no changed task that is not named, with a reason, in [tier3/idempotent_changes_allowed.txt](tier3/idempotent_changes_allowed.txt). This is the defining property of a configuration tool and nothing here had ever asked for it: a task that reports changed with nothing left to do is either doing its work twice or misreporting it, and the second one destroys the only signal there is for telling a run that did something from a run that did nothing |
| forced-failure | `e2e_expect_failure: true` | A package name no repository has ever carried, injected over the batch the software installer computes for itself, so every distribution fails the same way. The verdicts invert: the run has to exit non-zero, name the failing task in the terminal summary and in `~/installation_errors.log`, and the verification has to refuse and say what is missing. Every one of those four mechanisms was proven once by a hand-made probe and then never exercised again, and a run that cannot report its own failure is worse than a run that fails |

Both scenarios explain their own reasoning in full at the top of their scenario files, including why the forced-failure injection is the one chosen and what the alternatives would have failed to cover.

---

### What a container cannot test

[tier3/container_limits.yaml](tier3/container_limits.yaml) turns off the toggles a container provably cannot satisfy, and the runner prints that list on every run so no scenario is mistaken for full coverage. The list is short on purpose: hibernation, bootloader installation, Waydroid, VirtualBox, VMware and Snapper, all of which need hardware or a kernel facility that belongs to the host.

What to do about them instead of nothing is [manual_test_matrix.md](manual_test_matrix.md), which covers every platform rather than only Linux: it names each untested thing, why the automation cannot reach it, whether a virtual machine is enough or real hardware is required, and a command whose output answers the question.

Everything merely slow or awkward stays enabled. Pre-suppressing something because it might fail is how a real defect becomes a silent gap, which is the failure this whole directory exists to stop.

Every scenario container gets `/dev/loop0` to `/dev/loop63` made with `mknod` right after it starts, by a step in [tier3/container.sh](tier3/container.sh), because Docker fills a privileged container's `/dev` once from the host's nodes and a host kernel that creates loop devices only on demand, `max_loop` 0 with `CONFIG_BLK_DEV_LOOP_MIN_COUNT=0`, otherwise hands snapd a loop device the container has no node for. See [ledger entry 10.37](../docs/regression_ledger.md#1037-snapd-could-not-mount-a-squashfs-image-in-a-test-container-because-the-containers-dev-never-gets-the-loop-devices-the-kernel-creates-after-it-starts).

Tier 3 scenario containers are privileged, and a privileged container changes the kernel of the machine that runs it: its kernel settings, its binary format table (binfmt_misc), its device events and its loaded modules. That is why tier 3 refuses to run anywhere but a GitHub-hosted runner, [lib/throwaway_machine.sh](lib/throwaway_machine.sh) decides that and [tier1/throwaway_machine_only.sh](tier1/throwaway_machine_only.sh) fails the gate if the refusal weakens, and why it must never run on the owner's computer, a virtual machine on it included. It changed the owner's own kernel four times, ledger entries 10.126 to 10.129.

A privileged container has no user namespace, so the kernel it reaches is the host's: the binary format table, udev, loaded modules, swap and every sysctl no namespace holds. Two of those were measured changing the owner's own machine. AppImageLauncher's Debian and Fedora packages registered `/usr/bin/AppImageLauncher` in the host's binary format table, so every other container lost the ability to start an AppImage and Arch could no longer build `lens-bin`. And an Arch defaults run on 2026-10-18 reloaded and triggered udev from inside the container, which replays an event for every host device. So [tier3/container.sh](tier3/container.sh) starts every scenario container like this:

1. In a private cgroup namespace, `--cgroupns=private`, with no bind of the host's `/sys/fs/cgroup`. On cgroup version 2 Docker mounts the container's own part of the cgroup tree there, writable because the container is privileged, so systemd manages that part and nothing above it.
2. With `container=docker` in its environment, so systemd knows it is in a container and leaves down every unit that declares `ConditionVirtualization=!container`. The guard requires `systemd-detect-virt --container` to answer `docker`.
3. With `/dev/null` bound read-only over each of these under `/etc/systemd/system`, which masks a unit whether or not the image ships it yet, and a package installed later cannot unmask: `proc-sys-fs-binfmt_misc.automount`, `proc-sys-fs-binfmt_misc.mount`, `systemd-udevd.service`, `systemd-udevd-control.socket`, `systemd-udevd-kernel.socket`, `systemd-udev-trigger.service`, `systemd-udev-settle.service`, `systemd-sysctl.service`, `procps.service`, `systemd-modules-load.service`, `systemd-timesyncd.service`, `systemd-pstore.service` and `systemd-zram-setup@.service`. The list is `MASKED_UNITS` in `container.sh`. `systemd-binfmt.service` is left out on purpose: AppImageLauncher's deb postinst and rpm `%post` end in `systemctl restart systemd-binfmt`, which fails the package against a masked unit, and with both binfmt_misc units masked its own `ConditionPathIsMountPoint=/proc/sys/fs/binfmt_misc` skips it.
4. With `/proc/sys` writable, as Docker mounts it for a privileged container, under the image's own CMD. Masking `systemd-sysctl.service` does not keep a package's `sysctl.d` file off the kernel, because Fedora's systemd rpm file trigger and Arch's pacman sysctl hook run `/usr/lib/systemd/systemd-sysctl` directly, and GitHub sweep run 39231000107 measured that changing `kernel.sysrq`, `vm.max_map_count`, `fs.inotify.*` and `kernel.core_pattern` on the runner. Commit 9355aa4 made `/proc/sys` read-only to stop it, and bubblewrap then failed every Flatpak that applies extra data with `bwrap: cannot open /proc/sys/user/max_user_namespaces: Read-only file system` on all six distributions in GitHub sweep run 39260381281. Owner decision 86 took it out again: those settings are the distribution's own defaults, which a real install applies too, and tier 3 runs only on a GitHub-hosted runner that is thrown away afterwards.
5. With a guard from [tier3/host_state.sh](tier3/host_state.sh) right after boot, which stops the run before the playbook starts if `/proc/sys/fs/binfmt_misc` is mounted, if any masked unit is active, or if systemd does not know it is in a container. The same script records the loaded modules from `/proc/modules`, the swap areas from `/proc/swaps`, and every `kernel`, `vm` and `fs` sysctl apart from the counters the kernel changes by itself. It records them again after each pass of `setup.sh` and when the run is collected. A breach the guard names later, a swap area that differs from the boot record, or a missing record fails the run under the first `host_isolation:` line of its `result.txt`. A kernel setting or a loaded module that differs from the boot record is listed under the second `host_isolation:` line as information and does not fail the run, owner decision 86. The records stay in the run directory under `host-state/`.
6. Never with a setting that rewrites the host's boot. `container.sh` refuses a scenario whose effective `setup_systemd_boot`, `setup_grub`, `remove_distro_grub`, `remove_distro_systemd_boot` or `setup_hibernate` is true, which [tier3/container_limits.yaml](tier3/container_limits.yaml) already turns off.

[tier1/container_isolation.sh](tier1/container_isolation.sh) fails the gate when any of that goes missing from `container.sh`. What it costs: no container proves AppImageLauncher's binary format registration or a udev rule taking effect, which [manual_test_matrix.md](manual_test_matrix.md) covers instead. The host state records read the host kernel, so a module the host loads by itself during a run, or one loaded by another scenario running at the same time, shows up in this run's information too. Read it before blaming the playbook.

Two consequences worth knowing before reading a failure as a bug. Kernel modules never build, because `/usr/lib/modules` belongs to the host, so anything using DKMS reports missing headers. And there is no login session, so tasks that need a live user D-Bus take their documented fallback path instead.

The first of those does not cost the same everywhere, which is why there is also a `container_limits.<os>.yaml` appended after the shared file. OpenRazer's DKMS build fails identically on Arch and Fedora. On Arch the alpm hook prints the error and returns 0, so the package installs and the run carries on. On Fedora, RPM treats the failed `%posttrans` as a transaction failure, so dnf reports the whole batch as failed and syncthing, tailscale and chkrootkit come back missing too even though they installed. Suppressing OpenRazer everywhere to satisfy Fedora would have thrown away the Arch coverage that exists for a real ledger entry, so [tier3/container_limits.fedora.yaml](tier3/container_limits.fedora.yaml) turns it off for Fedora alone and says what that costs.

---

### Which distributions, and why Ubuntu is separate from Debian

| `--os` | Base image | Notes |
|---|---|---|
| arch | archlinux:base | Rolling, so there is no version to pin |
| debian | debian:trixie | Debian 13, current stable |
| ubuntu | ubuntu:26.04 | Latest LTS |
| fedora | fedora:44 | Current stable. Tag 45 exists but is still branched |
| cachyos | cachyos/cachyos-v3:latest | Arch with its own repositories in front of Arch's, and the distribution most Linux gamers actually run |

CachyOS earns an image rather than being assumed covered by the Arch one, because a package name resolves against its repositories first, so a name present in both can come from a different build. It is also the second most used distribution among Linux users on Steam as of July 2026, at 14.3 percent against plain Arch's 8.3, so a break there reaches more people than a break on Arch. The v3 tag is deliberate: CachyOS publishes one image per instruction-set level and its installer picks v3 on any processor from the last decade, so the baseline image would test a configuration almost nobody runs. Verified on the real image, its `os-release` reports `ID=cachyos` with `ID_LIKE=arch`, matching the fixture the tier 1 derivation check asserts against, and it ships Arch's own release file so Ansible already reports the Arch family for it.

Ansible reports Ubuntu as the Debian family, so both load the same [vars/Debian.yaml](../setup/ansible/vars/Debian.yaml) and both take the same branch in every task gated on the family. That is exactly why they need separate images: the shared branch is only correct if the package names hold on both, and they do not. `ubuntu-desktop` and `language-pack-kde-pl` do not exist in Debian, while `qt6-style-kvantum` does not exist in Ubuntu 24.04, and all three are named in the desktop environment roles' Debian branch. One image would have hidden half of that.

Base image tags are pinned rather than tracking `latest`, because a moving base means the harness quietly starts testing a different system than the one you last got a result from.

The ansible-core inside an image cannot be pinned, because each distribution publishes exactly one version, so every image except popos, which builds on the ubuntu image, fails its own build when its ansible-core is outside the range [../setup/setup.sh](../setup/setup.sh) accepts. That range is written only in setup.sh. [tier3/container.sh](tier3/container.sh) reads `ANSIBLE_CORE_MIN_VERSION` and `ANSIBLE_CORE_MAX_VERSION_EXCLUSIVE` out of it and passes both to every image build as `--build-arg`, and the Dockerfiles give neither a default, so an image built any other way, a `docker build` by hand included, fails at that step and names `e2e/run.sh --tier 3`. Build tier 3 images only through the harness, which runs only on a GitHub-hosted runner.

---

### Windows

Windows has no container tier. It had one until 2026-08-26 and it was retired, so if you find a reference to a Windows Dockerfile or to `Invoke-WindowsE2E.ps1` anywhere, it is stale.

The reason is worth stating once, because it is not obvious. A Windows container is always Windows Server: Microsoft publishes container base images only from Windows Server, the newest being Server 2025 at build 26100, and there has never been a Windows 10 or Windows 11 client image. Server Core has no AppX deployment subsystem, and winget ships as an MSIX package that needs it, so winget cannot install anything inside any Windows container. That is 80 of the 89 Windows mappings. What was left was the YAML parsing, the plan, and the Chocolatey path, all of which the tier 1 gate proves on a developer machine in seconds, so the container was a multi-gigabyte image and an isolation argument in exchange for almost nothing.

Windows coverage now lives in three places, and between them they cover more than the container ever did.

The logic, in seconds, inside the gate container, which carries PowerShell 7 and Pester 5 on Linux. This is the `windows_pester` check inside the tier 1 gate, and it runs [tier1/windows/WindowsSoftware.Tests.ps1](tier1/windows/WindowsSoftware.Tests.ps1), the same file the shared action [../.github/actions/windows-pester/action.yml](../.github/actions/windows-pester/action.yml) runs on a hosted Windows runner. Both start [tier1/windows_pester.ps1](tier1/windows_pester.ps1), which runs the suite and decides whether the run passed, so the gate and the runner judge a run by one rule. Both run one Pester too: the version `gate_pester_version` pins in [../setup/pinned_values/pinned_values.toml](../setup/pinned_values/pinned_values.toml), which [gate/provision.sh](gate/provision.sh) puts into the gate image and the action installs on the runner from the same file: it downloads the package `gate_pester_url` names, checks it with `Get-FileHash` against `gate_pester_sha256`, the hash `provision.sh` checks, stops the job with both hashes on a mismatch, and unpacks it into `Pester\<version>` under `Documents\PowerShell\Modules`, skipping the download when that folder already holds the module. The script imports exactly that version, prints `PESTER version=<version>`, and fails with a `PROBLEM` line when it is missing. Two jobs call that action: the sweep's stage 1 job "Windows unit tests", and the `windows-wizard` job of the single platform workflow, before its wizard, so a test that fails only on Windows stops that dispatch before it installs anything.

```bash
bash e2e/run.sh
```

A real install on your own Windows, in Windows Sandbox. This is the local route for anything that actually installs software, and the whole of it is on [manual_test_matrix.md](manual_test_matrix.md).

It needs the feature turned on once, from an elevated PowerShell, and it asks for a reboot. Nothing in this repository will do that for you: [windows-sandbox/Invoke-WindowsSandbox.ps1](windows-sandbox/Invoke-WindowsSandbox.ps1) prints this line and stops rather than changing your machine.

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All
```

After that, one command per run. It writes the sandbox configuration from where the script sits, maps the repository in read only, and starts a throwaway desktop that bootstraps winget and PowerShell 7 and then waits for you.

```powershell
pwsh e2e/windows-sandbox/Invoke-WindowsSandbox.ps1
```

A real install on a hosted Windows Server 2025 runner, which is the automated one. Dispatch [../.github/workflows/e2e-manual.yaml](../.github/workflows/e2e-manual.yaml) at its `windows` target, or run the full sweep, whose four Windows cells each install a different selection for real: "Windows default apps" the toggles as shipped, "Windows all apps" every selectable toggle, "Windows picked apps only" `install_git`, `install_chrome`, `install_docker`, `install_vscode`, `install_java` and `install_android_sdk` and nothing else, the last one so a picked-apps run writes its own environment variables on a runner, and "Windows settings only" no software, only `setup_wsl`, `enable_hyperv` and `set_custom_wallpaper`. Every one of those jobs that installs software first runs [../.github/actions/remove-runner-gradle-java/action.yml](../.github/actions/remove-runner-gradle-java/action.yml), because the runner image ships Gradle through Chocolatey and five JDKs with `JAVA_HOME` and `JAVA_HOME_<version>_X64`: it uninstalls that Gradle, deletes those JDKs, removes the variables and their PATH entries, and stops the job when `Get-Command` still finds gradle or java, so the run installs Gradle itself and a run of Gradle without Java proves that the wizard brought the Java in, docs/regression_ledger.md 10.377. Measured over three sweeps at an average of 82 minutes for the defaults set and 98 with every toggle on, the slowest of them 122, in [run_durations.md](run_durations.md).

What none of the three can do is in [manual_test_matrix.md](manual_test_matrix.md), and the short version is that the runner is Server rather than client, and a sandbox can neither reboot nor run a hypervisor. Between them that leaves the client-edition packages, the seven Microsoft Store ids, `enable_hyperv`, WSL end to end and every hardware row for a real machine.

---

### macOS

Cannot be tested this way at all. A container shares the host kernel, so a Darwin container cannot exist on a Linux or Windows kernel. That is a design fact rather than a licensing quibble, and virtualising macOS is separately restricted by Apple to Apple hardware. macOS needs real hardware, or a hosted runner on real hardware.

---

### Run records

Every tier 3 run writes a directory under `e2e/runs/`, which is gitignored.

| File | Contents |
|---|---|
| effective-vars.yaml | The exact profile setup.sh's `--profile` flag received, including everything generated |
| playbook.log | What setup.sh printed on the terminal: the system upgrade, the playbook's changed, failed and unreachable results and its `[WARN]`, `[ERROR]` and `[FATAL]` lines, the summary, and its own embedded verification commentary. The ok, skipped, included and imported lines and the heartbeat are not in it, they go only to `installation_full.log` in the run user's home |
| playbook2.log | What setup.sh printed on the terminal during the second pass, in the same form as playbook.log. Only for a scenario with `e2e_run_twice: true`, and the second pass runs only when the first exited 0, so otherwise it holds one line saying the second pass never started. The CHANGED tasks in it are what the idempotency comparison reads |
| installation_full.log | The callback's whole record of the first pass, the lines playbook.log leaves out included, copied out of the run user's home |
| installation_errors.log | The callback's `~/installation_errors.log` of the first pass, copied out of the run user's home before a second pass can overwrite it: a header line, then every failed and unreachable result that the play did not tolerate, with its details, every `[ERROR]` and `[FATAL]` line and the FAILED section of the summary. Collected for every scenario. When it could not be copied it holds one line saying so |
| verify.log | setup.sh's own `~/installation_verify.log`, copied out rather than run a second time |
| installation-packages.log | The package managers' own output for every apt, dnf, pacman, flatpak and snap install the run made as root, first attempts and retries, copied out of `/var/log/installation-packages.log` in the container, which setup/ansible/tasks/install_role_packages.yaml appends to. It holds both passes of a scenario that runs twice. Absent when the run made no such install |
| installation-apt-upgrade.log | The output of `apt-get full-upgrade` and `autoremove` from the system_core task "Full system upgrade and autoremove (Debian, via raw)", copied out of `/var/log/installation-apt-upgrade.log` in the container. Debian and Ubuntu runs only, both passes of a scenario that runs twice, and absent when that task did not run |
| host-isolation.log | Written before the playbook starts: the output of copying [tier3/host_state.sh](tier3/host_state.sh) into the container and of its first record, taken right after boot. Empty when both worked. A breach the guard found at boot is listed here, and the run stops before the playbook |
| host-state/ | A folder, not a file. The records host_state.sh wrote inside the container, copied out when the run is collected. For `boot`, `after-pass1`, `after-pass2` in a scenario that runs twice, and `at-collect`, `host-state-<label>.txt` holds one line per loaded kernel module, swap area, and kernel, vm and fs sysctl, and `host-guard-<label>.txt` one line per isolation breach, empty when there was none. Each later record is compared with the boot one: a breach, a changed swap area or a missing record fails the run, and a changed module or sysctl is listed in result.txt as information only |
| result.txt | Exit codes, the play recap, and every error line |
| meta.env | What `container.sh --collect` reads to find and judge a run: the container name, the distribution, the scenario's name, description, profile and expectations, the timeout, the run id and the start time |
| container-start.log | Only when systemd in the container never reached `running` or `degraded`: the container's own output. The run stops there |
| loop-nodes.log | The output of creating `/dev/loop0` to `/dev/loop63` inside the container, empty when it worked. The run stops before the playbook when it failed |
| sudo-preflight.log | The error of `sudo -n true` as the run user, empty when sudo works. When it failed, also what was gathered about the container's PAM setup and the Docker daemon, and the run stops before the playbook |
| copy.log | Each of up to three attempts to copy setup/ into the container, then moving it into place and copying the generated profile in, with any error. The run stops before the playbook when a step failed |
| picked-apps-sentinel.log | Only for a scenario with `e2e_expect_picked_apps_run: true`: the output of seeding the per-user Flatpak cache the cleanup would delete. The run stops before the playbook when it failed |
| galaxy.log | The output of the last of up to three `ansible-galaxy collection install -r requirements.yaml` attempts. The run stops before the playbook when all three failed |
| launch.log | The error of `docker exec -d` when it could not start setup.sh in the container, empty otherwise |

Keep the run directory when you report a failure. The effective variable file is the only record of what was actually asked for, and reconstructing it afterwards is guesswork.

---

### Adding a check

Put it in the tier that answers its question most cheaply, source [lib/common.sh](lib/common.sh), which refuses to let it run anywhere but in the gate container, add any tool it needs to [gate/Dockerfile](gate/Dockerfile) or [gate/provision.sh](gate/provision.sh) rather than skipping when the tool is missing, use `pass` and `fail` so one failure does not hide the rest, and end with `finish`. Never end a check script by letting the last command's status fall out, because a harness that reports failures and exits zero reads as a pass to everything that calls it.

Then prove it. Copy the tree, reintroduce the defect, and confirm the check fails. If you cannot make it fail, it is not testing what you think.

---

### Documentation map

| Doc | What's in it |
|---|---|
| [gate/](gate/) | The gate container every tier runs in: [gate/Dockerfile](gate/Dockerfile), [gate/provision.sh](gate/provision.sh), which installs the pinned tools while the image builds, and [gate/entrypoint.sh](gate/entrypoint.sh), which runs one harness script against a private copy of the repository |
| [manual_test_matrix.md](manual_test_matrix.md) | What no pipeline here can prove, where to prove it by hand, and how to tell it worked, for every platform and distribution |
| [run_durations.md](run_durations.md) | How long every cell of the sweep actually takes on a hosted runner, measured, and what a fraction of the sweep costs |
| [windows-sandbox/](windows-sandbox/) | The local Windows route: a launcher that writes the sandbox configuration and starts it, and the bootstrap that runs inside at logon. Windows only, which is why the directory says so |
| [docs/regression_ledger.md](../docs/regression_ledger.md) | Every regression this project has suffered, and the prevention checklist this harness mechanises |
| [AGENTS.md](../AGENTS.md) | The mandatory gate, and the rest of the agent contract |
| [AGENTS.md](AGENTS.md) | The rules for working in this folder, with links back to the sections of this page they come from |
| [setup/README_SETUP.md](../setup/README_SETUP.md) | Running the playbook for real |
| [setup/ansible/tags.md](../setup/ansible/tags.md) | Partial runs by tag, useful when triaging a scenario failure |
| [.github/workflows/e2e-matrix.yml](../.github/workflows/e2e-matrix.yml) | The full CI sweep, every scenario against every Linux distribution, dispatch-only |
| [.github/workflows/e2e-manual.yaml](../.github/workflows/e2e-manual.yaml) | "E2E - single platform", one target platform per dispatch, Linux distribution or macOS or Windows |
