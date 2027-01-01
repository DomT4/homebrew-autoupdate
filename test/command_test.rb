# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "fileutils"
require "open3"
# Required for standalone tests on Ruby 3.4.
require "pathname" # rubocop:disable Lint/RedundantRequireStatement
require "shellwords"
require "tmpdir"

class CommandTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__).freeze
  BREW = ENV.fetch("HOMEBREW_BREW_FILE") do
    directory = ENV.fetch("PATH").split(File::PATH_SEPARATOR).find do |dir|
      path = File.join(dir, "brew")
      File.file?(path) && File.executable?(path)
    end
    raise "Homebrew executable not found in PATH" unless directory

    File.expand_path("brew", directory)
  end.freeze
  ENVIRONMENT = {
    "HOMEBREW_NO_ANALYTICS"        => "1",
    "HOMEBREW_NO_AUTO_UPDATE"      => "1",
    "HOMEBREW_NO_INSTALL_FROM_API" => "1",
    "HOMEBREW_NO_COLOR"            => "1",
    "LC_ALL"                       => "C",
    "SUDO_ASKPASS"                 => nil,
    "HOMEBREW_NO_SUDO"             => nil,
  }.freeze
  VERSION = File.read(File.join(ROOT, "VERSION")).strip.freeze

  GENERATE_UPDATER = <<~RUBY
    require "abstract_command"
    require "json"
    root, temporary_directory, has_casks, environment = ARGV.shift(4)
    require File.join(root, "cmd/autoupdate")
    require File.join(root, "lib/autoupdate")
    directory = Pathname.new(temporary_directory)
    # Set test preferences after brew has sanitised its environment.
    # Keep the test runner's temporary config out of generated scripts.
    ENV.delete("XDG_CONFIG_HOME")
    ENV.delete("HOMEBREW_XDG_CONFIG_HOME")
    preferences = JSON.parse(environment)
    preferences.each { |name, value| ENV[name] = value }
    ENV["HOMEBREW_USER_SET_VARS"] = preferences.keys.join(" ")
    caskroom = (HOMEBREW_PREFIX/"Caskroom").to_s
    Pathname.prepend(Module.new do
      define_method(:exist?) { to_s == caskroom ? has_casks == "true" : super() }
    end)
    Autoupdate::Core.define_singleton_method(:location) { directory/"config" }
    Autoupdate::Core.define_singleton_method(:logs) { (directory/"logs").to_s }
    Autoupdate::Core.define_singleton_method(:fallback_logs) { directory.to_s }
    Autoupdate::Core.define_singleton_method(:plist) { (directory/"agent.plist").to_s }
    Autoupdate::Core.define_singleton_method(:brew) { directory/"fake-brew" }
    Autoupdate::Notify.define_singleton_method(:command) { |mode:| ":" }
    Autoupdate::LaunchAgent.define_singleton_method(:loaded?) { false }
    Autoupdate::LaunchAgent.define_singleton_method(:load!) { nil }
    Homebrew::Cmd::Autoupdate.new(ARGV).run
    puts Autoupdate.configuration_summary
  RUBY

  def test_root_help_lists_subcommands
    stdout, stderr, status = brew_autoupdate("--help")

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Usage: brew autoupdate subcommand"
    assert_includes stdout, "Subcommands:"
    assert_includes stdout, "start:"
    assert_includes stdout, "status:"
    assert_includes stdout, "logs:"
    assert_includes stdout, "brew autoupdate start 12h --upgrade --cleanup --immediate"
    assert_includes stdout, "--only=wget,node,firefox"
    assert_includes stdout, "brew autoupdate logs --follow"
    assert_includes stdout, "--no-sudo"
    assert_includes stdout, "brew autoupdate start --help"
  end

  def test_start_help_lists_only_start_options
    stdout, stderr, status = brew_autoupdate("start", "--help")

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Usage: brew autoupdate start"
    assert_includes stdout, "--upgrade"
    assert_includes stdout, "--formula"
    assert_includes stdout, "--cask"
    assert_includes stdout, "--cleanup"
    assert_includes stdout, "--no-sudo"
    assert_includes stdout, "--notify-on-error"
    assert_includes stdout, "--no-notify"
    assert_includes stdout, "--pam"
    refute_includes stdout, "--follow"
    refute_includes stdout, "--lines"
  end

  def test_start_help_documents_the_clock_time_schedule
    stdout, stderr, status = brew_autoupdate("start", "--help")

    assert_predicate status, :success?, stderr
    assert_includes stdout, "00:00"
  end

  def test_logs_help_lists_only_log_options
    stdout, stderr, status = brew_autoupdate("logs", "--help")

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Usage: brew autoupdate logs"
    assert_includes stdout, "--follow"
    assert_includes stdout, "--lines"
    refute_includes stdout, "--upgrade"
  end

  def test_help_for_subcommands_without_options_shows_full_invocation
    %w[stop delete status version].each do |subcommand|
      stdout, stderr, status = brew_autoupdate(subcommand, "--help")

      assert_predicate status, :success?, stderr
      assert_includes stdout, "Usage: brew autoupdate #{subcommand}"
    end
  end

  def test_options_are_rejected_for_the_wrong_subcommand
    output, status = brew_autoupdate_error("status", "--upgrade")

    refute_predicate status, :success?
    assert_includes output, "The `status` subcommand does not accept the `--upgrade` switch."
  end

  def test_upgrade_options_enforce_dependencies_and_conflicts
    output, status = brew_autoupdate_error("start", "--greedy")
    refute_predicate status, :success?
    assert_includes output, "`--greedy` cannot be passed without `--upgrade`."

    output, status = brew_autoupdate_error("start", "--only=wget")
    refute_predicate status, :success?
    assert_includes output, "`--only` cannot be passed without `--upgrade`."

    output, status = brew_autoupdate_error("start", "--upgrade", "--only=wget", "--leaves-only")
    refute_predicate status, :success?
    assert_includes output, "Options --only and --leaves-only are mutually exclusive."
  end

  def test_notification_modes_are_mutually_exclusive
    output, status = brew_autoupdate_error("start", "--notify-on-error", "--no-notify")

    refute_predicate status, :success?
    assert_includes output, "Options --notify-on-error and --no-notify are mutually exclusive."
  end

  def test_pam_requires_sudo_and_sudo_still_requires_upgrade
    output, status = brew_autoupdate_error("start", "--upgrade", "--pam")
    refute_predicate status, :success?
    assert_includes output, "`--pam` cannot be passed without `--sudo`."

    output, status = brew_autoupdate_error("start", "--sudo", "--pam")
    refute_predicate status, :success?
    assert_includes output, "`--sudo` cannot be passed without `--upgrade`."
  end

  def test_pam_with_sudo_and_upgrade_reaches_interval_validation
    output, status = brew_autoupdate_error("start", "invalid", "--upgrade", "--sudo", "--pam")
    refute_predicate status, :success?
    assert_includes output, "The interval must be positive seconds"
  end

  def test_invalid_intervals_are_rejected_before_starting
    output, status = brew_autoupdate_error("start", "tomorrow")

    refute_predicate status, :success?
    assert_includes output, "The interval must be positive seconds"
  end

  def test_invalid_clock_times_are_rejected_before_starting
    output, status = brew_autoupdate_error("start", "24:00")

    refute_predicate status, :success?
    assert_includes output, "The interval must be positive seconds"
  end

  def test_log_line_count_must_be_positive
    output, status = brew_autoupdate_error("logs", "--lines=0")

    refute_predicate status, :success?
    assert_includes output, "`--lines` must be a positive integer."
  end

  def test_legacy_subcommand_switches_remain_supported
    stdout, stderr, status = brew_autoupdate("--status")

    assert_predicate status, :success?, stderr
    assert_match(/Autoupdate is (?:installed|not configured)/, stdout)
  end

  def test_start_reports_a_failed_or_ineffective_load
    [[:stopped, :load_failed], [:stopped, :load, :stopped]].each do |steps|
      stdout, stderr, status = run_with_launchctl("start", *steps)

      refute_predicate status, :success?
      assert_includes stderr, "Failed to load"
      refute_includes stdout, "Homebrew will now automatically update"
    end
  end

  def test_start_reports_success_after_loading
    stdout, stderr, status = run_with_launchctl("start", :stopped, :load, :loaded)

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Homebrew will now automatically update"
  end

  def test_stop_reports_an_unload_failure
    [[:loaded, :unload_failed], [:loaded, :unload, :loaded]].each do |steps|
      stdout, stderr, status = run_with_launchctl("stop", *steps)

      refute_predicate status, :success?
      assert_includes stderr, "Failed to unload"
      refute_includes stdout, "Homebrew will no longer autoupdate."
    end
  end

  def test_stop_rejects_an_already_stopped_agent
    stdout, stderr, status = run_with_launchctl("stop", :stopped)

    refute_predicate status, :success?
    assert_includes stderr, "Autoupdate is not currently running"
    refute_includes stdout, "Homebrew will no longer autoupdate."
  end

  def test_stop_keeps_configuration_and_logs
    stdout, stderr, status = run_with_launchctl("stop", :loaded, :unload, :stopped)

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Homebrew will no longer autoupdate."
  end

  def test_delete_preserves_files_if_unload_fails_or_agent_remains_loaded
    [[:loaded, :unload_failed], [:loaded, :unload, :loaded]].each do |steps|
      stdout, stderr, status = run_with_launchctl("delete", *steps)

      refute_predicate status, :success?
      assert_includes stderr, "Failed to unload"
      refute_includes stdout, "the plist has been deleted"
    end
  end

  def test_delete_preserves_files_if_launchctl_cannot_list_jobs
    [[:list_failed], [:loaded, :unload, :list_failed]].each do |steps|
      stdout, stderr, status = run_with_launchctl("delete", *steps)

      refute_predicate status, :success?
      assert_includes stderr, "Failed to check"
      refute_includes stdout, "the plist has been deleted"
    end
  end

  def test_delete_cleans_up_after_unloading_or_if_already_stopped
    [[:loaded, :unload, :stopped], [:stopped]].each do |steps|
      stdout, stderr, status = run_with_launchctl("delete", *steps, deleted: true)

      assert_predicate status, :success?, stderr
      assert_includes stdout, "the plist has been deleted"
    end
  end

  def test_version_uses_the_shared_version_file
    stdout, stderr, status = brew_autoupdate("version")

    assert_predicate status, :success?, stderr
    assert_match(/\AVersion #{Regexp.escape(VERSION)}\n/o, stdout)
    refute_includes stdout, "Last Changed"
  end

  def test_generated_upgrade_commands_disable_confirmation
    [[], ["--leaves-only"], ["--only=firefox"]].each do |options|
      with_updater("--upgrade", "--sudo", "--pam", *options) do |directory, _|
        commands = (directory/"config").glob("brew_autoupdate*").flat_map do |file|
          file.read.scan(/fake-brew upgrade (\S+)/).flatten
        end
        assert_equal Array.new(options.include?("--only=firefox") ? 1 : 2, "--no-ask"), commands
      end
    end
  end

  def test_sudo_askpass_extracts_and_decodes_pinentry_data
    source = File.read(File.join(ROOT, "lib/autoupdate/start.rb"))
    awk_program = source.match(%r{/usr/bin/awk '([^']+)'})&.captures&.first

    refute_nil awk_program

    pinentry_output = "D p%25ss\nD  leading space\nD \tleading tab\nD D\nOK\n"
    stdout, stderr, status = Open3.capture3("/usr/bin/awk", awk_program, stdin_data: pinentry_output)

    assert_predicate status, :success?, stderr
    assert_equal "p%ss\n leading space\n\tleading tab\nD\n", stdout
  end

  def test_sudo_askpass_is_refreshed_when_its_contents_change
    source = File.read(File.join(ROOT, "lib/autoupdate/start.rb"))

    assert_includes source, "!sudo_gui_script.exist? || sudo_gui_script.read != sudo_gui_script_contents"
    assert_includes source, "sudo_gui_script.atomic_write(sudo_gui_script_contents)"
  end

  def test_pam_limits_validation_to_the_cask_upgrade
    environment = { "SUDO_ASKPASS" => "/custom/askpass" }
    with_updater("--upgrade", "--sudo", "--pam", environment: environment) do |directory, stdout|
      script = directory/"config/brew_autoupdate"
      assert_includes stdout, "Sudo authentication: native PAM"
      refute_includes stdout, "GUI sudo prompt: yes"
      refute_path_exists directory/"config/brew_autoupdate_sudo_gui"
      refute_includes script.read, "/custom/askpass"
      assert_includes script.read, "/usr/bin/timeout -f -s KILL 60 /usr/bin/sudo -S -v"
      assert_includes script.read, "trap cancel_validation HUP INT TERM"
      assert_includes script.read, 'kill -ALRM "$validation"'
      assert_operator script.read.index("trap - HUP INT TERM"), :<, script.read.index('exec "$@"')
      assert_includes script.read, "export HOMEBREW_SUDO_CHECKED=1 SUDO_ASKPASS=/usr/bin/false"
      assert_includes script.read, "pam_upgrade #{directory}/fake-brew upgrade --no-ask --cask"
      refute_includes script.read, "pam_upgrade #{directory}/fake-brew upgrade --no-ask --formula"
      _, stderr, status = Open3.capture3("/bin/sh", "-n", script.to_s)
      assert_predicate status, :success?, stderr
    end
  end

  def test_pam_selected_packages
    with_updater("--upgrade", "--sudo", "--pam", "--only=firefox") do |directory, stdout|
      script = (directory/"config/brew_autoupdate").read
      assert_includes script, "pam_upgrade #{directory}/fake-brew upgrade --no-ask -v firefox"
      assert_includes stdout, "Upgrade: selected packages (firefox)"
    end
  end

  def test_no_sudo_requires_upgrade_and_conflicts_with_sudo
    output, status = brew_autoupdate_error("start", "--no-sudo")
    refute_predicate status, :success?
    assert_includes output, "`--no-sudo` cannot be passed without `--upgrade`."

    output, status = brew_autoupdate_error("start", "--upgrade", "--sudo", "--no-sudo")
    refute_predicate status, :success?
    assert_includes output, "Options --sudo and --no-sudo are mutually exclusive."
  end

  def test_no_sudo_disables_askpass_and_reports_only_blocked_upgrades
    Dir.mktmpdir do |temp|
      directory = Pathname.new(temp)
      brew = directory/"fake-brew"
      brew.write <<~SH
        #!/bin/sh
        [ "$HOMEBREW_NO_SUDO" = 1 ] && [ -z "${SUDO_ASKPASS+x}" ] || exit 99
        [ "$1" = autoupdate ] && exit 0
        echo "$*"
        if [ "$1" = upgrade ] && [ -n "$FAILURE" ]; then
          echo "$FAILURE" >&2
          exit 17
        fi
      SH
      brew.chmod 0755
      stdout, stderr, status = generate_updater(
        directory, "--upgrade", "--cask", "--no-sudo", "--cleanup", environment: { "SUDO_ASKPASS" => "/test/askpass" }
      )
      assert_predicate status, :success?, stderr
      assert_includes stdout, "Homebrew sudo: disabled (--no-sudo)"
      refute_includes stdout, "Sudo authentication: native PAM"
      refute_includes stderr, "Casks that require"
      script = directory/"config/brew_autoupdate"
      refute_includes script.read, "/test/askpass"
      refute_predicate directory/"config/brew_autoupdate_sudo_gui", :exist?

      env = { "SUDO_ASKPASS" => "/inherited/helper", "HOMEBREW_NO_SUDO" => nil, "FAILURE" => nil }
      stdout, stderr, status = Open3.capture3(env, script.to_s)
      assert_predicate status, :success?, stderr
      assert_includes stdout, "upgrade --no-ask --cask -v\ncleanup"

      ["sudo is unavailable or HOMEBREW_NO_SUDO is set.",
       "sudo is unavailable or disabled by HOMEBREW_NO_SUDO.",
       "Download failed"].each do |failure|
        stdout, _, status = Open3.capture3(env.merge("FAILURE" => failure), script.to_s)
        assert_equal 17, status.exitstatus
        assert_includes stdout, failure
        assert_equal failure.start_with?("sudo"), stdout.include?("retry in Terminal")
        refute_includes stdout, "cleanup"
        assert_equal 1, stdout.lines.grep(/^upgrade /).length
      end
    end
  end

  def test_no_sudo_summarises_identified_casks_once_for_a_mixed_batch
    Dir.mktmpdir do |temp|
      directory = Pathname.new(temp)
      brew = directory/"fake-brew"
      brew.write <<~SH
        #!/bin/sh
        [ "$1" = autoupdate ] && exit 0
        echo "$*"
        if [ "$3" = --cask ]; then
          for name in first second first; do
            echo "Error: $name: The pkg artifact requires sudo, but sudo is unavailable or HOMEBREW_NO_SUDO is set." >&2
          done
          echo "==> Upgrading unrelated"
          exit 1
        fi
      SH
      brew.chmod 0755
      _, stderr, status = generate_updater(directory, "--upgrade", "--greedy", "--no-sudo", "--cleanup")
      assert_predicate status, :success?, stderr
      refute_includes stderr, "Casks that require"
      stdout, _, status = Open3.capture3((directory/"config/brew_autoupdate").to_s)
      assert_equal 1, status.exitstatus
      assert_includes stdout, "upgrade --no-ask --formula -v\nupgrade --no-ask --cask -v --greedy"
      assert_includes stdout, "==> Upgrading unrelated"
      assert_equal ["Casks requiring sudo: first, second"], stdout.lines(chomp: true).grep(/^Casks requiring sudo:/)
      assert_includes stdout.lines.last, "retry in Terminal"
      refute_includes stdout, "cleanup"
    end
  end

  def test_no_sudo_propagates_leaves_failures
    Dir.mktmpdir do |temp|
      directory = Pathname.new(temp)
      brew = directory/"fake-brew"
      brew.write <<~SH
        #!/bin/sh
        case "$1" in
          leaves) echo wget ;;
          upgrade) echo 'sudo is unavailable or disabled by HOMEBREW_NO_SUDO.' >&2; exit 23 ;;
          cleanup) echo cleanup ;;
        esac
      SH
      brew.chmod 0755
      _, stderr, status = generate_updater(
        directory, "--upgrade", "--formula", "--leaves-only", "--no-sudo", "--cleanup"
      )
      assert_predicate status, :success?, stderr
      stdout, _, status = Open3.capture3((directory/"config/brew_autoupdate").to_s)
      assert_equal 23, status.exitstatus
      assert_includes stdout, "retry in Terminal"
      refute_includes stdout, "cleanup"
    end
  end

  def test_no_sudo_checks_homebrews_effective_setting_before_each_command
    [[], ["--no-sudo"]].each do |options|
      Dir.mktmpdir("autoupdate-no-sudo") do |config|
        env_file = Pathname.new(config)/"homebrew/brew.env"
        env_file.dirname.mkpath
        environment = { "XDG_CONFIG_HOME" => config, "HOMEBREW_NO_SUDO" => options.empty? ? "1" : nil }
        with_updater("--upgrade", "--only=wget", "--cleanup", *options, environment: environment) do |dir, _|
          # Let real Homebrew load brew.env and run the check from this checkout.
          # Only simulate update, upgrade and cleanup.
          (dir/"fake-brew").write <<~SH
            #!/bin/sh
            if [ "$1" = autoupdate ]; then
              shift
              exec #{BREW.shellescape} ruby -- -e 'require "abstract_command"
                require File.join(ARGV.shift, "cmd/autoupdate")
                Homebrew::Cmd::Autoupdate.new(ARGV).run' #{ROOT.shellescape} "$@"
            fi
            echo "ran $1"
            if [ "$1" = "$CLEAR_AFTER" ]; then
              echo HOMEBREW_NO_SUDO= > "$XDG_CONFIG_HOME/homebrew/brew.env"
            fi
          SH
          script = (dir/"config/brew_autoupdate").to_s
          env = ENVIRONMENT.merge("XDG_CONFIG_HOME" => nil, "HOMEBREW_XDG_CONFIG_HOME" => nil)
          env_file.write "HOMEBREW_NO_SUDO=\n"
          stdout, stderr, status = Open3.capture3(env, script)
          refute_predicate status, :success?, stderr
          assert_includes stdout, "Check brew.env"
          refute_match(/^ran /, stdout)

          env_file.write "# Use the saved preference\n"
          stdout, stderr, status = Open3.capture3(env.merge("CLEAR_AFTER" => "update"), script)
          refute_predicate status, :success?, stderr
          assert_includes stdout, "Check brew.env"
          assert_equal ["ran update"], stdout.lines(chomp: true).grep(/^ran /)

          env_file.write "HOMEBREW_NO_SUDO=1\n"
          stdout, stderr, status = Open3.capture3(env, script)
          assert_predicate status, :success?, "#{stdout}\n#{stderr}"
          assert_equal ["ran update", "ran upgrade", "ran cleanup"], stdout.lines(chomp: true).grep(/^ran /)
        end
      end
    end
  end

  def test_stopped_leaves_job_retains_its_checks_and_stops_if_the_check_fails
    with_updater("--upgrade", "--formula", "--leaves-only", "--no-sudo", "--cleanup") do |dir, _|
      _, stderr, status = generate_updater(dir, "--upgrade", "--leaves-only")
      assert_predicate status, :success?, stderr
      (dir/"fake-brew").write <<~SH
        #!/bin/sh
        case "$1" in
          autoupdate) if [ -f "#{dir}/listed" ]; then exit 42; fi ;;
          leaves) touch "#{dir}/listed"; echo wget ;;
          *) echo "ran $1" ;;
        esac
      SH
      stdout, _, status = Open3.capture3((dir/"config/brew_autoupdate").to_s)
      assert_equal 42, status.exitstatus
      assert_equal ["ran update"], stdout.lines(chomp: true).grep(/^ran /)
    end
  end

  def test_legacy_no_sudo_job_is_identified_without_rewriting_it
    Dir.mktmpdir do |temp|
      script = Pathname.new(temp)/"config/brew_autoupdate"
      script.dirname.mkpath
      script.write "export HOMEBREW_NO_SUDO=1\n"
      stdout, stderr, status = generate_updater(temp)
      assert_predicate status, :success?, stderr
      assert_includes stdout, "legacy script, recreate the job to enable runtime checks"
      assert_equal "export HOMEBREW_NO_SUDO=1\n", script.read
    end
  end

  def test_changing_no_sudo_on_a_stopped_job_requires_reconfiguration
    [["export SUDO_ASKPASS=/saved/helper", "--no-sudo"],
     ["export HOMEBREW_NO_SUDO=1", "--sudo"]].each do |saved, option|
      Dir.mktmpdir do |temp|
        directory = Pathname.new(temp)
        (directory/"config").mkpath
        script = directory/"config/brew_autoupdate"
        script.write saved
        _, stderr, status = generate_updater(directory, "--upgrade", option)
        refute_predicate status, :success?
        assert_includes stderr, "The saved sudo setting differs"
        assert_equal saved, script.read
        refute_predicate directory/"agent.plist", :exist?
      end
    end
  end

  def test_no_sudo_is_opt_in_and_survives_a_restart
    [[], ["--no-sudo"]].each do |options|
      Dir.mktmpdir do |temp|
        script = Pathname.new(temp)/"config/brew_autoupdate"
        _, stderr, status = generate_updater(
          temp, "--upgrade", "--only=wget", *options, environment: { "SUDO_ASKPASS" => "/custom/helper" }
        )
        assert_predicate status, :success?, stderr
        saved = script.read
        assert_equal options.empty?, saved.include?("export SUDO_ASKPASS=/custom/helper")
        assert_equal options.any?, saved.include?("export HOMEBREW_NO_SUDO=1")
        stdout, stderr, status = generate_updater(temp)
        assert_predicate status, :success?, stderr
        assert_equal saved, script.read
        assert_equal options.any?, stdout.include?("Homebrew sudo: disabled")
      end
    end
  end

  def test_package_type_options_require_upgrade
    %w[--formula --cask].each do |option|
      output, status = brew_autoupdate_error("start", option)
      refute_predicate status, :success?
      assert_includes output, "`#{option}` cannot be passed without `--upgrade`."

      output, status = brew_autoupdate_error("status", option)
      refute_predicate status, :success?
      assert_includes output, "The `status` subcommand does not accept the `#{option}` switch."
    end
  end

  def test_start_without_upgrade_remains_update_only
    assert_updater_calls [], ["update"], "no"
  end

  def test_default_and_explicit_both_upgrade_formulae_and_casks
    [[], %w[--formula --cask], %w[--cask --formula]].each do |options|
      assert_updater_calls ["--upgrade", *options],
                           ["update", "upgrade --no-ask --formula -v", "upgrade --no-ask --cask -v"],
                           "formulae and casks"
    end
  end

  def test_formula_only_does_not_upgrade_or_warn_about_casks
    assert_updater_calls %w[--upgrade --formula --cleanup],
                         ["update", "upgrade --no-ask --formula -v", "cleanup"], "formulae only"
  end

  def test_cask_only_does_not_upgrade_formulae
    assert_updater_calls %w[--upgrade --cask --greedy],
                         ["update", "upgrade --no-ask --cask -v --greedy"], "casks only"
  end

  def test_missing_caskroom_skips_cask_upgrades
    assert_updater_calls %w[--upgrade --cask], ["update"], "no", has_casks: false
    assert_updater_calls %w[--upgrade], ["update", "upgrade --no-ask --formula -v"],
                         "formulae only", has_casks: false
  end

  def test_package_selection_is_restricted_to_the_selected_type
    [
      [%w[--formula], " --formula", "formulae"],
      [%w[--cask], " --cask", "casks"],
      [%w[--formula --cask], "", "packages"],
      [[], "", "packages"],
    ].each do |options, flag, type|
      assert_updater_calls ["--upgrade", "--only=wget,firefox", *options],
                           ["update", "upgrade --no-ask#{flag} -v wget firefox"],
                           "selected #{type} (wget firefox)"
    end
  end

  def test_greedy_upgrades_casks_with_default_or_explicit_both_types
    [[], %w[--formula --cask], %w[--cask --formula]].each do |options|
      assert_updater_calls ["--upgrade", "--greedy", *options],
                           ["update", "upgrade --no-ask --formula -v", "upgrade --no-ask --cask -v --greedy"],
                           "formulae and casks"
    end
  end

  def test_greedy_rejects_formula_only_upgrades
    output, status = brew_autoupdate_error("start", "--upgrade", "--formula", "--greedy")
    refute_predicate status, :success?
    assert_includes output, "`--greedy` requires cask upgrades"
  end

  def test_greedy_with_package_lists_that_include_casks
    [
      [[], "", "packages"],
      [%w[--cask], " --cask", "casks"],
      [%w[--formula --cask], "", "packages"],
    ].each do |options, flag, type|
      assert_updater_calls ["--upgrade", "--only=firefox", "--greedy", *options],
                           ["update", "upgrade --no-ask#{flag} -v --greedy firefox"],
                           "selected #{type} (firefox)"
    end
  end

  def test_leaves_selection_with_formula_only_skips_casks
    assert_updater_calls %w[--upgrade --formula --leaves-only],
                         ["update", "leaves", "upgrade --no-ask --formula -v wget"], "top-level formulae only"
    assert_updater_calls %w[--upgrade --formula --cask --leaves-only],
                         ["update", "leaves", "upgrade --no-ask --formula -v wget", "upgrade --no-ask --cask -v"],
                         "top-level formulae and casks"
  end

  def test_cask_only_rejects_leaves_selection_before_starting
    output, status = brew_autoupdate_error("start", "--upgrade", "--cask", "--leaves-only")
    refute_predicate status, :success?
    assert_includes output, "`--leaves-only` requires formula upgrades"
  end

  def test_generated_updater_preserves_homebrew_preferences
    environment = {
      # These five preferences were passed through before registry-based capture.
      "HOMEBREW_CACHE"                         => "/tmp/Custom Brew Cache",
      "HOMEBREW_LOGS"                          => "/tmp/Custom Brew Logs",
      "HOMEBREW_DEVELOPER"                     => "1",
      "HOMEBREW_NO_ANALYTICS"                  => "1",
      "HOMEBREW_CASK_OPTS"                     => "--appdir=/Applications",
      "HOMEBREW_AUTO_UPDATE_SECS"              => "86400",
      "HOMEBREW_NO_UPDATE_REPORT_NEW"          => "1",
      "HOMEBREW_CLEANUP_MAX_AGE_DAYS"          => "30",
      "HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS" => "1",
      "HOMEBREW_API_AUTO_UPDATE_SECS"          => "900",
      "HOMEBREW_AUTO_UPDATE_QUIET"             => "1",
      "HOMEBREW_NO_AUTOREMOVE"                 => "1",
      "HOMEBREW_NO_INSTALL_CLEANUP"            => "1",
      "HOMEBREW_NO_CLEANUP_FORMULAE"           => "node,python",
      "HOMEBREW_CLEANUP_PERIODIC_FULL_DAYS"    => "7",
      "HOMEBREW_NO_UPGRADE_QUIT_CASKS"         => "1",
      "HOMEBREW_UPGRADE_GREEDY_CASKS"          => "iterm2,obsidian",
      "HOMEBREW_DOWNLOAD_CONCURRENCY"          => "2",
      "HOMEBREW_CURL_RETRIES"                  => "5",
      "HOMEBREW_NO_INSECURE_REDIRECT"          => "1",
      "HOMEBREW_VERIFY_ATTESTATIONS"           => "1",
      "HOMEBREW_NO_SUDO"                       => "1",
      "HOMEBREW_LOCK_CONTEXT"                  => "scheduled updater",
      "http_proxy"                             => "http://127.0.0.1:8080",
      "https_proxy"                            => "http://127.0.0.1:8080",
      "all_proxy"                              => "socks5://127.0.0.1:1080",
      "ftp_proxy"                              => "http://127.0.0.1:8080",
      "no_proxy"                               => "localhost,127.0.0.1",
    }
    with_updater(environment: environment) do |directory, _|
      (directory/"fake-brew").write "#!/bin/sh\n/usr/bin/env\n"
      # A LaunchAgent starts without the preferences exported by the user's shell.
      absent_environment = environment.transform_values { nil }
      stdout, stderr, status = Open3.capture3(absent_environment, (directory/"config/brew_autoupdate").to_s)
      assert_predicate status, :success?, stderr
      actual = stdout.lines(chomp: true).each_with_object({}) do |line, values|
        name, value = line.split("=", 2)
        values[name] = value if environment.key?(name)
      end
      assert_equal environment, actual
    end
  end

  def test_saved_cask_preferences_keep_explicit_upgrade_and_cleanup_options
    environment = {
      "HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS" => "1",
      "HOMEBREW_NO_UPGRADE_QUIT_CASKS"         => "1",
      "HOMEBREW_NO_INSTALL_CLEANUP"            => "1",
    }
    with_updater("--upgrade", "--cask", "--greedy", "--cleanup", environment: environment) do |directory, _|
      (directory/"fake-brew").write <<~SH
        #!/bin/sh
        [ "$HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS" = 1 ] || exit 91
        [ "$HOMEBREW_NO_UPGRADE_QUIT_CASKS" = 1 ] || exit 92
        [ "$HOMEBREW_NO_INSTALL_CLEANUP" = 1 ] || exit 93
        echo "$*"
      SH
      stdout, stderr, status = Open3.capture3(
        environment.transform_values { nil }, (directory/"config/brew_autoupdate").to_s
      )
      assert_predicate status, :success?, stderr
      assert_equal ["update", "upgrade --no-ask --cask -v --greedy", "cleanup"], stdout.lines(chomp: true).drop(1)
    end
  end

  def test_exported_no_sudo_uses_the_same_policy_as_the_switch
    environment = { "HOMEBREW_NO_SUDO" => "1", "SUDO_ASKPASS" => "/custom/helper" }
    [[], ["--no-sudo"]].each do |options|
      with_updater("--upgrade", *options, environment: environment) do |directory, stdout|
        script = (directory/"config/brew_autoupdate").read
        assert_equal 1, script.lines.grep(/^export HOMEBREW_NO_SUDO=/).length
        source = options.empty? ? "inherited from HOMEBREW_NO_SUDO" : "--no-sudo"
        assert_includes stdout, "Homebrew sudo: disabled (#{source})"
        assert_includes script, "unset SUDO_ASKPASS"
        refute_includes script, "/custom/helper"
      end
    end

    Dir.mktmpdir do |temp|
      _, stderr, status = generate_updater(temp, "--upgrade", "--sudo", environment: environment)
      refute_predicate status, :success?
      assert_includes stderr, "conflicts with HOMEBREW_NO_SUDO"
      refute_predicate Pathname.new(temp)/"agent.plist", :exist?
    end
  end

  def test_captured_homebrew_preferences_are_shell_escaped
    environment = { "HOMEBREW_NO_UPDATE_REPORT_NEW" => "1 $(printf injected); value with spaces" }
    with_updater(environment: environment) do |directory, _|
      (directory/"fake-brew").write <<~SH
        #!/bin/sh
        printf '%s\\n' "$HOMEBREW_NO_UPDATE_REPORT_NEW"
      SH
      stdout, stderr, status = Open3.capture3((directory/"config/brew_autoupdate").to_s)
      assert_predicate status, :success?, stderr
      assert_equal [environment.fetch("HOMEBREW_NO_UPDATE_REPORT_NEW")], stdout.lines(chomp: true).drop(1)
    end
  end

  def test_credentials_and_homebrew_process_state_are_not_saved
    environment = {
      "HOMEBREW_GITHUB_API_TOKEN"                 => "test-only-not-a-real-token",
      "HOMEBREW_GITHUB_PACKAGES_TOKEN"            => "test-only-not-a-real-token",
      "HOMEBREW_DOCKER_REGISTRY_BASIC_AUTH_TOKEN" => "test-only-not-a-real-token",
      "HOMEBREW_DOCKER_REGISTRY_TOKEN"            => "test-only-not-a-real-token",
      "HOMEBREW_BUNDLE_SECRETS"                   => "test-only-secret-reference",
      "HOMEBREW_COMMAND_DEPTH"                    => "99",
      "HOMEBREW_USER_SET_VARS"                    => "test-only-process-state",
      "HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"        => "1",
      "HOMEBREW_SUDO_THROUGH_SUDO_USER"           => "1",
      "HOMEBREW_UNKNOWN_CUSTOM_SETTING"           => "test-only-unknown-setting",
      "HOMEBREW_API_DOMAIN"                       => "https://user:test-only-password@example.invalid/api",
      "http_proxy"                                => "http://user:test-only-password@127.0.0.1:8080",
      "https_proxy"                               => "user:test-only-password@proxy.invalid:8080",
      "HOMEBREW_BOTTLE_DOMAIN"                    => "https://example.invalid/?signature=test-only-password",
      "HOMEBREW_PIP_INDEX_URL"                    => "https://example.invalid/#test-only-password",
    }
    with_updater(environment: environment) do |directory, _|
      script = (directory/"config/brew_autoupdate").read
      environment.each_key { |name| refute_match(/^export #{name}=/, script) }
      refute_includes script, "test-only-not-a-real-token"
      refute_includes script, "test-only-password"
    end
  end

  def test_unset_preferences_are_not_replaced_with_homebrew_defaults
    environment = {
      "HOMEBREW_CACHE"                     => nil,
      "HOMEBREW_LOGS"                      => nil,
      "HOMEBREW_DEVELOPER"                 => nil,
      "HOMEBREW_NO_ANALYTICS"              => nil,
      "HOMEBREW_CASK_OPTS"                 => nil,
      "HOMEBREW_CURL_RETRIES"              => nil,
      "HOMEBREW_DOWNLOAD_CONCURRENCY"      => nil,
      "HOMEBREW_NO_UPGRADE_QUIT_CASKS"     => nil,
      "HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK" => "0",
    }
    with_updater(environment: environment) do |directory, _|
      script = (directory/"config/brew_autoupdate").read
      environment.each { |name, value| refute_match(/^export #{name}=/, script) if value.nil? }
      refute_match(/^export (?:HOMEBREW_)?XDG_CONFIG_HOME=/, script)
      assert_includes script, "export HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK=1"
      refute_includes script, "export HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK=0"
    end
  end

  def test_custom_homebrew_config_directory_is_preserved
    Dir.mktmpdir("autoupdate-xdg") do |config_home|
      %w[XDG_CONFIG_HOME HOMEBREW_XDG_CONFIG_HOME].each do |config_variable|
        environment = { "XDG_CONFIG_HOME" => nil, "HOMEBREW_XDG_CONFIG_HOME" => nil }
        environment[config_variable] = config_home
        with_updater(environment: environment) do |directory, _|
          (directory/"fake-brew").write <<~SH
            #!/bin/sh
            printf '%s\\n' "$#{config_variable}"
          SH
          stdout, stderr, status = Open3.capture3(
            { "XDG_CONFIG_HOME" => nil, "HOMEBREW_XDG_CONFIG_HOME" => nil },
            (directory/"config/brew_autoupdate").to_s,
          )
          assert_predicate status, :success?, stderr
          assert_equal [config_home], stdout.lines(chomp: true).drop(1)
        end
      end
    end
  end

  def test_homebrew_reloads_brew_env_without_regenerating_the_updater
    assert_predicate Pathname.new(BREW), :absolute?
    Dir.mktmpdir("autoupdate-brew-env") do |config_home|
      homebrew_config = Pathname.new(config_home)/"homebrew"
      homebrew_config.mkpath
      env_file = homebrew_config/"brew.env"
      environment = { "XDG_CONFIG_HOME" => config_home, "HOMEBREW_CURL_RETRIES" => "2" }
      with_updater(environment: environment) do |directory, _|
        (directory/"fake-brew").write <<~SH
          #!/bin/sh
          exec #{BREW.shellescape} ruby -- -e 'puts ENV.fetch("HOMEBREW_CURL_RETRIES")'
        SH
        ["3", "4"].each do |retries|
          env_file.write "HOMEBREW_CURL_RETRIES=#{retries}\n"
          stdout, stderr, status = Open3.capture3(
            { "XDG_CONFIG_HOME" => nil, "HOMEBREW_XDG_CONFIG_HOME" => nil },
            (directory/"config/brew_autoupdate").to_s,
          )
          assert_predicate status, :success?, "#{stdout}\n#{stderr}"
          assert_equal [retries], stdout.lines(chomp: true).drop(1)
        end
      end
    end
  end

  private

  def with_updater(*options, environment: {})
    Dir.mktmpdir("autoupdate-start") do |temp|
      directory = Pathname.new(temp)
      (directory/"fake-brew").write "#!/bin/sh\nexit 0\n"
      (directory/"fake-brew").chmod 0755
      stdout, stderr, status = generate_updater(directory, *options, environment: environment)
      assert_predicate status, :success?, "#{stdout}\n#{stderr}"
      yield directory, stdout
    end
  end

  # Homebrew reads the user's brew.env before running the Ruby snippet.
  def brew_ruby(script, *arguments)
    Dir.mktmpdir("autoupdate-config") do |config_home|
      env = ENVIRONMENT.merge("XDG_CONFIG_HOME" => config_home, "HOMEBREW_XDG_CONFIG_HOME" => nil)
      Open3.capture3(env, BREW, "ruby", "--", "-e", script, *arguments, chdir: ROOT)
    end
  end

  def generate_updater(directory, *options, environment: {}, has_casks: true)
    brew_ruby(GENERATE_UPDATER, ROOT, directory.to_s, has_casks.to_s, JSON.generate(environment), "start", *options)
  end

  # Exercise the real command and cleanup paths in a temporary home. Each step
  # describes a launchctl response, so an unexpected load or unload fails the test.
  def run_with_launchctl(command, *steps, deleted: false)
    Dir.mktmpdir do |home|
      library = File.join(home, "Library")
      label = "com.github.domt4.homebrew-autoupdate.test"
      files = [
        File.join(library, "LaunchAgents", "#{label}.plist"),
        File.join(library, "Application Support", label, "brew_autoupdate"),
        File.join(library, "Logs", label, "#{label}.out"),
        File.join(library, "Logs", "#{label}.out"),
      ]
      files.each do |path|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "original") if command != "start"
      end

      script = <<~RUBY
        require_relative "cmd/autoupdate"
        require_relative "lib/autoupdate"
        ENV["HOME"] = #{home.inspect}
        Autoupdate::Core.define_singleton_method(:name) { #{label.inspect} }
        steps = #{steps.inspect}
        result = Struct.new(:success?, :stdout)
        SystemCommand.define_singleton_method(:run) do |executable, args:|
          raise "Unexpected executable" unless executable == "/bin/launchctl"

          step = steps.shift
          case args
          when ["list"]
            next result.new(false, "") if step == :list_failed
            raise "Unexpected list" unless [:loaded, :stopped].include?(step)
            label = Autoupdate::Core.name
            label += ".other" if step == :stopped
            result.new(true, "-\\t0\\t" + label + "\\n")
          when ["load", Autoupdate::Core.plist], ["unload", Autoupdate::Core.plist]
            action = args.first
            raise "Unexpected action" unless [action, action + "_failed"].include?(step.to_s)
            result.new(step.to_s == action, "")
          else
            raise "Unexpected launchctl arguments"
          end
        end
        Homebrew::Cmd::Autoupdate.new([#{command.inspect}]).run
        raise "Missing launchctl calls" unless steps.empty?
      RUBY
      output = brew_ruby(script)
      if command != "start"
        files.each do |path|
          if deleted
            refute File.exist?(path), "Expected #{path} to be deleted"
          else
            assert_equal "original", File.read(path)
          end
        end
      end
      output
    end
  end

  def assert_updater_calls(options, expected, summary, has_casks: true)
    Dir.mktmpdir("autoupdate-types") do |temporary_directory|
      directory = Pathname.new(temporary_directory)
      fake_brew = directory/"fake-brew"
      calls = directory/"calls"
      fake_brew.write <<~SH
        #!/bin/sh
        printf '%s\\n' "$*" >> "#{calls}"
        if [ "$1" = leaves ]; then printf '%s\\n' wget; fi
      SH
      fake_brew.chmod 0755
      stdout, stderr, status = generate_updater(directory, "24h", *options, has_casks: has_casks)
      assert_predicate status, :success?, "#{stdout}\n#{stderr}"
      assert_includes stdout, "Upgrade: #{summary}\n"
      assert_equal expected.any? { |call| call.include?("--greedy") }, stdout.include?("Greedy cask upgrades: yes")
      if summary.end_with?("formulae only")
        refute_includes stderr, "Casks that require"
      end
      script = (directory/"config/brew_autoupdate").to_s
      _stdout, stderr, status = Open3.capture3("/bin/sh", "-n", script)
      assert_predicate status, :success?, stderr
      _stdout, stderr, status = Open3.capture3(script)
      assert_predicate status, :success?, stderr
      assert_equal expected, calls.readlines(chomp: true)
    end
  end

  def brew_autoupdate(*arguments)
    brew_ruby(
      'require "abstract_command"; require File.join(ARGV.shift, "cmd/autoupdate"); Homebrew::Cmd::Autoupdate.new(ARGV).run',
      ROOT, *arguments
    )
  end

  def brew_autoupdate_error(*arguments)
    stdout, stderr, status = brew_autoupdate(*arguments)
    ["#{stdout}\n#{stderr}", status]
  end
end
