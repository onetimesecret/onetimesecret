# lib/onetime/initializers/warn_demo_mode.rb
#
# frozen_string_literal: true

module Onetime
  module Initializers
    # WarnDemoMode initializer
    #
    # Says at boot that demo mode is on. One environment variable (DEMO_MODE)
    # makes an install remove shared secrets and receipts on a timer, turns
    # billing off and stops or restricts mail, so every process started with
    # it states that in its log. It needs only logging, so it also runs in
    # the boots that skip the datastore.
    #
    # It changes nothing: the settings were read and checked before the
    # config was loaded (Onetime::DemoMode.from_env in Onetime.boot!).
    class WarnDemoMode < Onetime::Boot::Initializer
      @depends_on = [:logging]
      @optional   = true

      MESSAGE = 'Demo mode is on: shared secrets and receipts are removed at every ' \
                'purge interval, billing is off and mail is restricted'

      def should_skip?
        !Onetime.demo_mode.enabled?
      end

      def execute(_context)
        demo = Onetime.demo_mode

        OT.boot_logger.warn MESSAGE,
          purge_interval: demo.purge_interval,
          billing_enabled: Onetime.billing_config.enabled?,
          mail: demo.mail_disabled? ? 'disabled' : 'allowed domains only',
          mail_allowed_domains: demo.mail_allowed_domains
      end
    end
  end
end
