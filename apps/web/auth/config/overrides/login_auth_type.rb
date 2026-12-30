# apps/web/auth/config/overrides/login_auth_type.rb
#
# frozen_string_literal: true

module Auth::Config::Overrides
  # Notes how the person signs in, for before_login (config/hooks/login.rb).
  # Rodauth does not tell it, and authenticated_by is not set by then.
  module LoginAuthType
    module Login
      attr_reader :login_auth_type

      def login(auth_type)
        @login_auth_type = auth_type
        super
      end
    end

    def self.configure(auth)
      auth.auth_class_eval { prepend Auth::Config::Overrides::LoginAuthType::Login }
    end
  end
end
