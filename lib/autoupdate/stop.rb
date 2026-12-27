# frozen_string_literal: true

module Autoupdate
  module_function

  def stop
    unless LaunchAgent.loaded?
      odie "Autoupdate is not currently running; cannot stop a command that is not running."
    end

    LaunchAgent.unload!
    puts "Homebrew will no longer autoupdate."
  end
end
