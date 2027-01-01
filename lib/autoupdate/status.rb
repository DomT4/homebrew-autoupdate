# frozen_string_literal: true

require "plist"

module Autoupdate
  module_function

  def autoupdate_running?
    # Method from Homebrew.
    # https://github.com/Homebrew/brew/blob/c9c7f4/Library/Homebrew/utils/popen.rb
    Utils.popen_read("/bin/launchctl", "list").include?(Autoupdate::Core.name)
  end

  def autoupdate_not_configured?
    !File.exist?(Autoupdate::Core.plist)
  end

  def date_of_last_modification
    if File.exist?(Autoupdate::Core.location/"brew_autoupdate")
      birth = File.birthtime(Autoupdate::Core.location/"brew_autoupdate")
      formatted_string = birth.strftime("%F")
    else
      formatted_string = "Unable to determine date of command invocation. Please report this."
    end
    formatted_string
  end

  def autoupdate_inadvisably_old_message
    creation = File.birthtime(Autoupdate::Core.location/"brew_autoupdate").to_date
    days_old = (Date.today - creation).to_i

    return if days_old < 90

    <<~EOS
      Autoupdate has been running for more than 90 days. Please consider
      periodically deleting and re-starting this command to ensure the
      latest features are enabled for you.
    EOS
  end

  def status
    running = autoupdate_running?
    installed = File.exist?(Autoupdate::Core.location/"brew_autoupdate")

    if running || installed
      state = running ? "running" : "stopped"
      puts "Autoupdate is installed and #{state}."
      puts
      puts "Initialised: #{date_of_last_modification}"
      puts configuration_summary
      puts
      puts autoupdate_inadvisably_old_message if autoupdate_inadvisably_old_message
    elsif autoupdate_not_configured?
      puts "Autoupdate is not configured. Use `brew autoupdate start` to begin."
    else
      puts <<~EOS
        Autoupdate cannot determine its status.
        Please feel free to file an issue with further information here:
        https://github.com/DomT4/homebrew-autoupdate/issues
      EOS
    end
  end

  def configuration_summary
    plist = Plist.parse_xml(Autoupdate::Core.plist, marshal: false) || {}
    interval = plist["StartInterval"]
    calendar = plist["StartCalendarInterval"]
    script = updater_script
    status_script = script.gsub(" upgrade --no-ask", " upgrade")
    details = []

    if calendar
      calendar_time = Autoupdate::Interval::CalendarTime.new(calendar["Hour"].to_i, calendar["Minute"].to_i)
      details << "Schedule: every #{Autoupdate::Interval.describe(calendar_time)}"
    elsif interval
      details << "Schedule: every #{Autoupdate::Interval.describe(interval.to_i)} (#{interval} seconds)"
    end
    run_at_login = plist["RunAtLoad"] ? "yes" : "no"
    cleanup = script.include?("#{Autoupdate::Core.brew} cleanup") ? "yes" : "no"
    ac_power_only = script.include?("/usr/bin/pmset -g ps") ? "yes" : "no"
    details << "Run at login: #{run_at_login}"
    details << "Upgrade: #{upgrade_summary(status_script)}"
    details << "Cleanup: #{cleanup}"
    details << "AC power only: #{ac_power_only}"
    details << "Greedy cask upgrades: yes" if status_script.match?(/ upgrade(?: --cask)? -v --greedy\b/)
    if sudo_disabled?(script)
      source = case script[/^# Sudo disabled by (--no-sudo|HOMEBREW_NO_SUDO)$/, 1]
      when "--no-sudo" then "--no-sudo"
      when "HOMEBREW_NO_SUDO" then "inherited from HOMEBREW_NO_SUDO"
      else "legacy script, recreate the job to enable runtime checks"
      end
      details << "Homebrew sudo: disabled (#{source})"
    end
    details << "GUI sudo prompt: yes" if script.include?("brew_autoupdate_sudo_gui")
    details << "Sudo authentication: native PAM (60-second timeout)" if script.include?("pam_upgrade()")
    notification_mode = case script[%r{notifier/notify\.sh "\$status" "\$run_log" (\w+)}, 1]
    when "always" then "yes"
    when "error" then "failures only"
    else
      script.include?("/usr/bin/open -g") ? "yes (legacy)" : "no"
    end
    details << "Notifications: #{notification_mode}"
    details << "Logs: #{plist["StandardOutPath"]}" if plist["StandardOutPath"]

    details.join("\n")
  rescue => e
    "Configuration: unable to read (#{e.message})"
  end

  def updater_script
    File.read(Autoupdate::Core.location/"brew_autoupdate")
  rescue Errno::ENOENT
    ""
  end

  def upgrade_summary(script)
    formulae = script.include?("#{Autoupdate::Core.brew} upgrade --formula")
    casks = script.include?("#{Autoupdate::Core.brew} upgrade --cask")
    if script.include?("brew_autoupdate_leaves")
      return casks ? "top-level formulae and casks" : "top-level formulae only"
    end

    brew = Regexp.escape(Autoupdate::Core.brew.to_s)
    package_names = %r{[a-zA-Z0-9_.@/-]+(?: [a-zA-Z0-9_.@/-]+)*}
    selected_upgrade = script.match(/#{brew} upgrade(?: (--formula|--cask))? -v(?: --greedy)? (#{package_names})/)
    if selected_upgrade && selected_upgrade[2] != "--greedy"
      type = case selected_upgrade[1]
      when "--formula" then "formulae"
      when "--cask" then "casks"
      else "packages"
      end
      return "selected #{type} (#{selected_upgrade[2].strip})"
    end

    return "formulae and casks" if formulae && casks
    return "formulae only" if formulae
    return "casks only" if casks

    "no"
  end
end
