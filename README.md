# Homebrew Autoupdate

An easy, convenient way to automatically update Homebrew.

This script will run `brew update` in the background once every 24 hours (by
default) until explicitly told to stop, utilising `launchd`.

`brew upgrade` and `brew cleanup` can also be handled automatically, but
are optional flags.

Notifications are enabled by default using a code-signed, universal macOS app.
Pass `--notify-on-error` to suppress successful-run notifications, or
`--no-notify` to disable notifications entirely.

![A comic highlighting humanity's habit of skipping important updates](https://imgs.xkcd.com/comics/update.png)

## Installing this command

Tap the repository and trust its external command:

```sh
brew tap domt4/autoupdate
brew trust --command domt4/autoupdate/autoupdate
```

Homebrew is moving towards requiring explicit trust before loading commands
from non-official taps. Command-scoped trust is recommended here because it
permits only `brew autoupdate`; it does not trust every current or future
formula, cask, or command in this tap.

Existing users who see an untrusted tap warning can run the `brew trust`
command above. When trust enforcement is enabled, an already installed launch
agent will continue running its scheduled built-in `brew update`, `upgrade`,
and `cleanup` commands. Management commands such as `brew autoupdate status`,
`stop`, or `delete` will be unavailable until `autoupdate` is trusted.

See [Homebrew's tap trust documentation](https://docs.brew.sh/Tap-Trust) and
[issue #222](https://github.com/DomT4/homebrew-autoupdate/issues/222) for
background.

Now run `brew autoupdate start [interval] [options]` to enable autoupdate.
The interval defaults to 24 hours and accepts seconds or a short duration such
as `30m`, `12h`, or `1d`, or a 24-hour clock time such as `00:00` to run daily
at that specific time instead of relative to when the command was run.

_Note:_
_To ensure that auto-updated cask-based apps are updated in place (so they stay on your Dock), add `~/Library/Application Support/com.github.domt4.homebrew-autoupdate/brew_autoupdate` to System Settings / Privacy and Security / App Management. (Also allow ruby and Terminal.app)_

## Example

```sh
brew autoupdate start 12h --upgrade --cleanup --immediate --sudo
```

This will upgrade all your casks and formulae every 12 hours and on every system boot.
If a sudo password is required for an upgrade, a GUI to enter your password will be displayed.
Also, it will clean up every old version and left-over files.

Homebrew can upgrade self-updating casks when it detects a newer version.
See [Homebrew environment preferences](#homebrew-environment-preferences)
to exclude them or prevent Homebrew from quitting running apps.

### Leave administrator approval for Terminal

```sh
brew autoupdate start 12h --upgrade --no-sudo --notify-on-error
```

Omitting `--sudo` alone does not prevent administrator approval prompts.
Use `--no-sudo` to disable Homebrew's use of sudo for the scheduled job.
It requires `--upgrade` and conflicts with `--sudo`. The updater sets
`HOMEBREW_NO_SUDO=1` and clears `SUDO_ASKPASS` without changing your shell.

Homebrew reloads `brew.env` on each invocation. Even an empty assignment
(`HOMEBREW_NO_SUDO=`) can clear the saved setting. Before each scheduled
Homebrew command, the updater asks Homebrew to check that sudo is still
disabled. If the check fails, the run stops and logs the error. Remove
the empty assignment or set `HOMEBREW_NO_SUDO=1` before the next run.

The check runs in a separate process, so it cannot prevent a configuration
change between the check and the command it protects.
Third-party installers can still request privileges independently.

If an upgrade fails, the run reports the failure and skips `--cleanup`.
Other packages may still upgrade. When Homebrew identifies casks that
require sudo, the updater lists them at the end of the run log and in
any failure notification. Check `brew autoupdate logs` and retry each
affected cask in Terminal with `brew upgrade --cask NAME`.

`brew autoupdate status` shows whether the saved setting came from
`--no-sudo` or an inherited `HOMEBREW_NO_SUDO`. If it reports a legacy
script, save any logs you need, run `brew autoupdate delete` and start
again with your preferred options to enable the checks. Stopping and
restarting reuses the existing script.

### Choose which package types to upgrade

With `--upgrade`, both formulae and casks are upgraded by default. Pass
`--formula` to upgrade only formulae with `brew upgrade --formula`, or `--cask`
to upgrade only casks with `brew upgrade --cask`:

```sh
brew autoupdate start 24h --upgrade --formula
brew autoupdate start 24h --upgrade --cask
```

`--greedy` includes auto-updating casks. It works with the default selection,
with `--cask` alone, or with both selectors. Formula-only upgrades reject
`--greedy`.

Passing both flags explicitly selects both types. Both flags require
`--upgrade`; plain `brew autoupdate start` still only runs `brew update`.
The type selection also restricts `--only` package lists. `--leaves-only` can
be combined with `--formula`, but cask-only mode rejects `--leaves-only`
because it selects formulae. With both types selected, `--leaves-only`
continues to upgrade top-level formulae and casks.

To change an existing job, run `brew autoupdate delete`, then start again
with the new options. Deleting the job also removes its logs.

### Use native sudo/PAM authentication

Pass `--pam` together with `--sudo` to use macOS PAM authentication.

```sh
brew autoupdate start 24h --upgrade --cleanup --sudo --pam
```

The updater requests approval before each cask upgrade batch, including
`--only` batches that can include casks. You may see a prompt even when
no cask needs sudo. Formula-only batches skip validation. Touch ID requires
a configured PAM stack and access to your logged-in GUI session.

If you cancel or leave the request unanswered for 60 seconds, the run
fails without retrying or opening a password prompt. The timeout applies
only to `sudo -v`. An approved installation can run as long as it needs.
The job uses a private terminal and requires macOS `/usr/bin/timeout`
and terminal-based sudo credential caching. If credentials expire before
a later Homebrew sudo command, that command fails without prompting.
Third-party installers can still request privileges independently.

For an existing job, run `brew autoupdate delete` before starting with the new
options. This also removes its existing logs.

### Upgrade Only Specific Packages

```sh
brew autoupdate start 12h --upgrade --only=wget,node,firefox
```

This will only auto-upgrade `wget`, `node`, and `firefox` every 12 hours,
leaving all other installed packages untouched. Both formulae and casks are
supported, including tap-qualified names (`homebrew/cask/firefox`) and
versioned formulae (`node@20`).

Cannot be combined with `--leaves-only`. To change which packages are
auto-upgraded, run `brew autoupdate delete` then start again with the new list.

### Run at a specific time every day

```sh
brew autoupdate start 00:00 --upgrade --cleanup
```

Instead of a duration, pass a 24-hour clock time (`HH:MM`) to schedule the run
via `launchd`'s `StartCalendarInterval` at that exact wall-clock time every
day, rather than a relative interval measured from whenever the command was
run (which drifts and won't line up with midnight, or any other fixed time,
over repeated runs).

## Usage

<!-- HELP-COMMAND-OUTPUT:START -->

```help
From tap: domt4/autoupdate
Usage: brew autoupdate subcommand [options]

An easy, convenient way to automatically update Homebrew.

This script will run brew update in the background once every 24 hours (by
default) until explicitly told to stop, utilising launchd.

Start autoupdating with:
  brew autoupdate start [interval] [options]

The interval defaults to 24 hours. It can be provided as seconds or as a
duration such as 30m, 12h, 1d, or 1w, or as a 24-hour clock time such as
00:00 to run daily at that specific time instead of relative to when the
command was run.

Common start options:
  --upgrade upgrades installed formulae and casks.
  --formula restricts upgrades to formulae; --cask restricts them to casks.
  --cleanup cleans Homebrew's cache and logs after a successful run.
  --immediate runs immediately and whenever the launch agent is loaded.
  --only=wget,node,firefox upgrades only the listed packages.
  --leaves-only upgrades only top-level formulae.
  --greedy includes auto-updating casks.
  --sudo enables a GUI password prompt for cask upgrades.
  --pam validates sudo before cask upgrades with a 60-second timeout.
  --no-sudo disables Homebrew's use of sudo in the background.
  --ac-only skips runs while the Mac is on battery power.
  --notify-on-error shows notifications only for failed runs.
  --no-notify disables notifications.

Examples:
  brew autoupdate start
  brew autoupdate start 12h --upgrade --cleanup --immediate
  brew autoupdate start 1d --upgrade --only=wget,node,firefox
  brew autoupdate start 00:00 --upgrade --cleanup
  brew autoupdate logs --lines=50
  brew autoupdate logs --follow

Run brew autoupdate start --help or brew autoupdate logs --help for complete
options for those subcommands.

Subcommands:
  start:
    Start autoupdating in the background.
  stop:
    Stop autoupdating while retaining the launch agent, configuration, and logs.
  delete:
    Stop autoupdating and delete its launch agent, configuration, and logs.
  status:
    Show whether autoupdate is running and describe its installed configuration.
  version:
    Show this tool's current version and a short changelog.
  logs:
    Show output from autoupdate runs.

  -d, --debug                      Display any debugging information.
  -q, --quiet                      Make some output more quiet.
  -v, --verbose                    Make some output more verbose.
  -h, --help                       Show this message.

From tap: domt4/autoupdate
Usage: brew autoupdate start [interval] [options]:
    Start autoupdating in the background. The interval defaults to 24 hours and
accepts seconds or a suffix such as 30m, 12h, or 1d, or a 24-hour clock
time such as 00:00 to run daily at that specific time.

  -d, --debug                      Display any debugging information.
  -q, --quiet                      Make some output more quiet.
  -v, --verbose                    Make some output more verbose.
  -h, --help                       Show this message.
      --upgrade                    Automatically upgrade installed formulae and
                                   casks.
      --formula                    Upgrade formulae only, unless --cask is
                                   also passed. Defaults to both types.
      --cask                       Upgrade casks only, unless --formula is
                                   also passed. Defaults to both types.
      --greedy                     Include auto-updating casks when upgrading.
                                   Requires casks to be selected.
      --cleanup                    Automatically clean Homebrew's cache and
                                   logs.
      --immediate                  Run immediately and on login instead of
                                   waiting for the first interval.
      --sudo                       Open a GUI password prompt when a cask
                                   upgrade requires sudo. Requires
                                   pinentry-mac unless --pam is passed.
      --pam                        Validate sudo through native PAM before
                                   cask upgrades with a 60-second timeout.
      --no-sudo                    Disable Homebrew's use of sudo in the
                                   background. Retry blocked upgrades in
                                   Terminal.
      --leaves-only                Upgrade only top-level formulae that are not
                                   dependencies.
      --only                       Upgrade only these formulae and/or casks
                                   (comma-separated). Requires --upgrade.
      --ac-only                    Run only while the Mac is connected to AC
                                   power.
      --notify-on-error            Notify only when an autoupdate run fails.
      --no-notify                  Disable autoupdate notifications.

From tap: domt4/autoupdate
Usage: brew autoupdate logs [options]:
    Show output from autoupdate runs.

  -d, --debug                      Display any debugging information.
  -q, --quiet                      Make some output more quiet.
  -v, --verbose                    Make some output more verbose.
  -h, --help                       Show this message.
  -f, --follow                     Follow the log as new output is written.
  -n, --lines                      Show this many lines from the end of the log.
                                   Defaults to 10.
```

<!-- HELP-COMMAND-OUTPUT:END -->

**Logs of the performed operations can be found at:** `~/Library/Logs/com.github.domt4.homebrew-autoupdate`

### Homebrew environment preferences

A scheduled job doesn't read your shell startup files. When you create the
job, autoupdate saves exported preferences recognised by your installed
Homebrew in the generated updater script. For example, to exclude
self-updating casks and prevent Homebrew from quitting running apps during
scheduled upgrades, run this in your shell before creating the job.

```sh
export HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS=1
export HOMEBREW_NO_UPGRADE_QUIT_CASKS=1
brew autoupdate start 12h --upgrade
```

`--greedy` overrides the exclusion of self-updating casks. `--cleanup`
explicitly runs `brew cleanup` even if `HOMEBREW_NO_INSTALL_CLEANUP` disables
automatic cleanup. Your schedule still comes from `brew autoupdate start`,
independently of `HOMEBREW_AUTO_UPDATE_SECS`.

The updater also saves custom configuration directories (`XDG_CONFIG_HOME`
and `HOMEBREW_XDG_CONFIG_HOME`) and the `all_proxy`, `ftp_proxy`, `http_proxy`,
`https_proxy` and `no_proxy` variables. It filters credential-related names
and skips proxy and mirror addresses containing credentials, query strings
or fragments. Saved values are plain text, so keep secrets out of them.

`HOMEBREW_NO_SUDO=1` has the same effect as `--no-sudo` and conflicts with
`--sudo`. The updater handles `SUDO_ASKPASS` separately and always sets
`HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK=1` to avoid unexpected source builds.

Stopping and restarting reuses the saved script. To capture changed shell
exports, save any logs you need, run `brew autoupdate delete` and create
the job again. For settings you want to change between runs, use
[Homebrew's environment files](https://docs.brew.sh/Manpage#environment).
Homebrew reads `brew.env` on each invocation. A changed configuration
directory still requires recreating the job.

## This vs `brew`'s built-in autoupdate mechanism

This command mostly exists to ensure Homebrew is updated regardless of whether
you invoke `brew` or not, which is the primary difference from the autoupdate
mechanism built into `brew`, the latter requiring a user to explicitly run
any of `brew install`, `brew tap` or `brew upgrade`.

If you run `brew` commands regularly yourself, you may wish to consider using
the built-in autoupdate mechanism, which can be instructed to autoupdate less
often, or disabled entirely. If you wish to update every 24 hours using the
built-in autoupdate mechanism set this in your environment:

```sh
export HOMEBREW_AUTO_UPDATE_SECS="86400"
```

or if you wish to disable the built-in autoupdate mechanism entirely:

```sh
export HOMEBREW_NO_AUTO_UPDATE="1"
```

Please note that Homebrew slightly frowns upon people disabling the built-in
autoupdate mechanism.

## Contributions and AI use

This policy has been in effect since March 2026. My contributions to
`homebrew-autoupdate` before then were written without AI assistance.

Since then, I've used AI tools selectively to help investigate issues,
write code and tests, and speed up pull request reviews. This helps keep
the project manageable for me as its sole maintainer.

I welcome both AI-assisted and fully AI-generated pull requests. I'll
personally review every change before it goes into the project, including
changes I've asked AI tools to make, and handle all merges myself.

If you use AI tools, I encourage you to mention this in your commit messages
or pull request description. A brief note about how much AI contributed is
enough. For example, you might say that AI helped diagnose a bug, wrote
the tests or generated the entire patch.

## History

This tap was created by [DomT4](https://github.com/DomT4) in April 2015 to
address a personal desire for a background updater, before being moved to
the Homebrew organisation in April 2021 to become an official part of the
project after gaining somewhat widespread usage, something I'm both surprised
by, but also very appreciative of people finding a small tool I wrote so
useful & contributing their own ideas and time towards.

It was in late 2023 moved back to DomT4's ownership to reduce the burden on
the wider Homebrew leadership team in terms of maintenance/support requests.

## License

Code is under the [BSD 2 Clause (NetBSD) license](https://github.com/DomT4/homebrew-autoupdate/blob/master/LICENSE.txt).
