# frozen_string_literal: false

require "cgi"
require "env_config"
require "shellwords"
require "utils/output"

module Autoupdate
  extend Utils::Output::Mixin

  module_function

  def start(interval:, args:)
    if LaunchAgent.loaded?
      odie <<~EOS
        The command already appears to have been started.
        Please run `brew autoupdate delete` and try again.
      EOS
    end

    # Validate --only package names to prevent shell injection
    if args.only
      odie "`--only` requires at least one package name." if args.only.empty?

      invalid_names = args.only.grep_v(%r{\A[a-zA-Z0-9\-_.@/]+\z})
      if invalid_names.any?
        odie <<~EOS
          Invalid package name(s): #{invalid_names.join(", ")}
          Package names may only contain letters, digits, hyphens, underscores, dots, @ signs, and slashes.
        EOS
      end
    end

    no_sudo = args.no_sudo? || Homebrew::EnvConfig.no_sudo?
    odie "`--sudo` conflicts with HOMEBREW_NO_SUDO. Unset it or omit `--sudo`." if args.sudo? && no_sudo
    check_saved_sudo_mode(no_sudo:, pam: args.pam?) if no_sudo || args.sudo?

    # Each brew process reloads brew.env, including after an update. Check
    # every command in the same environment and stop on any check failure.
    brew = Autoupdate::Core.brew.to_s
    brew = "HOMEBREW_NO_AUTO_UPDATE=1 #{brew} autoupdate --check-no-sudo && #{brew}" if no_sudo
    auto_args = "#{brew} update"
    # Spacing at start of lines is deliberate. Don't undo.
    if args.upgrade?
      upgrade_formulae = args.formula? || !args.cask?
      upgrade_casks = args.cask? || !args.formula?
      cask_brew = args.pam? ? "pam_upgrade #{brew}" : brew

      if args.leaves_only?
        # For --leaves-only, we need to get the list of leaves and upgrade only those
        leaves_script = <<~SCRIPT
          #!/bin/bash
          set -e
          LEAVES=$(#{brew} leaves)
          if [ -n "$LEAVES" ]; then
            echo "Upgrading leaves packages only..."
            #{brew} upgrade --no-ask --formula -v $(echo "$LEAVES") || {
              status=$?
              echo "Warning: Some leaves packages failed to upgrade."
              # Report failures in unattended mode, even when a stopped job reuses this helper.
              if [ "${HOMEBREW_NO_SUDO:-}" = 1 ]; then exit "$status"; fi
              exit 0
            }
          else
            echo "No leaves packages to upgrade."
          fi
        SCRIPT

        leaves_path = Autoupdate::Core.location/"brew_autoupdate_leaves"

        # Add the script to the auto_args
        # Use quotes around the script path to handle spaces
        auto_args << " && \"#{leaves_path}\""
      elsif args.only
        greedy = args.greedy? ? " --greedy" : ""
        package_list = args.only.join(" ")
        package_type = if upgrade_formulae && !upgrade_casks
          " --formula"
        elsif upgrade_casks && !upgrade_formulae
          " --cask"
        else
          ""
        end
        selected_brew = upgrade_casks ? cask_brew : brew
        auto_args << " && #{selected_brew} upgrade --no-ask#{package_type} -v#{greedy} #{package_list}"
      elsif upgrade_formulae
        auto_args << " && #{brew} upgrade --no-ask --formula -v"
      end

      if upgrade_casks && !args.only && (HOMEBREW_PREFIX/"Caskroom").exist?
        if ENV["SUDO_ASKPASS"].nil? && !args.sudo? && !no_sudo
          opoo <<~EOS
            Please note if you use Casks that require `sudo` to upgrade,
            you need to use `--sudo` or define a custom `SUDO_ASKPASS`
            environment variable.

          EOS
        end

        greedy = args.greedy? ? " --greedy" : ""
        auto_args << " && #{cask_brew} upgrade --no-ask --cask -v#{greedy}"
      end

    end
    auto_args << " && #{brew} cleanup" if args.cleanup?

    env_sudo = ENV.fetch("SUDO_ASKPASS") if ENV["SUDO_ASKPASS"]

    set_env = shell_export("PATH", ENV.fetch("PATH"))
    homebrew_environment.each do |name, value|
      set_env << "\n#{shell_export(name, value)}"
    end

    # We don't want a background task ramping up the user's CPU to build things
    # from source, especially since it'll be non-obvious why the CPU is
    # suddenly being worked hard.
    set_env << "\nexport HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK=1"

    if no_sudo
      source = args.no_sudo? ? "--no-sudo" : "HOMEBREW_NO_SUDO"
      set_env << "\n# Sudo disabled by #{source}"
      set_env << "\nexport HOMEBREW_NO_SUDO=1\nunset SUDO_ASKPASS"
    elsif args.sudo? && args.pam?
      set_env << "\n#{pam_upgrade_function}"
    elsif args.sudo?
      unless Utils::Path.formula_any_version_installed?("pinentry-mac")
        odie <<~EOS
          `--sudo` requires https://formulae.brew.sh/formula/pinentry-mac to be installed.
          Please run `brew install pinentry-mac` and try again.
        EOS
      end
      sudo_gui_script = Autoupdate::Core.location/"brew_autoupdate_sudo_gui"
      applet_icon = Autoupdate::Core.location/"notifier/applet.icns"
      set_env << "\nexport SUDO_ASKPASS='#{sudo_gui_script}'"
      sudo_gui_script_contents = <<~EOS
        #!/bin/sh
        PATH="#{HOMEBREW_PREFIX}/bin"
        (
          export PINENTRY_USER_DATA="ICON=#{applet_icon},"
          printf '%s\\n' \\
            "OPTION allow-external-cache" \\
            "SETOK OK" \\
            "SETCANCEL Cancel" \\
            "SETDESC homebrew-autoupdate needs your admin password to complete the upgrade" \\
            "SETPROMPT Enter Password:" \\
            "SETTITLE homebrew-autoupdate Password Request" \\
            "GETPIN" \\
            | pinentry-mac --no-global-grab --timeout 60
        ) | /usr/bin/awk '/^D / {gsub(/%25/, "%"); print substr($0, 3)}'
      EOS
    elsif env_sudo
      set_env << "\n#{shell_export("SUDO_ASKPASS", env_sudo)}"
    end

    ac_only = if args.ac_only?
      <<~EOS
        if ! output=$(LC_ALL=C /usr/bin/pmset -g ps 2>/dev/null); then
          echo "Warning: Unable to determine power source; proceeding anyway" >&2
        elif ! echo "$output" | /usr/bin/grep --quiet "'AC Power'"; then
          echo "Skipping homebrew-autoupdate: device not on AC power" >&2
          exit
        fi
      EOS
    else
      ""
    end

    notify_mode = if args.no_notify? || MacOS.version < :catalina
      "never"
    elsif args.notify_on_error?
      "error"
    else
      "always"
    end

    sudo_summary = no_sudo_summary if no_sudo
    script_contents = <<~EOS
      #!/bin/sh
      #{ac_only.chomp}
      #{set_env}
      run_log=$(/usr/bin/mktemp "${TMPDIR:-/tmp}/brew-autoupdate.XXXXXX") || exit 1
      trap '/bin/rm -f "$run_log"' EXIT

      /bin/date
      (#{auto_args}) >"$run_log" 2>&1
      status=$?
      #{sudo_summary}
      /bin/cat "$run_log"
      #{Autoupdate::Notify.command(mode: notify_mode)}
      exit "$status"
    EOS
    FileUtils.mkpath(Autoupdate::Core.logs)
    FileUtils.mkpath(Autoupdate::Core.location)

    # It's not something I particularly support but if someone manually loads
    # the plist with launchctl themselves we can end up with a log directory
    # we can't write to later, so need to ensure a future `start` command
    # doesn't silently fail.
    if File.writable?(Autoupdate::Core.logs)
      log_out = "#{Autoupdate::Core.logs}/#{Autoupdate::Core.name}.out"
    elsif File.writable?(Autoupdate::Core.fallback_logs)
      log_out = "#{Autoupdate::Core.fallback_logs}/#{Autoupdate::Core.name}.out"
    else
      odie <<~EOS
        #{Autoupdate::Core.logs} does not seem to be writable.
        You may wish to `chown` it back to your user.
      EOS
    end

    # Security tools like "Little Snitch" only display the executable name by
    # default, which makes this generic name a little worrying without context.
    # Rename the old script to the new script name, which should provide more
    # clarity to users who run systems with tools like LS installed.
    if File.exist?(Autoupdate::Core.location/"updater")
      FileUtils.cp Autoupdate::Core.location/"updater", Autoupdate::Core.location/"brew_autoupdate"
    end

    # If someone has previously stopped the command assume when they start
    # it again they'd want to keep the same options & don't replace the script.
    # If you want to tweak prior-provided options the expected way is with the
    # delete command followed by the start command with new args.
    unless File.exist?(Autoupdate::Core.location/"brew_autoupdate")
      # The leaves helper must retain the same sudo checks as its parent.
      if leaves_script
        leaves_path.atomic_write(leaves_script)
        FileUtils.chmod 0555, leaves_path
      end
      File.open(Autoupdate::Core.location/"brew_autoupdate", "w") { |sc| sc << script_contents }
      FileUtils.chmod 0555, Autoupdate::Core.location/"brew_autoupdate"
    end

    if args.sudo? && !args.pam?
      sudo_gui_script = Autoupdate::Core.location/"brew_autoupdate_sudo_gui"
      if !sudo_gui_script.exist? || sudo_gui_script.read != sudo_gui_script_contents
        sudo_gui_script.atomic_write(sudo_gui_script_contents)
        FileUtils.chmod 0555, sudo_gui_script
      end
    end

    # This restores the "Run At Load" key removed in a7de771abcf6 when requested.
    launch_immediately = if args.immediate?
      <<~EOS
        <key>RunAtLoad</key>
          <true/>
      EOS
    else
      ""
    end

    # A CalendarTime schedules a fixed wall-clock time daily via
    # StartCalendarInterval; anything else is a relative StartInterval,
    # measured in seconds from whenever launchd loads the job.
    schedule_xml = if interval.is_a?(Autoupdate::Interval::CalendarTime)
      <<~EOS.chomp
        <key>StartCalendarInterval</key>
        <dict>
          <key>Hour</key>
          <integer>#{interval.hour}</integer>
          <key>Minute</key>
          <integer>#{interval.minute}</integer>
        </dict>
      EOS
    else
      <<~EOS.chomp
        <key>StartInterval</key>
        <integer>#{interval}</integer>
      EOS
    end

    file = <<~EOS
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>#{CGI.escapeHTML(Autoupdate::Core.name)}</string>
        <key>Program</key>
        <string>#{CGI.escapeHTML("#{Autoupdate::Core.location}/brew_autoupdate")}</string>
        <key>ProgramArguments</key>
        <array>
            <string>#{CGI.escapeHTML("#{Autoupdate::Core.location}/brew_autoupdate")}</string>
        </array>
        #{launch_immediately.chomp}
        <key>StandardErrorPath</key>
        <string>#{CGI.escapeHTML(log_out)}</string>
        <key>StandardOutPath</key>
        <string>#{CGI.escapeHTML(log_out)}</string>
        #{schedule_xml}
        <key>LowPriorityBackgroundIO</key>
        <true/>
        <key>LowPriorityIO</key>
        <true/>
        <key>ProcessType</key>
        <string>Background</string>
      </dict>
      </plist>
    EOS

    # https://github.com/Homebrew/homebrew-autoupdate/issues/10
    user_la = Pathname.new(Autoupdate::Core.plist).dirname
    unless user_la.exist?
      odie <<~EOS
        #{user_la} does not exist. Please create it first:
          mkdir -p #{user_la}
        You may need to use `sudo`.
      EOS
    end

    File.open(Autoupdate::Core.plist, "w") { |f| f << file }
    LaunchAgent.load!

    update_message = "Homebrew will now automatically update every #{Autoupdate::Interval.describe(interval)}"
    if args.immediate?
      puts "#{update_message}, now, and on system boot."
    else
      puts "#{update_message}."
    end
  end

  # Without a controlling terminal sudo normally caches by parent PID. Give
  # validation and brew's sudo children a private tty, keeping stdio on the log.
  def pam_upgrade_function
    <<~SH
      export SUDO_ASKPASS=/usr/bin/false
      pam_upgrade() {
        /usr/bin/script -q /dev/null /bin/sh -c '
          exec </dev/null >&3 2>&1 3>&-
          unset SUDO_ASKPASS
          # The private terminal gets a hangup when launchd unloads the job.
          # Ask timeout to expire immediately, then reap it before exiting.
          cancel_validation() {
            trap "" HUP INT TERM
            kill -ALRM "$validation" 2>/dev/null
            wait "$validation"
            exit 1
          }
          /usr/bin/timeout -f -s KILL 60 /usr/bin/sudo -S -v -p "" &
          validation=$!
          trap cancel_validation HUP INT TERM
          wait "$validation" || {
            status=$?
            if [ "$status" = 124 ]; then
              echo "Sudo authentication timed out after 60 seconds." >&2
            fi
            exit "$status"
          }
          trap - HUP INT TERM
          # Avoid Homebrew resetting the timestamp we just validated.
          export HOMEBREW_SUDO_CHECKED=1 SUDO_ASKPASS=/usr/bin/false
          exec "$@"
        ' pam-upgrade "$@" 3>&1 >/dev/null </dev/null
      }
    SH
  end

  # A stopped job reuses its script, including the previous sudo settings.
  def check_saved_sudo_mode(no_sudo:, pam:)
    script = Autoupdate::Core.location/"updater"
    script = Autoupdate::Core.location/"brew_autoupdate" unless script.exist?
    return unless script.exist?

    contents = script.read
    return if sudo_disabled?(contents) == no_sudo && contents.include?("pam_upgrade()") == pam

    odie <<~EOS
      The saved sudo setting differs from the requested mode.
      To change it, save any logs you need, run `brew autoupdate delete`, then start again.
    EOS
  end

  def sudo_disabled?(script)
    script.match?(/^export HOMEBREW_NO_SUDO=1$/)
  end

  # Keep Homebrew's batch handling and exit status. Summarise known diagnostics
  # at the end of the run log so they also appear in the failure notification.
  def no_sudo_summary
    <<~'SH'.chomp
      if [ "$status" -ne 0 ]; then
        summary=$(/usr/bin/awk '
          /sudo is unavailable or (disabled by HOMEBREW_NO_SUDO|HOMEBREW_NO_SUDO is set)/ {
            blocked = 1
            sub(/^Error: /, "")
            if ($1 ~ /^[[:alnum:]][[:alnum:]_.@+\/-]*:$/ && / artifact requires sudo,/) {
              name = substr($1, 1, length($1) - 1)
              if (!seen[name]++) names = names (length(names) ? ", " : "") name
            }
          }
          END {
            if (length(names)) print "Casks requiring sudo: " names
            if (blocked) print "Homebrew sudo is disabled. Check brew autoupdate logs and retry in Terminal."
          }
        ' "$run_log")
        if [ -n "$summary" ]; then
          printf '\n%s\n' "$summary" >>"$run_log"
        fi
      fi
    SH
  end

  def shell_export(name, value)
    "export #{name}=#{Shellwords.escape(value)}"
  end

  def homebrew_environment
    # Homebrew also exports defaults and process state before running the tap.
    # Only snapshot preferences supplied by the user when brew tracks them.
    names = Homebrew::EnvConfig::ENVS.keys.select do |name|
      name.start_with?("HOMEBREW_") &&
        (!Homebrew::EnvConfig.respond_to?(:user_set_variable?) || Homebrew::EnvConfig.user_set_variable?(name))
    end.map(&:to_s)
    names |= %w[
      XDG_CONFIG_HOME HOMEBREW_XDG_CONFIG_HOME
      all_proxy ftp_proxy http_proxy https_proxy no_proxy
    ]
    # The updater manages sudo and source fallback itself. System env-file
    # priority must be evaluated by Homebrew on every invocation.
    names -= %w[
      HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK
      HOMEBREW_NO_SUDO
      HOMEBREW_SUDO_THROUGH_SUDO_USER
      HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY
    ]

    names.sort.each_with_object({}) do |name, environment|
      next unless ENV.key?(name)
      # Match Homebrew's credential-name filtering, also excluding secret references.
      next if name.match?(/cookie|key|token|password|passphrase|auth|secret|credential/i)

      value = ENV.fetch(name)
      # Proxies can omit the scheme. Signed mirror URLs can contain query credentials.
      next if value.match?(%r{://[^\s/]*@})
      next if name.match?(/(?:_proxy|_DOMAIN|_URL|_REMOTE)\z/) && value.match?(/[@?#]/)

      environment[name] = value
    end
  end
end
