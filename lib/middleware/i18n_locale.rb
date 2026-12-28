# lib/middleware/i18n_locale.rb
#
# frozen_string_literal: true

module Middleware
  # I18nLocale middleware
  #
  # Sets the I18n.locale for the duration of the request based on the
  # locale detected by Otto::Locale::Middleware (stored in otto.locale).
  #
  # This middleware provides thread-safe locale scoping using I18n.with_locale,
  # ensuring each request operates in its own locale context without affecting
  # other concurrent requests.
  #
  # Middleware order:
  # 1. Otto::Locale::Middleware sets env['otto.locale']
  # 2. This middleware resolves it to a locale I18n has, writes that back to
  #    env['otto.locale'] and wraps the request
  #
  # The write-back matters: Otto also accepts the primary code of a regional
  # locale ('fr' where fr_FR and fr_CA are configured, see
  # MiddlewareStack.build_available_locales), and no translations exist under
  # that code. Controllers, logic classes and the mails they send all read
  # env['otto.locale'], and I18n.t raises I18n::InvalidLocale for a code it
  # does not have.
  #
  # Usage:
  #   use Middleware::I18nLocale, fallback_locale: { 'fr' => %w[fr_FR fr_CA en] }
  #
  class I18nLocale
    # @param app [#call] Rack application
    # @param fallback_locale [Hash{String => Array<String>}, nil] locale code
    #   to its fallback chain, the same map Otto::Locale::Middleware gets
    def initialize(app, fallback_locale: nil)
      @app             = app
      @fallback_locale = fallback_locale || {}
    end

    # Process the request with scoped I18n.locale
    #
    # @param env [Hash] Rack environment
    # @return [Array] Rack response tuple
    #
    def call(env)
      locale             = resolve(env['otto.locale'])
      env['otto.locale'] = locale.to_s

      # Set locale for this request thread only
      I18n.with_locale(locale) do
        @app.call(env)
      end
    end

    private

    # The locale I18n has for a detected code: the code itself, else a regional
    # variant of the language (in the order of its configured fallback chain,
    # then of the available locales), else the rest of the chain, else the
    # default.
    #
    # @param detected [String, nil] code from Otto::Locale::Middleware
    # @return [Symbol] one of I18n.available_locales, or I18n.default_locale
    def resolve(detected)
      available = I18n.available_locales.map(&:to_s)
      code      = detected.to_s
      return code.to_sym if available.include?(code)

      chain    = Array(@fallback_locale[code]).map(&:to_s) & available
      variants = available.select { |name| !code.empty? && name.start_with?("#{code}_") }

      [*(chain & variants), *variants, *chain].first&.to_sym || I18n.default_locale
    end
  end
end
