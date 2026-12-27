# frozen_string_literal: true

require "system_command"
require "utils/output"

module Autoupdate
  module LaunchAgent
    extend Utils::Output::Mixin

    module_function

    def loaded?
      result = SystemCommand.run("/bin/launchctl", args: ["list"])
      odie "Failed to check whether #{Core.name} is loaded." unless result.success?

      # The third column is the job label, even when the job has no active PID.
      result.stdout.each_line.any? { |line| line.chomp.split(nil, 3)[2] == Core.name }
    end

    # Legacy launchctl load/unload can exit successfully without changing the job.
    def load!
      result = SystemCommand.run("/bin/launchctl", args: ["load", Core.plist])
      odie "Failed to load #{Core.plist}." if !result.success? || !loaded?
    end

    def unload!
      result = SystemCommand.run("/bin/launchctl", args: ["unload", Core.plist])
      odie "Failed to unload #{Core.plist}." if !result.success? || loaded?
    end
  end
end
