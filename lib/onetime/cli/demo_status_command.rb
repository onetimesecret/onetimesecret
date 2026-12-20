# lib/onetime/cli/demo_status_command.rb
#
# frozen_string_literal: true

require 'json'
require_relative '../operations/demo_status'

module Onetime
  module CLI
    class DemoStatusCommand < Command
      desc 'Report demo mode, mail policy and purge status as JSON'

      def call(**)
        boot_application!
        puts JSON.pretty_generate(Onetime::Operations::DemoStatus.call)
      end
    end

    register 'demo status', DemoStatusCommand
  end
end
