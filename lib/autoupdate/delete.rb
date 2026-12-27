# frozen_string_literal: true

module Autoupdate
  module_function

  def delete
    LaunchAgent.unload! if LaunchAgent.loaded?
    Autoupdate.cleanup

    puts "Homebrew will no longer autoupdate and the plist has been deleted."
  end
end
