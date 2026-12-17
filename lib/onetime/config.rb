# lib/onetime/config.rb
#
# frozen_string_literal: true

require 'date' # ensure Date/Time constants resolve for permitted_classes
require 'ipaddr' # check_admin_allowed_cidrs parses ADMIN_ALLOWED_CIDRS at boot
require 'json' # String#to_json for YAML-safe BRAND_* interpolation (see brand block)
require 'public_suffix' # validate_link_domains! parses LINK_DOMAINS entries at boot
require_relative 'utils/admin_host_allowlist' # check_admin_allowed_hosts classifies ADMIN_ALLOWED_HOSTS at boot
require_relative 'utils/canonical_hosts' # validate_domain_anchors! derives the anchors at boot
require_relative 'config/reader'
require_relative 'config/strict_keys'
require_relative 'utils/config_resolver'
require_relative 'utils/domain_parser'
require_relative 'utils/enumerables'

module Onetime
  # Loads, merges, and normalizes the YAML/ENV configuration.
  #
  # ## Changing the config surface
  #
  # The config shape is mirrored in several places that drift silently. When you
  # add, rename, or remove a config key or its backing BRAND_*/ENV var, update
  # all four in the same change:
  #
  #   1. etc/defaults/config.defaults.yaml — the shipped default and its ENV wiring.
  #   2. Zod contracts under src/schemas/contracts/config/ (and the flattened
  #      bootstrap payload in src/schemas/contracts/bootstrap.ts) so the frontend
  #      validates the new shape.
  #   3. DEPRECATIONS (below) — add an entry when a key or ENV var is removed or
  #      relocated, so boot warns/raises per compatibility.deprecated_config_mode.
  #   4. docs/architecture/*.md and .env.reference — keep the operator-facing docs
  #      and the ENV reference in sync.
  module Config
    extend self

    using Familia::Refinements::TimeLiterals

    unless defined?(SERVICE_PATHS)
      SERVICE_PATHS = %w[/etc/onetime ./etc ./etc/defaults].freeze
      UTILITY_PATHS = %w[~/.onetime /etc/onetime ./etc ./etc/defaults].freeze
      DEFAULTS      = {
        'site' => {
          'secret' => nil,
          'secret_options' => {
            'default_ttl' => 7.days,
            # These DEFAULTS are the effective values when the YAML config
            # sets ttl_options to nil (e.g. no TTL_OPTIONS env var). The
            # deep_merge nil-preservation rule means nil in YAML keeps
            # this array intact. The max here (30.days) becomes the global
            # TTL ceiling — override via TTL_OPTIONS env var in production
            # if a lower cap is needed.
            'ttl_options' => [
              60.seconds,     # 60 seconds (was missing from v0.20.5)
              5.minutes,      # 300 seconds
              30.minutes,     # 1800
              1.hour,         # 3600
              4.hours,        # 14400
              12.hours,       # 43200
              1.day,          # 86400
              3.days,         # 259200
              1.week,         # 604800
              2.weeks,        # 1209600
              30.days,        # 2592000
            ],
            # Ceiling for secrets created without an account. A default, not an
            # invariant: operators may raise or lower it (env TTL_MAX_ANONYMOUS).
            # Resolved and bounded by
            # WithEntitlements.configured_anonymous_max_ttl.
            'ttl_max_anonymous' => 7.days,
            'passphrase' => {
              'required' => false,
              'minimum_length' => 4,
              'maximum_length' => 128,
              'enforce_complexity' => false,
            },
            # Limits on the secret content itself. maximum_length is the
            # server-enforced ceiling on secret body size and the single
            # source of truth for the client-side textarea hint (exposed via
            # public config as secret_options.content.maximum_length).
            'content' => {
              'maximum_length' => 10_000,
            },
            'password_generation' => {
              'default_length' => 12,
              # Server-enforced ceiling on requested generated-password length.
              # Rejects oversized `length` before allocation (DoS guard); mirrors
              # the frontend Zod max so client/server limits stay in lockstep.
              'maximum_length' => 128,
              'length_options' => [8, 12, 16, 20, 24, 32],
              'character_sets' => {
                'uppercase' => true,
                'lowercase' => true,
                'numbers' => true,
                'symbols' => false,
                'exclude_ambiguous' => true,
              },
            },
          },
          'interface' => {
            'ui' => { 'enabled' => true },
            'api' => {
              'enabled' => true,
              'guest_routes' => {
                'enabled' => true,
                'conceal' => true,
                'generate' => true,
                'reveal' => true,
                'burn' => true,
                'show' => true,
                'receipt' => true,
              },
            },
          },
          # All keys that we want to explicitly be set to false when enabled
          # is false, should be represented in this hash.
          'authentication' => {
            'enabled' => false,
            'signin' => false,
            'signup' => false,
            'autoverify' => false,
            'allowed_signup_domains' => [],
          },
          # Colonel admin surfaces posture, two independent factors (#4062).
          #
          # allowed_hosts unset (default) = the host gate falls back to the
          # canonical ANCHOR hosts (features.domains.default / site.host) and
          # their www. variants, so the admin surfaces stop answering on tenant
          # custom domains and link-pool domains. `*` disables it. The gate
          # self-disables when no configured entry is a routable hostname (the
          # stock localhost / bare-IP posture).
          #
          # NO 'allowed_hosts' KEY HERE — deliberate, do not "complete" this
          # block by adding one. deep_merge has an explicit `v2.nil? -> v1`
          # arm, so a default would resolve unset ADMIN_ALLOWED_HOSTS (the
          # YAML renders nil) back to that default and make the set-but-blank
          # case (which must WARN at boot, see check_admin_allowed_hosts)
          # indistinguishable from unset. Unset must stay nil; every consumer
          # reads the value through AdminHostAllowlist.classify, which takes
          # nil. Same rule as features.domains.link_domains below. (#4127)
          #
          # allowed_cidrs empty (default) = the network gate is a no-op; both
          # /colonel and /api/colonel stay reachable from any IP, gated only by
          # the two app-layer auth layers. Set to private CIDRs on cloud to
          # require an in-network (VPN/private) origin as defense-in-depth.
          #
          # See lib/onetime/middleware/admin_network_isolation.rb.
          'admin' => {
            'allowed_cidrs' => [],
          },
        },
        'features' => {
          'regions' => { 'enabled' => false },
          'domains' => {
            'enabled' => false,
            # When true, secret creation against an unverified custom
            # share_domain raises a form error, under every validation
            # strategy. When false (default), creation still requires the
            # domain to be served (see serve_unverified). Canonical domains
            # are unaffected.
            'require_verified' => false,
            # When true, every registered custom domain that has an
            # organization is served whatever its ownership state, and a
            # warning is logged at boot.
            # When false (default), a domain is served only once its
            # ownership is verified under a strategy that checks ownership
            # (CustomDomain#served_as_tenant?). Read as a strict boolean.
            'serve_unverified' => false,
            # NO 'link_domains' KEY HERE — deliberate, do not "complete" this
            # block by adding one. deep_merge has an explicit `v2.nil? -> v1`
            # arm, so a default would resolve unset LINK_DOMAINS back to that
            # default and make the set-but-empty case (which must raise at
            # boot, see validate_link_domains!) impossible to detect. Unset
            # must stay nil. (#4063)
          },
          'incoming' => {
            'enabled' => false,
            'memo_max_length' => 50,
            'default_ttl' => 604_800, # 7 days
            'default_passphrase' => nil,
            'recipients' => [],
          },
          'secret_activity' => {
            'collect' => true,
            'max_events' => 10_000,
            'max_guest_events' => 10_000,
            'coalesce_window' => 3600,
          },
        },
        'internationalization' => {
          'enabled' => false,
          'default_locale' => 'en',
          'date_format' => 'locale',
          'datetime_format' => 'locale',
        },
        'mail' => {},
        'diagnostics' => {
          'enabled' => false,
        },
        'development' => {
          'enabled' => false,
          'frontend_host' => '',
          'allow_nil_global_secret' => false, # defaults to a secure setting
        },
        'compatibility' => {
          # How the boot process responds when a deprecated config key or
          # env var is detected: 'strict' raises OT::ConfigError, 'warn'
          # logs and continues, 'silent' ignores. See DEPRECATIONS.
          'deprecated_config_mode' => 'strict',
        },
        'experimental' => {
          # Opt-in, not-yet-stable feature flags. Each flag is safe to disable
          # at any time (rollback is a config flip); flags graduate out of this
          # section once stable. Present here as a defensive default so the key
          # always resolves even when a deployment's YAML omits the section.
          #
          # Currently empty: the Colonel admin-console cutover flag was retired
          # once the rebuilt console became the sole admin frontend. See
          # docs/specs/colonel-ui/50-cutover-hardening.md.
        },
      }

      # Declarative manifest of removed and deprecated configuration keys.
      #
      # Each entry maps a deprecated config path and/or the env var that
      # used to populate it to a migration message. check_deprecations
      # scans these at boot; compatibility.deprecated_config_mode decides
      # whether a match raises OT::ConfigError ('strict'), logs ('warn'),
      # or is ignored ('silent').
      #
      # Fields:
      #   path:     Array of keys to dig into conf (optional)
      #   env:      Environment variable name (optional)
      #   trigger:  Proc that receives the path value; returns true to fire (optional)
      #             When absent, any non-nil value triggers. Use for type-specific checks.
      #   severity: :warn marks a soft deprecation — the legacy value still works
      #             (via a fallback shim), so detection only ever logs, even under
      #             the 'strict' policy ('silent' still suppresses it). Entries
      #             without severity describe removed keys and follow the policy
      #             as-is, raising under 'strict'.
      #   message:  User-facing migration guidance
      DEPRECATIONS = [
        {
          path: %w[site interface ui homepage trusted_proxy_depth],
          env: 'UI_HOMEPAGE_TRUSTED_PROXY_DEPTH',
          message: <<~MSG.chomp,
            site.interface.ui.homepage.trusted_proxy_depth is ignored. Configure proxy
            depth globally via site.network.trusted_proxy (TRUSTED_PROXY_ENABLED,
            TRUSTED_PROXY_MODE=depth, TRUSTED_PROXY_DEPTH).
          MSG
        },
        {
          path: %w[site interface ui homepage trusted_ip_header],
          env: 'UI_HOMEPAGE_TRUSTED_IP_HEADER',
          message: <<~MSG.chomp,
            site.interface.ui.homepage.trusted_ip_header is ignored. Configure the
            forwarding header globally via site.network.trusted_proxy.header
            (TRUSTED_PROXY_HEADER).
          MSG
        },
        {
          path: %w[site domains],
          env: nil,
          message: <<~MSG.chomp,
            site.domains is ignored. This config moved to features.domains;
            only the new path is read.
          MSG
        },
        {
          path: %w[site regions],
          env: nil,
          message: <<~MSG.chomp,
            site.regions is ignored. This config moved to features.regions;
            only the new path is read.
          MSG
        },
        {
          path: %w[features regions jurisdictions],
          env: nil,
          # Only trigger on Array (old YAML format), not String (new ENV format)
          trigger: ->(value) { value.is_a?(Array) },
          message: <<~MSG.chomp,
            features.regions.jurisdictions array format is deprecated. Use JURISDICTIONS env var
            (format: EU:eu.example.com,CA:ca.example.com) instead.
          MSG
        },
        # Brand identity consolidation (#3612): the brand: block is the single
        # authority for brand identity. The legacy header.branding path and its
        # unprefixed env vars still work via normalize_brand fallbacks, so these
        # are soft (severity: :warn) — boot warns with the one-line fix but
        # never refuses to start a working install.
        {
          env: 'SITE_NAME',
          severity: :warn,
          message: <<~MSG.chomp,
            SITE_NAME is deprecated. Set BRAND_PRODUCT_NAME (brand.product_name) instead;
            the SITE_NAME value is honored as a fallback for now.
          MSG
        },
        {
          env: 'LOGO_URL',
          severity: :warn,
          message: <<~MSG.chomp,
            LOGO_URL is deprecated. Set BRAND_LOGO_URL (brand.logo_url) instead;
            the LOGO_URL value is honored as a fallback for now.
          MSG
        },
        {
          env: 'LOGO_ALT',
          severity: :warn,
          message: <<~MSG.chomp,
            LOGO_ALT is deprecated. Set BRAND_LOGO_ALT (brand.logo_alt) instead;
            the LOGO_ALT value is honored as a fallback for now.
          MSG
        },
        {
          path: %w[site interface ui header branding],
          env: nil,
          severity: :warn,
          message: <<~MSG.chomp,
            site.interface.ui.header.branding is deprecated. Brand identity moved to the
            brand: block (BRAND_PRODUCT_NAME, BRAND_LOGO_URL, BRAND_LOGO_ALT); masthead
            layout knobs moved to site.interface.ui.header.logo (href, show_name,
            prominent — LOGO_LINK, LOGO_SHOW_NAME, LOGO_PROMINENT are unchanged).
            Legacy values are honored as fallbacks for now.
          MSG
        },
        # WebAuthn sub-feature env flags joined the AUTH_ family (and switched
        # from presence-based to == 'true' semantics). No fallback shim — the
        # features were never functional under the old names, so the old vars
        # are simply ignored; severity: :warn points operators at the rename
        # without refusing boot.
        {
          env: 'WEBAUTHN_AUTOFILL',
          severity: :warn,
          message: <<~MSG.chomp,
            WEBAUTHN_AUTOFILL is ignored. Set AUTH_WEBAUTHN_AUTOFILL=true
            (auth: full.features.webauthn_autofill) to enable passkey autofill;
            only the literal string 'true' enables it.
          MSG
        },
        {
          env: 'WEBAUTHN_VERIFY_ACCOUNT',
          severity: :warn,
          message: <<~MSG.chomp,
            WEBAUTHN_VERIFY_ACCOUNT is ignored. Set AUTH_WEBAUTHN_VERIFY_ACCOUNT=true
            (auth: full.features.webauthn_verify_account) to enable passkey-based
            account verification; only the literal string 'true' enables it.
          MSG
        },
        # End-user feedback feature removed (POST /api/v3/feedback, the
        # /feedback page, its storage and staff email). The old keys and env
        # vars have no effect anymore. severity: :warn so a leftover value in
        # an existing env file or config.yaml logs a hint but never refuses
        # boot, even under the 'strict' policy.
        {
          path: %w[emailer feedback_to],
          env: 'FEEDBACK_TO_EMAIL',
          severity: :warn,
          message: <<~MSG.chomp,
            emailer.feedback_to (FEEDBACK_TO_EMAIL) is ignored: the feedback feature was
            removed. Remove it from your config and environment.
          MSG
        },
        {
          path: %w[redis dbs feedback],
          env: 'VALKEY_DBS_FEEDBACK',
          severity: :warn,
          message: <<~MSG.chomp,
            redis.dbs.feedback (VALKEY_DBS_FEEDBACK / REDIS_DBS_FEEDBACK) is ignored: the
            feedback feature was removed. Remove it from your config and environment.
          MSG
        },
        {
          env: 'REDIS_DBS_FEEDBACK',
          severity: :warn,
          message: <<~MSG.chomp,
            REDIS_DBS_FEEDBACK is ignored: the feedback feature was removed. Remove it
            from your environment.
          MSG
        },
        {
          env: 'WORKSPACE_FEEDBACK_URL',
          severity: :warn,
          message: <<~MSG.chomp,
            WORKSPACE_FEEDBACK_URL is ignored: the workspace footer Feedback link was
            removed. Remove it from your environment.
          MSG
        },
        {
          env: 'WORKSPACE_FEEDBACK_ENABLED',
          severity: :warn,
          message: <<~MSG.chomp,
            WORKSPACE_FEEDBACK_ENABLED is ignored: the workspace footer Feedback link was
            removed. Remove it from your environment.
          MSG
        },
      ].freeze

    end

    attr_reader :env, :base, :bootstrap
    attr_writer :path

    # Normalizes environment variables prior to loading and rendering the YAML
    # configuration. In some cases, this might include setting default values
    # and ensuring necessary environment variables are present.
    def before_load
      # In v0.20.6, REGIONS_ENABLE was renamed to REGIONS_ENABLED for
      # consistency. We ensure both are considered for compatability.
      ENV['REGIONS_ENABLED'] = ENV.values_at('REGIONS_ENABLED', 'REGIONS_ENABLE').compact.first || 'false'
    end

    # Load a YAML configuration file with layered defaults support.
    #
    # When etc/defaults/config.defaults.yaml exists, it is loaded first as
    # the base layer. The environment-specific file (from +path+) is then
    # deep-merged on top so overrides win. This ensures sections defined
    # only in the defaults file are visible in all environments without
    # manual duplication. See #3322.
    #
    # The YAML layer merge uses preserve_nils: false, so an explicit nil in
    # the environment file replaces the defaults-file value with nil. The
    # in-code DEFAULTS merge in after_load treats nil the other way: there
    # nil means "not specified", so a key that Config::DEFAULTS sets gets the
    # DEFAULTS value back. A nil from the YAML stays nil after boot only for
    # keys that DEFAULTS does not set. For example, a nil
    # site.secret_options.passphrase.minimum_length reads as 4 after boot.
    #
    # @param path [String] (optional) path to the environment-specific YAML
    #   file. When nil, layered defaults are applied automatically. When an
    #   explicit path is given, only that file is loaded (no defaults layer).
    # @return [Hash] the parsed, merged YAML data
    #
    def load(path = nil)
      using_default_path = path.nil?
      path             ||= self.path
      loading_file       = path

      if path.nil? || path.empty?
        raise ArgumentError, 'Config path not set (checked etc/config.yaml and SERVICE_PATHS)'
      end

      unless File.readable?(path)
        raise ArgumentError, "Config not readable: #{path}"
      end

      base_config = if using_default_path
        defaults_file = Onetime::Utils::ConfigResolver.defaults_path('config')
        if defaults_file && defaults_file != path
          loading_file = defaults_file # track for rescue reporting
          load_yaml_with_erb(defaults_file)
        else
          {}
        end
      else
        {}
      end

      loading_file = path
      env_config   = load_yaml_with_erb(path)

      if base_config.empty?
        env_config
      else
        Onetime::Utils::Enumerables.deep_merge(base_config, env_config, preserve_nils: false)
      end
    rescue StandardError => ex
      OT.le "Error loading config: #{loading_file}"

      if OT.debug?
        begin
          template_lines = File.read(loading_file).split("\n")
          template_lines.each_with_index do |line, index|
            OT.ld "Line #{index + 1}: #{line}"
          end
        rescue StandardError => debug_ex
          OT.ld "Could not read template for debug output: #{debug_ex.message}"
        end
      end

      OT.le ex.message
      OT.le ex.backtrace.join("\n")
      raise OT::ConfigError.new(ex.message)
    end

    def load_yaml_with_erb(path)
      parsed_template = ERB.new(File.read(path))
      # Use safe_load so a malicious config file cannot instantiate arbitrary
      # Ruby objects (!ruby/object). Symbol is permitted for values
      # (mail.truemail uses them); a Symbol key (`:host:`) is converted to a
      # String by string_keys below. Date and Time are permitted so an unquoted
      # date/time in a deployment's config (e.g. `expires: 2026-01-02`) loads
      # as a Date/Time instance rather than raising Psych::DisallowedClass and
      # breaking boot (per issue #3498's recommendation). aliases: true keeps
      # anchors/aliases working, matching the config validator
      # (operations/config/validate.rb) so a config that validates also boots;
      # the validator's permitted_classes are kept in sync with this list.
      data            = YAML.safe_load(parsed_template.result, permitted_classes: [Symbol, Date, Time], aliases: true) || {}

      # Per file, before the layer merge, so `:host` and `host` in one file
      # raise instead of one silently replacing the other.
      string_keys(data)
    end
    private :load_yaml_with_erb

    # Coerce a TTL config value to Integer seconds, failing loud on a date/time.
    # safe_load permits Date/Time (#3498) so unquoted dates in *other* fields
    # don't break boot, but a date/time in a numeric TTL field is a quoting
    # mistake: Date#to_i raises NoMethodError, and Time#to_i silently yields a
    # ~56yr TTL. Reject both with an actionable error; String/Float still coerce.
    def coerce_ttl_seconds(value, field)
      return value if value.is_a?(Integer)

      if value.is_a?(Date) || value.is_a?(Time)
        raise OT::ConfigError,
          "#{field} must be a number of seconds, not a date/time (#{value.inspect}); " \
          'quote the value or use integer seconds'
      end

      value.to_i
    end
    private :coerce_ttl_seconds

    # After loading the configuration, this method processes and validates the
    # configuration, setting defaults and ensuring required elements are present.
    # It also performs deep copy protection to prevent mutations from propagating
    # to shared configuration instances.
    #
    # @param loaded_config [Hash] The loaded, unprocessed configuration hash in raw form
    # @return [Hash] The processed configuration hash with defaults applied and security measures in place
    def after_load(loaded_config)
      # SAFETY MEASURE: Deep Copy Protection
      # Create a deep copy of the configuration to prevent unintended mutations
      # This protects against side effects when multiple components access the same config
      # Without this, modifications to the config in one component could affect others.
      #
      # String keys from here on, whatever produced loaded_config (an
      # explicit-path load, a test, apply_config). Read `loaded`, never
      # loaded_config, for the values as given before DEFAULTS are merged in.
      loaded = loaded_config.nil? ? {} : string_keys(deep_clone(loaded_config))
      conf   = loaded

      # SAFETY MEASURE: Validation and Default Security Settings
      # Ensure all critical security-related configurations exist
      conf = deep_merge(DEFAULTS, conf) # TODO: We don't need to re-assign `conf`

      raise_concerns(conf)

      # MIGRATION VALIDATION: Detect deprecated configuration keys / env vars
      # and respond per compatibility.deprecated_config_mode.
      # Must run BEFORE jurisdiction parsing so trigger proc sees original type.
      check_deprecations(conf)

      # Parse jurisdictions from string env var format AFTER deprecation check.
      # Format: "EU:eu.example.com,CA:ca.example.com" -> array of hashes
      # The trigger proc above only fires on Array (old YAML format), not String.
      jurisdictions = conf.dig('features', 'regions', 'jurisdictions')
      if jurisdictions.is_a?(String) && !jurisdictions.empty?
        entries                                      = jurisdictions.split(',').map(&:strip).reject(&:empty?)
        conf['features']['regions']['jurisdictions'] = entries.map do |entry|
          identifier, domain = entry.split(':', 2).map(&:strip)
          if identifier.empty? || domain.to_s.empty?
            raise OT::ConfigError, "Invalid JURISDICTIONS format: '#{entry}' (expected ID:domain)"
          end

          {
            'identifier' => identifier,
            'domain' => domain,
            'display_name_i18n_key' => "web.regions.jurisdictions.#{identifier.downcase}.name",
          }
        end
      elsif jurisdictions.is_a?(String) || jurisdictions.nil?
        # Empty string or nil -> empty array
        conf['features']['regions']['jurisdictions'] = []
      end

      # Disable all authentication sub-features when main feature is off for
      # consistency, security, and to prevent unexpected behavior. Ensures clean
      # config state.
      # NOTE: Needs to run after other site.authentication logic
      if conf.dig('site', 'authentication', 'enabled') != true
        conf['site']['authentication'].each_key do |key|
          conf['site']['authentication'][key] = false
        end
      end

      ttl_options = conf.dig('site', 'secret_options', 'ttl_options')
      default_ttl = conf.dig('site', 'secret_options', 'default_ttl')

      # if the ttl_options setting is a string, we want to split it into an
      # array of integers.
      if ttl_options.is_a?(String)
        conf['site']['secret_options']['ttl_options'] = ttl_options.split(/\s+/)
      end
      ttl_options = conf.dig('site', 'secret_options', 'ttl_options')
      if ttl_options.is_a?(Array)
        conf['site']['secret_options']['ttl_options'] = ttl_options.map(&:to_i)
      end

      # Coerce to Integer seconds. YAML loads a bare `604800.0` as Float and ERB
      # returns String when an env var is set; both must become Integer seconds
      # before reaching spawn_pair (#3299). safe_load also permits Date/Time
      # (#3498), so coerce_ttl_seconds rejects a date/time literal here rather
      # than crashing (Date#to_i) or silently minting a ~56yr TTL (Time#to_i).
      unless default_ttl.nil?
        conf['site']['secret_options']['default_ttl'] =
          coerce_ttl_seconds(default_ttl, 'site.secret_options.default_ttl')
      end

      # Same treatment for the anonymous ceiling: ERB hands back a String
      # whenever TTL_MAX_ANONYMOUS (or the legacy PLAN_TTL_ANONYMOUS alias
      # resolved in config.defaults.yaml) is set.
      #
      # Deliberately NOT coerce_ttl_seconds: its String branch is `to_i`, which
      # turns a typo into 0 and loses the fact that it was a typo. A malformed
      # value is left in place so WithEntitlements.configured_anonymous_max_ttl
      # — the single reader, which also owns bounds — rejects it loudly and
      # names it in the log. Nothing else reads this key raw; the bootstrap
      # payload publishes the resolved ceiling, not this value.
      ttl_max_anonymous = conf.dig('site', 'secret_options', 'ttl_max_anonymous')
      unless ttl_max_anonymous.nil? || ttl_max_anonymous.is_a?(Integer)
        parsed = Integer(ttl_max_anonymous.to_s.strip, exception: false)
        unless parsed.nil?
          conf['site']['secret_options']['ttl_max_anonymous'] = parsed
        end
      end

      # Confirmed leak path (#3299): features.incoming.default_ttl is set from
      # `ENV['INCOMING_DEFAULT_TTL'] || 604800`, so a set env var yields a String
      # that flows uncoerced through recipient_resolver -> create_incoming_secret
      # -> spawn_pair. Normalize it the same way as the site default.
      incoming_ttl = conf.dig('features', 'incoming', 'default_ttl')
      unless incoming_ttl.nil?
        conf['features']['incoming']['default_ttl'] =
          coerce_ttl_seconds(incoming_ttl, 'features.incoming.default_ttl')
      end

      # Process passphrase configuration
      passphrase_config = conf.dig('site', 'secret_options', 'passphrase') || {}

      if passphrase_config['minimum_length'].is_a?(String)
        conf['site']['secret_options']['passphrase']['minimum_length'] = passphrase_config['minimum_length'].to_i
      end

      if passphrase_config['maximum_length'].is_a?(String)
        conf['site']['secret_options']['passphrase']['maximum_length'] = passphrase_config['maximum_length'].to_i
      end

      # Process secret content limits. ENV/ERB delivers strings and unquoted
      # YAML scalars like 10000.0 parse as Float; normalize any non-Integer to
      # an Integer so the value the frontend receives satisfies its int()
      # contract and never renders as "10000.0".
      content_config = conf.dig('site', 'secret_options', 'content') || {}
      content_max    = content_config['maximum_length']
      unless content_max.nil? || content_max.is_a?(Integer)
        conf['site']['secret_options']['content']['maximum_length'] = content_max.to_i
      end

      # Process password generation configuration
      password_gen_config = conf.dig('site', 'secret_options', 'password_generation') || {}

      if password_gen_config['default_length'].is_a?(String)
        conf['site']['secret_options']['password_generation']['default_length'] = password_gen_config['default_length'].to_i
      end

      if password_gen_config['maximum_length'].is_a?(String)
        conf['site']['secret_options']['password_generation']['maximum_length'] = password_gen_config['maximum_length'].to_i
      end

      # Handle length_options as string or array
      length_options = password_gen_config['length_options']
      if length_options.is_a?(String)
        conf['site']['secret_options']['password_generation']['length_options'] = length_options.split(/\s+/).map(&:to_i)
      elsif length_options.is_a?(Array)
        conf['site']['secret_options']['password_generation']['length_options'] = length_options.map(&:to_i)
      end

      # Absorb the resolved brand pack's brand.yaml identity scalars (#3774) as a
      # fallback layer BENEATH the operator brand: config and BRAND_* env. Must
      # run before normalize_brand so env stays the top authority and so the
      # logo_url sanitizers below cover manifest-sourced values too.
      apply_brand_manifest(conf)

      # Normalize the brand block from BRAND_* env vars. Done here (in Ruby)
      # rather than via ERB/YAML interpolation so values with YAML-significant
      # characters — notably the leading '#' in primary_color hex — survive.
      # Runs after check_deprecations (so legacy branding config is reported
      # before its values are absorbed) and before deep_freeze (so consumers
      # never resolve fallbacks themselves). normalize_header_layout must
      # follow normalize_brand: it deletes the legacy branding subtree that
      # normalize_brand's fallbacks read.
      normalize_brand(conf)
      normalize_header_layout(conf)

      # Normalize site.legal and resolve the footer "legal" group from it,
      # before deep_freeze so consumers only ever read final values (#4278).
      normalize_legal(conf)

      # Blank a leftover CONTACT_URL=/feedback (the removed feedback page) so
      # the footer Contact link and the email contact link stay hidden
      # instead of pointing at a dead route. Before deep_freeze, like above.
      normalize_contact_url(conf)

      # Ensure array jurisdiction entries have display_name_i18n_key
      # (String format already converted to Array above, before check_deprecations)
      jurisdictions = conf.dig('features', 'regions', 'jurisdictions')
      if jurisdictions.is_a?(Array)
        conf['features']['regions']['jurisdictions'] = jurisdictions.map do |j|
          j                            = j.dup if j.frozen?
          j['display_name_i18n_key'] ||= "web.regions.jurisdictions.#{j['identifier'].to_s.downcase}.name"
          j
        end
      end

      # Apply the defaults to sentry backend and frontend configs
      # and set our local config with the merged values.
      diagnostics                                = loaded['diagnostics'] || {}
      conf['diagnostics']                        = {
        'enabled' => diagnostics_enabled?(diagnostics),
        'sentry' => apply_defaults_to_peers(diagnostics['sentry']),
      }
      conf['diagnostics']['sentry']['backend'] ||= {}

      # Update global diagnostic flag based on config
      backend_dsn  = conf.dig('diagnostics', 'sentry', 'backend', 'dsn')
      frontend_dsn = conf.dig('diagnostics', 'sentry', 'frontend', 'dsn')

      # It's disabled when no DSN is present, regardless of enabled setting
      Onetime.d9s_enabled = !!(conf.dig('diagnostics', 'enabled') && (backend_dsn || frontend_dsn))

      # SECURITY MEASURE #4: Configuration Immutability
      # Freeze the entire configuration recursively to prevent modifications
      # This ensures configuration immutability and protects against
      # accidental or malicious changes after loading
      #
      # Why this matters:
      # - Prevents runtime modification of sensitive values like secrets and API keys
      # - Any attempt to modify frozen config will raise a FrozenError, failing fast
      # - Guarantees configuration integrity throughout application lifecycle
      # - Makes security guarantees stronger by ensuring config values can't be tampered with
      #
      # Skip freezing in test mode to allow config modifications for test isolation.
      # Tests may need to modify config values without triggering FrozenError.
      # See also: boot.rb line 133 which guards the raw_conf freeze.
      conf = wrap(conf)
      deep_freeze(conf) unless OT.testing?
      conf
    end

    # Whether diagnostics (Sentry, backend and frontend) are on for this boot.
    #
    # Outside the test environment this is the configured value and nothing
    # else. Under RACK_ENV=test the configured value is not enough: a
    # developer's shell exports DIAGNOSTICS_ENABLED=true and a real SENTRY_DSN
    # for their dev server, a locally booted test server inherits both, and
    # its errors (deliberate ones, mostly) were reported to the production
    # Sentry project. There, diagnostics also need DIAGNOSTICS_ENABLED_IN_TEST
    # =true, which no ordinary shell sets. The hermetic lanes never reach this:
    # they clear the environment and their config has no DSN.
    #
    # This is the single switch. The SetupDiagnostics initializer reads
    # `diagnostics.enabled`, and Onetime.d9s_enabled, which gates every capture
    # call and the frontend SDK, is computed from it below.
    def diagnostics_enabled?(diagnostics)
      return false unless diagnostics.is_a?(Hash) && diagnostics['enabled']

      diagnostics_permitted_in_env?
    end

    # The environment half of diagnostics_enabled?: false only under
    # RACK_ENV=test without DIAGNOSTICS_ENABLED_IN_TEST=true. Reads ENV alone,
    # so pre-boot callers (bin/ots diagnostics sentry doctor) apply the same
    # rule instead of restating it.
    def diagnostics_permitted_in_env?
      return true unless OT.testing?

      ENV['DIAGNOSTICS_ENABLED_IN_TEST'] == 'true'
    end

    # Sentinel values for brand.og_image_url meaning "emit no social card at
    # all" (#4150). A dedicated sentinel is needed because blank already means
    # "unset" — see normalize_brand for why deleting the pack file is not on its
    # own a sufficient opt-out. Compared case-insensitively after stripping.
    OG_IMAGE_NONE = %w[none off false].freeze

    # Maps each brand config key to its backing env var. String fields are
    # trimmed (empty -> nil); button_text_light is coerced to a real boolean.
    BRAND_ENV = {
      'primary_color' => 'BRAND_PRIMARY_COLOR',
      'product_name' => 'BRAND_PRODUCT_NAME',
      'product_domain' => 'BRAND_PRODUCT_DOMAIN',
      'support_email' => 'BRAND_SUPPORT_EMAIL',
      'signature_name' => 'BRAND_SIGNATURE_NAME',
      'corner_style' => 'BRAND_CORNER_STYLE',
      'font_family' => 'BRAND_FONT_FAMILY',
      'logo_url' => 'BRAND_LOGO_URL',
      'logo_dark_url' => 'BRAND_LOGO_DARK_URL',
      'logo_alt' => 'BRAND_LOGO_ALT',
      'favicon_url' => 'BRAND_FAVICON_URL',
      'apple_touch_icon_url' => 'BRAND_APPLE_TOUCH_ICON_URL',
      'og_image_url' => 'BRAND_OG_IMAGE_URL',
      'totp_issuer' => 'BRAND_TOTP_ISSUER',
    }.freeze

    # Keys a pack's brand.yaml manifest is allowed to set (#3774). Deliberately
    # identical to BRAND_ENV — the manifest is a lower-precedence source for the
    # SAME identity scalars, never a way to reach other config (site.host, SMTP,
    # …). button_text_light is intentionally excluded: it stays an env/YAML-only
    # toggle. A drift spec asserts this set == BRAND_ENV keys == the keys the
    # default pack's brand.yaml documents.
    BRAND_MANIFEST_KEYS = BRAND_ENV.keys.freeze

    # The manifest filename inside a resolved brand pack. Shared so the boot-time
    # absorber (apply_brand_manifest) and the diagnostic's live re-read
    # (Onetime.brand_pack_diagnostics) can never drift apart on the name. #3822
    BRAND_MANIFEST_FILENAME = 'brand.yaml'

    # Maps brand identity keys to their deprecated sources (#3612): the legacy
    # unprefixed env var and the legacy site.interface.ui.header.branding YAML
    # path. Consulted by normalize_brand only when the brand: authority (BRAND_*
    # env or brand: YAML) leaves the key nil, so working installs keep working
    # while check_deprecations names the one-line fix.
    LEGACY_BRAND_FALLBACKS = {
      'product_name' => {
        env: 'SITE_NAME',
        path: %w[site interface ui header branding site_name],
      },
      'logo_url' => {
        env: 'LOGO_URL',
        path: %w[site interface ui header branding logo url],
      },
      'logo_alt' => {
        env: 'LOGO_ALT',
        path: %w[site interface ui header branding logo alt],
      },
    }.freeze

    # Masthead layout knobs that moved from the legacy branding nesting to
    # site.interface.ui.header.logo (#3612). New-path key => legacy key under
    # header.branding.logo. Booleans are honored as-is; href replaces link_to.
    LEGACY_HEADER_LOGO_KEYS = {
      'href' => 'link_to',
      'show_name' => 'show_name',
      'prominent' => 'prominent',
    }.freeze

    # Absorb identity scalars from the resolved brand pack's brand.yaml (#3774).
    # A pack is the single unit of branding: it carries both static assets and
    # (optionally) the identity values that go with them, so `BRAND_PACK=acme`
    # can ship colours + product name + icons as one unit instead of a pack plus
    # a wall of BRAND_* vars that nothing keeps in agreement.
    #
    # Precedence: built-in defaults < pack brand.yaml < operator `brand:` config
    # < BRAND_* env. This method fills only keys the operator's brand: config
    # left nil, and runs before normalize_brand (which layers env on top), so the
    # manifest is strictly a fallback. Env therefore stays the top authority and
    # per-region overrides keep working.
    #
    # Safety: keys are whitelisted to BRAND_MANIFEST_KEYS and the file is read
    # with YAML.safe_load, so a pack cannot set site.host, SMTP creds, or any
    # non-brand config. The default pack (public/branding/default) ships a
    # value-free, all-commented brand.yaml, so an unconfigured install adds NO
    # brand values here — brand.* stays nil and the frontend neutral defaults
    # remain the single authority for neutral rendering (#3049).
    #
    # @param conf [Hash] the merged configuration (mutated in place)
    # @return [void]
    def apply_brand_manifest(conf)
      # Provenance capture (#3822): record which manifest keys the operator ALREADY
      # set in their brand: config (non-nil BEFORE we fill any gap). This is the
      # exact set apply_brand_manifest will NOT touch (see the nil-gate below), and
      # the diagnostic's mount-race detector reads it back from the frozen boot
      # snapshot to exclude legitimate operator overrides from a false race signal.
      # Stored as a sibling of conf['brand'] (never inside it — that hash is
      # whitelisted/serialized as brand identity). Captured before every early
      # return so the provenance record always exists.
      brand_at_entry         = conf['brand'] || {}
      operator_keys          = BRAND_MANIFEST_KEYS.reject { |key| brand_at_entry[key].nil? }
      # absorbed_keys is filled below with the keys actually taken FROM the pack
      # manifest (positive pack provenance). The diagnostic's mount-race detector
      # (#3822) unions it with the keys on disk NOW so a key that was in brand.yaml
      # at boot but has since been REMOVED — lingering in the frozen conf, absent
      # from a live disk re-read — is still caught (#8). Same array object as the
      # hash value, so the `absorbed_keys << key` appends below are visible through
      # conf['brand_manifest']; it is frozen read-only with the rest of conf at
      # deep_freeze. Initialized before every early return so the record always exists.
      absorbed_keys          = []
      conf['brand_manifest'] = { 'operator_keys' => operator_keys, 'absorbed_keys' => absorbed_keys }

      dir = Onetime.resolve_brand_pack_dir(
        brand_assets_dir: conf.dig('site', 'brand_assets_dir'),
        brand_pack: conf.dig('site', 'brand_pack'),
      )
      return if dir.nil?

      path = File.join(dir, BRAND_MANIFEST_FILENAME)
      return unless File.exist?(path)

      manifest = YAML.safe_load_file(path) || {}
      unless manifest.is_a?(Hash)
        OT.le "[apply_brand_manifest] #{path} is not a YAML mapping; ignoring" if defined?(OT)
        return
      end

      brand = (conf['brand'] ||= {})
      BRAND_MANIFEST_KEYS.each do |key|
        # Below the operator brand: config — only fill a gap it left nil.
        next unless brand[key].nil?

        # Identity scalars are strings (colours, names, URLs). A bare YAML value
        # parses to its native type — `product_name: 42` -> Integer,
        # `primary_color: true` -> boolean — and normalize_brand only sanitizes
        # strings, so a non-string would sail through to the frozen config,
        # emails, and the bootstrap payload. Accept strings only. #3774
        value = manifest[key]
        next unless value.is_a?(String)

        value = value.strip
        next if value.empty?

        brand[key]      = value
        absorbed_keys << key
      end
    rescue StandardError => ex
      # A malformed pack manifest must never abort boot — it is an optional,
      # lower-precedence source. Report and fall through to the other layers.
      OT.le "[apply_brand_manifest] failed to load brand manifest: #{ex.class}: #{ex.message}" if defined?(OT)
    end

    # Normalize the brand block, reading BRAND_* env vars directly so values
    # containing YAML-significant characters (e.g. the '#' of a hex color)
    # are not mangled by the ERB/YAML layer. An env var that is set always
    # wins; when unset, the value already present from YAML is left intact so
    # operators can still set brand keys directly in their config file.
    #
    # Identity keys with a legacy source (LEGACY_BRAND_FALLBACKS) fall back to
    # the deprecated env var / header.branding path when the brand: authority
    # leaves them nil. Sentinel component values (e.g. the legacy LOGO_URL
    # default 'DefaultLogo.vue') are never adopted — they are frontend-only
    # markers, not asset URLs, and would break consumers like email templates.
    #
    # All resolution happens here, before the config is deep-frozen, so
    # consumers only ever read final values (never re-derive fallbacks).
    #
    # @param conf [Hash] the merged configuration (mutated in place)
    # @return [void]
    def normalize_brand(conf)
      brand = (conf['brand'] ||= {})

      BRAND_ENV.each do |key, env|
        raw = ENV.fetch(env, nil)
        if raw.nil?
          # Env not set: keep any YAML-supplied value, normalizing blanks to nil.
          existing   = brand[key]
          brand[key] = nil if existing.is_a?(String) && existing.strip.empty?
        else
          value      = raw.strip
          brand[key] = value.empty? ? nil : value
        end
      end

      # The logo asset must be an image URL: a Vue component reference (the
      # frontend's neutral-sentinel convention) is meaningless to emails,
      # favicon handling, and per-domain defaults, so it never enters the
      # brand block — from any source, including an operator-set
      # BRAND_LOGO_URL (hazard 1 of #3612).
      %w[logo_url logo_dark_url].each do |logo_key|
        brand[logo_key] = nil if brand[logo_key].is_a?(String) && brand[logo_key].end_with?('.vue')
      end

      LEGACY_BRAND_FALLBACKS.each do |key, legacy|
        next unless brand[key].nil?

        candidate  = legacy_brand_value(ENV.fetch(legacy[:env], nil)) ||
                     legacy_brand_value(dig_path(conf, legacy[:path]))
        brand[key] = candidate if candidate
      end

      # A bare-relative logo path (e.g. 'img/logo.svg') resolves against the
      # browser's current-route directory, so it loads on '/' but 404s on a
      # nested route like '/receipt/:id' (the img then renders its alt text
      # instead). Root-relativize it here so the one install logo resolves
      # identically on every surface. Absolute URLs (scheme: or protocol-
      # relative //) and already-root-relative paths pass through untouched.
      %w[logo_url logo_dark_url].each do |logo_key|
        logo_path = brand[logo_key]
        next unless logo_path.is_a?(String) && !logo_path.empty? &&
                    !logo_path.start_with?('/') &&
                    !logo_path.match?(/\A[a-z][a-z0-9+.-]*:/i)

        brand[logo_key] = "/#{logo_path}"
      end

      # brand.logo_url is now the one install logo for every surface, but the
      # surfaces differ: the web UI resolves a relative path fine, while mail
      # rendering requires an absolute URL and silently degrades to a
      # text-only header otherwise. Tell the operator at boot rather than
      # letting them discover it in a delivered email. Deliberately always
      # logged: this is an operational notice about mail rendering, not a
      # deprecation, so compatibility.deprecated_config_mode does not apply.
      # rubocop:disable Style/CombinableLoops -- the loop above skips
      # already-root-relative paths; this one must still inspect them.
      %w[logo_url logo_dark_url].each do |logo_key|
        logo_url = brand[logo_key]
        next unless logo_url && !logo_url.match?(%r{\Ahttps?://}i)

        OT.le "CONFIG NOTICE: brand.#{logo_key} '#{logo_url}' is not an absolute http(s) URL; " \
              'it will render in the web UI but is omitted from outbound emails.'
      end
      # rubocop:enable Style/CombinableLoops

      # og:image resolves from the ASSET, not a hardcoded path (#4150). When the
      # resolved pack (or the default pack it falls through to) carries
      # social-preview.png, that file is the card; when nothing carries it, the
      # key stays nil and the head emits no image meta tags AT ALL — never an
      # empty tag, never one pointing at a 404. Serving and linking therefore key
      # off the same file: StaticFiles existence-filters the URL and this resolves
      # the tag, so a pack cannot advertise a card at a URL that serves nothing.
      #
      # Root-relative on purpose — the view absolutizes it against baseuri, since
      # og:image must be absolute for social scrapers.
      #
      # OG_IMAGE_NONE is the explicit "no card at all" opt-out, and it is the one
      # an install like onetimesecret.com needs. Deleting social-preview.png from
      # your own pack is NOT sufficient by itself: a partial pack falls through to
      # the default pack for the files it omits (that fall-through is the whole
      # contract for every other asset), and the tracked default pack carries a
      # card. Blank cannot serve as the opt-out either — the loop above collapses
      # blanks to nil, which is indistinguishable from unset. So: set
      # BRAND_OG_IMAGE_URL=none (or og_image_url: "none").
      #
      # Custom domains never inherit the install's card regardless of any of this
      # — see initialize_view_vars. This switch is only the install-wide posture.
      if OG_IMAGE_NONE.include?(brand['og_image_url'].to_s.strip.downcase)
        brand['og_image_url'] = nil
      elsif brand['og_image_url'].nil? && brand_pack_carries?(conf, 'social-preview.png')
        brand['og_image_url'] = '/social-preview.png'
      end

      # button_text_light: light text on brand-colored buttons. Default-on;
      # only an explicit 'false' (env or YAML) disables it. nil when unset.
      raw                        = ENV.fetch('BRAND_BUTTON_TEXT_LIGHT', nil)
      brand['button_text_light'] = if raw.nil?
        case brand['button_text_light']
        when nil then nil
        when true, false then brand['button_text_light']
        else brand['button_text_light'].to_s != 'false'
        end
      elsif raw.strip.empty?
        nil
      else
        raw.strip != 'false'
      end
    end

    # Whether a brand-pack asset file is actually on disk, resolved the SAME way
    # StaticFiles serves it (#4150): the selected pack first, then the default
    # pack it falls through to. Pure with respect to OT.conf — it reads the pack
    # selection out of the conf hash being normalized, so it works at boot before
    # OT.conf is installed (Onetime.brand_overlay_dir would not).
    #
    # Resolution happens ONCE at boot, matching the middleware, which also
    # resolves overlay existence at boot: adding or removing a pack asset needs a
    # restart either way, and the two must not disagree about which URLs serve.
    #
    # @param conf [Hash] the merged configuration
    # @param name [String] pack-relative file name, e.g. 'social-preview.png'
    # @return [Boolean]
    def brand_pack_carries?(conf, name)
      selected = Onetime.resolve_brand_pack_dir(
        brand_assets_dir: conf.dig('site', 'brand_assets_dir'),
        brand_pack: conf.dig('site', 'brand_pack'),
      )
      default  = Onetime.brand_pack_dir(Onetime::DEFAULT_BRAND_PACK)

      [selected, default].compact.uniq.any? { |dir| File.exist?(File.join(dir, name)) }
    rescue StandardError => ex
      # Same posture as apply_brand_manifest: an unreadable pack must never abort
      # boot. Absent means the tag is simply not emitted.
      OT.le "[brand_pack_carries?] #{name}: #{ex.class}: #{ex.message}" if defined?(OT)
      false
    end

    # Digs a key path out of a config hash, tolerating malformed intermediate
    # nodes: a legacy subtree where e.g. header.branding.logo is a scalar
    # would make Hash#dig raise TypeError (or NoMethodError, depending on the
    # node) and abort boot — for an optional fallback source, unreadable
    # simply means absent.
    #
    # @param conf [Hash] configuration hash
    # @param path [Array<String>] key path
    # @return [Object, nil]
    def dig_path(conf, path)
      conf.dig(*path)
    rescue TypeError, NoMethodError
      nil
    end

    # Normalizes a candidate value from a legacy branding source: trims,
    # rejects blanks and non-strings, and rejects Vue component sentinels
    # ('*.vue') so 'DefaultLogo.vue' never enters brand.logo_url (#3612).
    #
    # @param value [Object] raw legacy env var or YAML value
    # @return [String, nil] usable value or nil
    def legacy_brand_value(value)
      return nil unless value.is_a?(String)

      value = value.strip
      return nil if value.empty? || value.end_with?('.vue')

      value
    end

    # Migrates masthead layout knobs from the deprecated header.branding.logo
    # nesting to site.interface.ui.header.logo (#3612), then removes the
    # branding subtree so it never reaches the frontend bootstrap payload.
    # Legacy values only fill knobs the new path leaves nil (env vars LOGO_LINK
    # / LOGO_SHOW_NAME / LOGO_PROMINENT feed the new path via ERB already).
    # Identity fields under branding (logo.url/.alt, site_name) are harvested
    # by normalize_brand, which must run first.
    #
    # @param conf [Hash] the merged configuration (mutated in place)
    # @return [void]
    def normalize_header_layout(conf)
      header = conf.dig('site', 'interface', 'ui', 'header')
      return unless header.is_a?(Hash)

      branding    = header.delete('branding')
      legacy_logo = branding.is_a?(Hash) ? branding['logo'] : nil
      return unless legacy_logo.is_a?(Hash)

      # Coerce a malformed scalar (e.g. `logo: "oops"`) to an empty hash —
      # this path exists to tolerate legacy/hand-edited configs, so it must
      # not abort boot on one.
      logo = header['logo']
      logo = header['logo'] = {} unless logo.is_a?(Hash)
      LEGACY_HEADER_LOGO_KEYS.each do |new_key, legacy_key|
        next if legacy_logo[legacy_key].nil? || !logo[new_key].nil?

        logo[new_key] = legacy_logo[legacy_key]
      end
    end

    # The URL keys of the site.legal block (#4278). Each defaults to unset;
    # blank and whitespace-only values collapse to nil so consumers can rely
    # on nil meaning "not configured" (render nothing, never a dead link).
    LEGAL_URL_KEYS = %w[terms_url privacy_url dpa_url cookie_url aup_url security_url].freeze

    # Maps a legal footer-group link (by its i18n key) to the site.legal key
    # that backs it. The footer "legal" group is a projection of site.legal:
    # the entries in config.defaults.yaml carry no URL of their own, and
    # normalize_legal resolves them here so the group can never disagree with
    # the first-class config.
    LEGAL_FOOTER_LINKS = {
      'web.layout.terms_of_service' => 'terms_url',
      'web.layout.privacy_policy' => 'privacy_url',
      'web.footer.dpa' => 'dpa_url',
      'web.footer.cookie_policy' => 'cookie_url',
      'web.footer.acceptable_use' => 'aup_url',
      'web.footer.security' => 'security_url',
    }.freeze

    # Normalize the site.legal block and resolve the footer "legal" group
    # from it (#4278). site.legal is the single authority for legal/policy
    # URLs: the signup consent links and the branded reveal footer read it
    # from the bootstrap payload, and the footer group resolves from it here
    # rather than reading the same env vars a second time.
    #
    # Within the "legal" footer group, a link that already has a URL keeps it
    # (operator config wins); a link without one adopts the site.legal value
    # for its i18n key; links still without a URL are dropped so an
    # unconfigured policy is absent from the payload rather than rendered as
    # a dead placeholder.
    #
    # @param conf [Hash] the merged configuration (mutated in place)
    # @return [void]
    def normalize_legal(conf)
      site  = (conf['site'] ||= {})
      legal = (site['legal'] ||= {})

      LEGAL_URL_KEYS.each do |key|
        value      = legal[key]
        legal[key] = value.is_a?(String) && !value.strip.empty? ? value.strip : nil
      end

      groups = site.dig('interface', 'ui', 'footer_links', 'groups')
      return unless groups.is_a?(Array)

      groups.each do |group|
        next unless group.is_a?(Hash) && group['name'] == 'legal'

        links = group['links']
        next unless links.is_a?(Array)

        links.each do |link|
          next unless link.is_a?(Hash)
          next if link['url'].is_a?(String) && !link['url'].strip.empty?

          legal_key   = LEGAL_FOOTER_LINKS[link['i18n_key']]
          link['url'] = legal[legal_key] if legal_key
        end

        # Rebuild rather than reject! so a frozen links array can't blow up a
        # caller that normalizes an already-frozen config.
        group['links'] = links.reject { |link| !link.is_a?(Hash) || link['url'].to_s.strip.empty? }
      end
    end

    # i18n key of the footer "support" group's Contact link, whose URL comes
    # from CONTACT_URL in config.defaults.yaml.
    CONTACT_FOOTER_I18N_KEY = 'web.footer.contact'

    # The pre-removal default of CONTACT_URL: the /feedback page, which no
    # longer exists. Matches '/feedback', '/feedback/', and either with a
    # query string, so a copied-over .env.reference value is caught.
    LEGACY_FEEDBACK_CONTACT_URL = %r{\A/feedback/?(?:\?.*)?\z}

    # Treat a contact URL that still points at the removed /feedback page as
    # unset. Installs that copied the old .env.reference carry
    # CONTACT_URL=/feedback, which now renders as a dead footer Contact link
    # (and a dead email contact link). The URL is blanked, so the footer
    # hides the link, and a CONFIG DEPRECATION warning names the fix. It
    # never raises: the old value simply has no effect.
    #
    # @param conf [Hash] the merged configuration (mutated in place)
    # @return [void]
    def normalize_contact_url(conf)
      each_contact_link(conf) do |link|
        url = link['url']
        next unless url.is_a?(String) && url.strip.match?(LEGACY_FEEDBACK_CONTACT_URL)

        link['url'] = ''
        OT.le 'CONFIG DEPRECATION: CONTACT_URL (footer Contact link url) is ' \
              "#{url.strip.inspect}, the removed feedback page; it is treated as unset " \
              'and the Contact link is hidden. Set CONTACT_URL to your own contact or ' \
              'support page, or remove it from your environment.'
      end
    end

    # The configured site contact URL: the footer Contact link's url
    # (CONTACT_URL), stripped, or nil when it is unset or blank. Reads the
    # normalized config, so a leftover /feedback value is already nil.
    #
    # @param conf [Hash, nil] the configuration
    # @return [String, nil]
    def contact_url(conf)
      each_contact_link(conf) do |link|
        url = link['url']
        next unless url.is_a?(String)

        url = url.strip
        return url unless url.empty? || url.match?(LEGACY_FEEDBACK_CONTACT_URL)
      end
      nil
    end

    # The running install's contact URL, read through OT.conf.get so the
    # access guard holds. Nil before config is loaded or when unset.
    #
    # @return [String, nil]
    def site_contact_url
      return nil unless defined?(OT) && OT.respond_to?(:conf)

      groups = OT.conf.get('site.interface.ui.footer_links.groups', nil)
      contact_url({ 'site' => { 'interface' => { 'ui' => { 'footer_links' => { 'groups' => groups } } } } })
    rescue StandardError
      nil
    end

    # Yields each footer link whose i18n_key is the Contact link. Tolerates
    # a missing or malformed footer_links subtree.
    #
    # @param conf [Hash, nil]
    # @yieldparam link [Hash]
    # @return [void]
    def each_contact_link(conf)
      return unless conf.is_a?(Hash)

      groups = conf.dig('site', 'interface', 'ui', 'footer_links', 'groups')
      return unless groups.is_a?(Array)

      groups.each do |group|
        next unless group.is_a?(Hash) && group['links'].is_a?(Array)

        group['links'].each do |link|
          yield link if link.is_a?(Hash) && link['i18n_key'] == CONTACT_FOOTER_I18N_KEY
        end
      end
    end
    private :each_contact_link

    def raise_concerns(conf)
      # SAFETY MEASURE: Critical Secret Validation
      # Handle potential nil global secret
      # The global secret is critical for encrypting/decrypting secrets
      # Running without a global secret is only permitted in exceptional cases
      # Enforce development-mode constraint: allow_nil_global_secret is
      # only effective when development.enabled is true. Normalize it here
      # before the config is frozen so runtime code can read it directly.
      if conf.dig('development', 'allow_nil_global_secret') && !conf.dig('development', 'enabled')
        OT.le 'CONFIG WARNING: development.allow_nil_global_secret=true ignored because development.enabled is false'
        conf['development']['allow_nil_global_secret'] = false
      end

      # ADR-025: development frontend mode (RACK_ENV=development) makes the app
      # proxy /dist/* to a Vite dev server. That is a source-editing workflow and
      # needs the frontend build toolchain, which only a source checkout has. A
      # deployment artifact — notably the production container image, whose
      # Dockerfile prunes node_modules — has no toolchain and cannot host or reach
      # a Vite server, so the proxy surfaces as a per-request 500. Refuse to boot
      # loudly instead of serving a container that silently 500s every asset.
      if conf.dig('development', 'enabled') && !frontend_dev_workflow_available?
        raise OT::ConfigError, <<~MSG.chomp
          development.enabled is true (RACK_ENV=#{ENV['RACK_ENV'].inspect}) but this build has no Vite frontend toolchain — it is a deployment artifact (e.g. the production container image) that serves pre-built assets and cannot host or proxy a Vite dev server (ADR-025).
            Fix one of:
              - Containers: serve the assets baked at build time — unset RACK_ENV or set RACK_ENV=production.
              - Frontend dev: run on the host where the toolchain lives (bin/dev), not the shipped image.
            Deliberately proxying to an external Vite? Set ONETIME_ALLOW_DEV_FRONTEND=true to bypass this guard.
        MSG
      end

      allow_nil     = conf.dig('development', 'allow_nil_global_secret') || false
      global_secret = conf.dig('site', 'secret') || nil
      global_secret = nil if global_secret.to_s.strip == 'CHANGEME'

      if global_secret.nil?
        unless allow_nil
          # Fast fail when global secret is nil and not explicitly allowed
          # This is a critical security check that prevents running without encryption
          raise OT::ConfigError, 'Global secret cannot be nil - set SECRET env var or site.secret in config'
        end

        # SAFETY MEASURE: Security Warnings for Dangerous Configurations
        # Security warning when proceeding with nil global secret
        # These warnings are prominently displayed to ensure administrators
        # understand the security implications of their configuration
        OT.li '!' * 50
        OT.li 'SECURITY WARNING: Running with nil global secret!'
        OT.li 'This configuration presents serious security risks:'
        OT.li '- Secret encryption will be compromised'
        OT.li '- Data cannot be properly protected'
        OT.li '- Only use during recovery or transition periods'
        OT.li 'Set valid SECRET env var or site.secret in config ASAP'
        OT.li '!' * 50
      end

      unless conf['mail'].key?('truemail')
        raise OT::ConfigError, 'No TrueMail config found'
      end

      # Fires regardless of features.domains.enabled: the operator explicitly
      # wrote LINK_DOMAINS, so a blank value is a typo worth failing loud on,
      # and this is the only placement that runs before any feature gating.
      validate_link_domains!(conf.dig('features', 'domains', 'link_domains'))

      # Only with the domains feature on: that is the only case in which
      # DomainStrategy parses the anchors at all (ADR-054).
      validate_domain_anchors!(
        enabled: conf.dig('features', 'domains', 'enabled'),
        default_host: conf.dig('features', 'domains', 'default'),
        site_host: conf.dig('site', 'host'),
      )

      # Fire regardless of whether the admin surfaces are otherwise reachable:
      # an allowlist that names unusable entries is a typo the operator has to
      # hear about at boot rather than on the first admin request. Both WARN;
      # neither stops the boot — see the methods.
      check_admin_allowed_hosts(conf.dig('site', 'admin', 'allowed_hosts'))
      check_admin_allowed_cidrs(conf.dig('site', 'admin', 'allowed_cidrs'))
    end

    # Rejects a LINK_DOMAINS that was set but yields no usable host.
    #
    # Takes the raw config value rather than reading OT.conf so it can be
    # driven directly by a spec without a booted config.
    #
    #   nil                -> return (unset; the link picker offers the
    #                         canonical domain, the pre-#4063 behavior)
    #   ['a.com']          -> return
    #   ['a.com', 'oops']  -> return (partial failure; DomainStrategy drops
    #                         'oops' and logs it — the pool still has a host)
    #   []                 -> raise (LINK_DOMAINS="")
    #   ['']               -> raise (LINK_DOMAINS="  ")
    #   ['links.internal'] -> raise (nothing parses: no usable pool)
    #
    # Both raising cases are the same defect wearing different clothes — the
    # operator asked for a pool and there is none — and both must fail at boot
    # rather than resolve to something. There is no safe fallback: offering
    # the canonical domain contradicts the request (that internal platform
    # host is exactly what LINK_DOMAINS exists to hide from the picker), and
    # offering nothing leaves the picker empty. Failing loud, naming the
    # entries, is the only honest option.
    #
    # NOTE: this is deliberately the OPPOSITE polarity from #4062's
    # site.admin.allowed_hosts, where an empty list means canonical-only.
    # An empty admin-host allowlist failing closed to canonical is safe. An
    # empty link pool silently becoming the canonical domain hides the
    # operator's typo and produces exactly the outcome LINK_DOMAINS exists to
    # prevent: the internal platform host offered in the customer-facing
    # picker. Do not "fix" one of these to match the other.
    #
    # Parseability is judged exactly as Middleware::DomainStrategy judges it
    # (DomainParser.extract_hostname, then PublicSuffix with default_rule:
    # nil), so a host that boots here is a host the middleware will serve. Keep
    # the two in step.
    #
    # @param raw [Array<String>, nil] features.domains.link_domains as loaded
    # @raise [Onetime::ConfigError] when set but blank, or set with no
    #   parseable host
    # @return [void]
    def validate_link_domains!(raw)
      return if raw.nil?

      listed = Array(raw).map { |host| host.to_s.strip }.reject(&:empty?)
      if listed.empty?
        raise OT::ConfigError,
          'LINK_DOMAINS (features.domains.link_domains) is set but names no host. ' \
          'It lists the domains offered in the link picker and cannot be blank. ' \
          'List at least one host (LINK_DOMAINS=links.example.com), or unset ' \
          'LINK_DOMAINS entirely to offer the canonical domain.'
      end

      return if listed.any? { |host| parseable_link_domain?(host) }

      raise OT::ConfigError,
        "LINK_DOMAINS (features.domains.link_domains) #{listed.inspect} names no parseable " \
        'domain, so the link picker would have nothing to offer. Check for typos and ' \
        'private/internal hostnames (a host must have a public suffix, e.g. ' \
        'links.example.com). Unset LINK_DOMAINS entirely to offer the canonical domain.'
    end

    # Rejects a domains-enabled config whose anchor hosts (site.host and
    # features.domains.default) DomainStrategy cannot use.
    #
    # Takes the raw config values rather than reading OT.conf so it can be
    # driven directly by a spec without a booted config.
    #
    #   enabled: false                      -> return (DomainStrategy never
    #                                          parses the anchors)
    #   default: nil, site: 'localhost:3000' -> return (special-use name)
    #   default: 'example.com', site: '127.0.0.1:3000' -> return
    #   default: 'go.acme.cmo'              -> raise (unknown TLD)
    #   default: nil, site: nil             -> raise (no primary host)
    #
    # Without this check a typo in the primary host left the domains feature
    # on at runtime while DomainStrategy had no canonical set, so every
    # request classified :invalid and the sign-in and sign-up gates closed.
    # A typo in the secondary anchor dropped it from the canonical set, with
    # the same result on that host. Neither has a safe fallback: treating
    # every host as canonical would serve custom domains as the operator's
    # own site. Failing loud, naming the setting, is the honest option, as
    # for validate_link_domains!.
    #
    # Parseability is judged by DomainStrategy::Parser.parse_configured
    # itself (a PSL name, a special-use name or an IP literal), so a host
    # that boots here is a host the middleware will match (ADR-054).
    #
    # @param enabled [Boolean, String, nil] features.domains.enabled as loaded
    # @param default_host [String, nil] features.domains.default as loaded
    # @param site_host [String, nil] site.host as loaded
    # @raise [Onetime::ConfigError] when the feature is on and an anchor is
    #   missing or unparseable
    # @return [void]
    def validate_domain_anchors!(enabled:, default_host:, site_host:)
      return unless enabled.to_s == 'true'

      anchors = Onetime::Utils::CanonicalHosts.anchor_hosts(default_host: default_host, site_host: site_host)
      if anchors.empty?
        raise OT::ConfigError,
          'DOMAINS_ENABLED is true but neither DEFAULT_DOMAIN (features.domains.default) nor ' \
          'HOST (site.host) names a host, so there is no primary domain. Set one of them, ' \
          'or set DOMAINS_ENABLED=false.'
      end

      settings = {
        'DEFAULT_DOMAIN (features.domains.default)' => default_host,
        'HOST (site.host)' => site_host,
      }
      rejected = settings.select do |_label, host|
        listed = host.to_s.strip
        !listed.empty? && !usable_domain_anchor?(listed)
      end
      return if rejected.empty?

      described = rejected.map { |label, host| "#{label} #{host.to_s.strip.inspect}" }.join(' and ')
      raise OT::ConfigError,
        "DOMAINS_ENABLED is true but #{described} is not a usable host, so requests to it " \
        'would be refused. A host must be a public domain (example.com), localhost, an IP ' \
        'address, or a name under .localhost, .test, .example, .local, .home.arpa or ' \
        '.internal. Check for typos, or set DOMAINS_ENABLED=false.'
    end

    # WARNs about a site.admin.allowed_hosts (ADMIN_ALLOWED_HOSTS, #4062) that
    # was set but names nothing the host gate could ever match.
    #
    # Takes the raw config value rather than reading OT.conf so it can be
    # driven directly by a spec without a booted config.
    #
    #   nil                -> silent (unset; the gate falls back to the
    #                         canonical anchors, and goes inert on a
    #                         localhost/bare-IP install)
    #   [] / ['', '  ']    -> WARN (set but blank, #4127: ADMIN_ALLOWED_HOSTS=""
    #                         or whitespace/commas only. The RUNTIME outcome is
    #                         identical to unset — the same anchor fallback —
    #                         but the operator WROTE an allowlist, and on a
    #                         localhost/bare-IP install that written config
    #                         quietly yields no host gate at all. Say so at
    #                         boot. The nil/[] distinction is produced by the
    #                         config template (unset renders nil) and preserved
    #                         by DEFAULTS carrying no allowed_hosts key.)
    #   ['*']              -> silent (the documented escape hatch: host gate
    #                         off, the middleware WARNs about it)
    #   ['admin.ex.com']   -> silent (enforceable)
    #   ['*', 'admin.ex']  -> silent (the `*` turns the gate off; the sibling
    #                         is ignored and the middleware names it)
    #   ['127.0.0.1']      -> WARN (and the middleware denies both surfaces)
    #   ['*.example.com']  -> WARN (ditto)
    #
    # WHY THIS WARNS AND validate_link_domains! RAISES — the asymmetry is
    # deliberate, do not "harmonize" it:
    #
    #   LINK_DOMAINS has NO fail-closed runtime backstop. An empty or
    #     unparseable pool silently becomes the canonical domain, i.e. the
    #     picker offers the internal platform host LINK_DOMAINS exists to
    #     hide. Nothing downstream can recover the operator's intent, so boot
    #     has to stop.
    #   ADMIN_ALLOWED_HOSTS HAS one. AdminNetworkIsolation#configured_host_gate
    #     returns [[], true] for exactly this config — an ACTIVE gate with an
    #     EMPTY allowlist, 404ing both admin surfaces — so the over-exposure
    #     this check exists to prevent cannot happen whether or not the process
    #     stops. Raising here would abort the PUBLIC site, the API and the
    #     health endpoints over an admin-console-only typo (an
    #     ADMIN_ALLOWED_HOSTS=10.0.0.0/8 mixup with the adjacent
    #     ADMIN_ALLOWED_CIDRS key takes the whole deployment down). The blast
    #     radius strictly exceeds the harm prevented.
    #
    # The diagnostic still fires at BOOT rather than only on the first admin
    # request, which is the whole reason this check exists separately from the
    # middleware: an operator who mistyped the allowlist learns it from the
    # startup log, not from a 404 three days later.
    #
    # @param raw [Array<String>, nil] site.admin.allowed_hosts as loaded
    # @return [void]
    def check_admin_allowed_hosts(raw)
      return if raw.nil?

      classified = Onetime::Utils::AdminHostAllowlist.classify(raw)

      # Set but blank (#4127). Not unenforceable? — nothing was written that
      # could fail to enforce — and not unset either: the operator explicitly
      # configured an allowlist and it names nothing, so their written config
      # produced no host gate of its own. The runtime needs no change (the
      # anchor fallback is the restrictive default, and the middleware WARNs
      # at runtime if it goes inert), but only boot can tell the operator
      # their blank value did not do what writing a value implies.
      if classified.empty?
        OT.lw 'ADMIN_ALLOWED_HOSTS (site.admin.allowed_hosts) is set but names nothing, so the admin ' \
              'host gate falls back to the canonical anchors (features.domains.default / site.host and ' \
              'their www. variants) exactly as if it were unset — and on a localhost or bare-IP install ' \
              'that fallback self-disables the host gate entirely. Set it to a routable hostname the ' \
              'deployment answers on (ADMIN_ALLOWED_HOSTS=admin.example.com), unset it entirely to take ' \
              'the canonical-anchor fallback on purpose, or set it to * to disable the host gate deliberately.'
        return
      end

      return unless classified.unenforceable?

      described = Onetime::Utils::AdminHostAllowlist.describe_rejections(classified.rejected).join('; ')

      OT.lw 'ADMIN_ALLOWED_HOSTS (site.admin.allowed_hosts) names no hostname the admin host gate ' \
            "could ever match, so /colonel and /api/colonel return 404 to EVERY request: #{described}. " \
            'Set it to a routable hostname the deployment answers on (ADMIN_ALLOWED_HOSTS=admin.example.com), ' \
            'unset it entirely to allow the canonical host only (on a localhost or bare-IP install that ' \
            'self-disables the gate instead), or set it to * to disable the host gate deliberately.'
    end

    # WARNs about site.admin.allowed_cidrs (ADMIN_ALLOWED_CIDRS) entries that
    # do not parse as a CIDR range.
    #
    # Takes the raw config value rather than reading OT.conf so it can be
    # driven directly by a spec without a booted config.
    #
    #   nil / []                  -> silent (no network gate; the opt-in
    #                                default)
    #   ['100.64.0.0/10']         -> silent (enforceable)
    #   ['garbage', '10.0.0.0/8'] -> WARN (the bad entry is dropped; the
    #                                survivors enforce)
    #   ['garbage']               -> WARN (the gate stays ACTIVE with no range:
    #                                both surfaces 404 on every request)
    #
    # WARN, not raise, for the same reason as check_admin_allowed_hosts above:
    # the runtime is already fail-closed.
    # AdminNetworkIsolation#unusable_network_gate keeps a configured list whose
    # every entry is unparseable ACTIVE with an EMPTY range set, so the
    # over-exposure a raise would prevent cannot happen — while raising would
    # abort the public site over an admin-only typo. What fail-closed cannot do
    # is tell the operator: without this check the first symptom is an admin
    # console dark on every request, including from inside the range they
    # meant.
    #
    # Rescues exactly what the middleware's parse rescues
    # (IPAddr::InvalidAddressError, which covers bad prefixes too), so this
    # warns about precisely the entries AdminNetworkIsolation will drop.
    #
    # @param raw [Array<String>, nil] site.admin.allowed_cidrs as loaded
    # @return [void]
    def check_admin_allowed_cidrs(raw)
      entries   = Array(raw).map { |cidr| cidr.to_s.strip }.reject(&:empty?)
      malformed = entries.reject { |entry| parseable_cidr?(entry) }
      return if malformed.empty?

      described = malformed.join(', ')

      if malformed.size == entries.size
        OT.lw 'ADMIN_ALLOWED_CIDRS (site.admin.allowed_cidrs) has no entry that parses as a CIDR ' \
              "range, so /colonel and /api/colonel return 404 to EVERY request: #{described}. " \
              'Fix the entries (ADMIN_ALLOWED_CIDRS=100.64.0.0/10,10.0.0.0/8), or unset it entirely ' \
              'to leave the network gate off.'
      else
        OT.lw 'ADMIN_ALLOWED_CIDRS (site.admin.allowed_cidrs) has entries that do not parse as a ' \
              "CIDR range and are ignored: #{described}. Only the remaining entries are enforced. " \
              'Fix or remove the unparseable ones (ADMIN_ALLOWED_CIDRS=100.64.0.0/10,10.0.0.0/8).'
      end
    end

    # Whether one allowlist entry parses as a CIDR range (or single address).
    # Same parse, same rescue as AdminNetworkIsolation#parse_allowed_cidrs.
    #
    # @param entry [String]
    # @return [Boolean]
    def parseable_cidr?(entry)
      IPAddr.new(entry)
      true
    rescue IPAddr::InvalidAddressError
      false
    end

    # Whether a configured link-pool host survives the same parse the
    # DomainStrategy middleware applies. Any parse failure is a rejection —
    # this runs at boot, where a raised exception would be reported as an
    # unrelated crash rather than the config error it is.
    #
    # @param host [String]
    # @return [Boolean]
    # @param host [String] a configured anchor host, port allowed
    # @return [Boolean] whether DomainStrategy can match it (ADR-054)
    def usable_domain_anchor?(host)
      require_relative 'middleware/domain_strategy'
      Onetime::Middleware::DomainStrategy::Parser.parse_configured(host)
      true
    rescue PublicSuffix::DomainInvalid
      false
    end

    def parseable_link_domain?(host)
      hostname = Onetime::Utils::DomainParser.extract_hostname(host)
      return false if hostname.nil?

      PublicSuffix.valid?(hostname, default_rule: nil)
    rescue StandardError
      false
    end

    # True when this process can participate in the Vite dev-server workflow:
    # either the frontend build toolchain is present (a source checkout) or the
    # operator has explicitly opted into an external-Vite topology. Used to reject
    # development frontend mode on a deployment artifact at boot (ADR-025).
    #
    # @return [Boolean]
    def frontend_dev_workflow_available?
      return true if %w[1 true yes].include?(ENV['ONETIME_ALLOW_DEV_FRONTEND'].to_s.strip.downcase)

      home = ENV.fetch('ONETIME_HOME', '.')
      File.exist?(File.join(home, 'node_modules', '.bin', 'vite'))
    end

    # Detects deprecated configuration keys and environment variables.
    #
    # Scans the DEPRECATIONS manifest. A deprecation is considered present
    # when its config path resolves to a non-nil value, or its env var is
    # set to a non-empty value. The response is governed by
    # compatibility.deprecated_config_mode:
    #
    #   strict (default) - raise OT::ConfigError, refusing to boot
    #   warn             - log each migration message and continue
    #   silent           - ignore
    #
    # An unrecognized policy value is treated as strict. Entries marked
    # severity: :warn are soft deprecations (the legacy value still works
    # via a fallback shim): they log under both 'strict' and 'warn' and
    # never raise, so a working install keeps booting.
    #
    # @param conf [Hash] The merged configuration
    # @return [void]
    # @raise [OT::ConfigError] When a removed key is found under strict policy
    def check_deprecations(conf)
      detected = DEPRECATIONS.select do |dep|
        env_set = !!(dep[:env] && !ENV[dep[:env]].to_s.empty?)

        # Check path, optionally with a trigger proc for type-specific detection
        path_value = dep[:path] && dig_path(conf, dep[:path])
        path_set   = if dep[:trigger] && path_value
          dep[:trigger].call(path_value)
        else
          !path_value.nil?
        end

        env_set || path_set
      end
      return if detected.empty?

      policy = (conf.dig('compatibility', 'deprecated_config_mode') || 'strict').to_s
      return if policy == 'silent'

      soft, hard = detected.partition { |dep| dep[:severity] == :warn }
      soft.each { |dep| OT.le "CONFIG DEPRECATION: #{dep[:message]}" }
      return if hard.empty?

      messages = hard.map { |dep| dep[:message] }
      if policy == 'warn'
        messages.each { |msg| OT.le "CONFIG DEPRECATION: #{msg}" }
        return
      end

      raise OT::ConfigError,
        "Deprecated configuration detected:\n  - #{messages.join("\n  - ")}\n\n" \
        "Set compatibility.deprecated_config_mode (DEPRECATED_CONFIG_MODE) to 'warn' " \
        'to downgrade this to a logged warning.'
    end

    def dirname
      @dirname ||= File.dirname(path)
    end

    def path
      @path ||= Onetime::Utils::ConfigResolver.resolve('config') || find_configs.first
    end

    def mapped_key(key)
      # `key` is a string. Returns a string.
      # If the key is not in the KEY_MAP, return the key itself.
      KEY_MAP[key] || key
    end

    # Recursively freezes an object and all its nested components
    # to ensure complete immutability. This is a critical security
    # measure that prevents any modification of configuration values
    # after they've been loaded and validated, protecting against both
    # accidental mutations and potential security exploits.
    #
    # @param obj [Object] The object to freeze
    # @return [Object] The frozen object
    # @security This ensures configuration values cannot be tampered with at runtime
    def deep_freeze(obj)
      case obj
      when Hash
        obj.each_value { |v| deep_freeze(v) }
      when Array
        obj.each { |v| deep_freeze(v) }
      end
      obj.freeze
    end

    # Creates a complete deep copy of a configuration hash, preventing
    # unintended sharing of references that could let a mutation of one clone
    # corrupt another component's view of the config.
    #
    # Delegates to Onetime::Utils::Enumerables.deep_clone, the single hardened
    # implementation: a YAML.safe_load(YAML.dump(...)) round-trip that permits
    # only plain data types (no arbitrary Ruby objects). Config comes from
    # trusted local files, so we opt out of the serialized-size gate (max_size)
    # to preserve this path's historical unrestricted behavior for large
    # deployment configs.
    #
    # @param config_hash [Hash] The configuration hash to be cloned
    # @return [Hash] A deep copy of the original configuration hash
    # @raise [OT::Problem] When serialization fails
    # @security Prevents configuration mutations from affecting multiple components
    def deep_clone(config_hash)
      Onetime::Utils::Enumerables.deep_clone(config_hash, max_size: Float::INFINITY)
    end

    # Gives a config Hash the OT.conf reader, Reader#get, and, when
    # strict_keys? is true, gives it and every Hash below it StrictKeys. The
    # Hash keeps its class, identity and contents. A frozen Hash cannot be
    # extended, so it is copied (shallow) and the copy frozen. Idempotent: a
    # Hash wrap has returned is returned unchanged, unless strict_keys? was
    # turned on since. Anything that is not a Hash, nil included, is returned
    # unchanged.
    #
    # @param config [Hash, nil]
    # @return [Hash, nil]
    def wrap(config)
      return config unless config.is_a?(Hash)

      strict = strict_keys?
      return config if config.is_a?(Reader) && (!strict || config.is_a?(StrictKeys))

      root = config.frozen? ? config.dup : config
      root.extend(Reader) unless root.is_a?(Reader)
      StrictKeys.install(root) if strict
      config.frozen? ? root.freeze : root
    end

    # Turns StrictKeys on or off for the configs wrap installs from now on.
    # The test helpers turn it on (spec/spec_helper.rb,
    # try/support/test_helpers.rb); nothing else does.
    #
    # @param enabled [Boolean]
    def strict_keys=(enabled)
      @strict_keys = enabled == true
    end

    # @return [Boolean] whether wrap gives the config tree StrictKeys
    def strict_keys?
      @strict_keys == true
    end

    # Copies +obj+ with every Hash key converted to a String, recursing into
    # Hashes and Arrays. Values, Symbols included, are kept. Two keys on one
    # level that convert to the same String (`:host` and `host`) raise:
    # keeping either one would drop the other's value without a trace.
    #
    # @param obj [Object]
    # @return [Object] the copy
    # @raise [OT::ConfigError] on such a collision, or nesting deeper than
    #   Onetime::Utils::Enumerables::DEFAULT_MAX_DEPTH
    def string_keys(obj, path = [])
      if path.length > Onetime::Utils::Enumerables::DEFAULT_MAX_DEPTH
        raise OT::ConfigError, "Config nesting is deeper than #{path.length - 1} levels at '#{key_path_label(path)}'"
      end

      case obj
      when Hash
        originals = {}
        obj.each_with_object({}) do |(key, value), result|
          name = key.to_s
          if originals.key?(name)
            raise OT::ConfigError,
              "Config key '#{key_path_label(path + [name])}' is set twice, as " \
              "#{originals[name].inspect} and #{key.inspect}; remove one"
          end

          originals[name] = key
          result[name]    = string_keys(value, path + [name])
        end
      when Array
        obj.map.with_index { |item, index| string_keys(item, path + [index]) }
      else
        obj
      end
    end

    # 'features.regions.jurisdictions[0].identifier' for string_keys errors.
    def key_path_label(path)
      path.each_with_object(+'') do |segment, label|
        if segment.is_a?(Integer)
          label << "[#{segment}]"
        else
          label << '.' unless label.empty?
          label << segment
        end
      end
    end
    private :key_path_label

    # Applies default values to its config level peers
    #
    # @param config [Hash] Configuration with top-level section keys, including a 'defaults' key
    # @return [Hash] Configuration with defaults applied to each section, with 'defaults' removed
    #
    # This method extracts defaults from the 'defaults' key and applies them to each section:
    # - Section values override defaults (except nil values, which use defaults)
    # - The 'defaults' section is removed from the result
    # - Only Hash-type sections receive defaults
    #
    # @example Basic usage
    #   config = {
    #     'defaults' => { 'timeout' => 5, 'enabled' => true },
    #     'api' => { 'timeout' => 10 },
    #     'web' => { 'theme' => 'dark' }
    #   }
    #   apply_defaults_to_peers(config)
    #   # => { 'api' => { 'timeout' => 10, 'enabled' => true },
    #   #      'web' => { 'theme' => 'dark', 'timeout' => 5, 'enabled' => true } }
    #
    # @example Edge cases
    #   apply_defaults_to_peers({'a' => {'x' => 1}})                # => {'a' => {'x' => 1}}
    #   apply_defaults_to_peers({'defaults' => {'x' => 1}, 'b' => {}})  # => {'b' => {'x' => 1}}
    #
    def apply_defaults_to_peers(config = {})
      return {} if config.nil? || config.empty?

      # Extract defaults from the configuration
      defaults = config['defaults']

      # If no valid defaults exist, return config without the 'defaults' key
      return config.except('defaults') unless defaults.is_a?(Hash)

      # Process each section, applying defaults
      config.each_with_object({}) do |(section, values), result|
        next if section == 'defaults'   # Skip the 'defaults' key
        next unless values.is_a?(Hash) # Process only sections that are hashes

        # Apply defaults to each section
        result[section] = deep_merge(defaults, values)
      end
    end

    # Searches for configuration files in predefined locations based on application mode.
    # In CLI mode, it looks in user and system directories. In service mode, it only
    # checks system directories for security and consistency.
    #
    # @param filename [String, nil] Optional configuration filename, defaults to 'config.yaml'
    # @return [Array<String>] List of found configuration file paths in order of precedence
    #
    # @example Finding default config files
    #   find_configs
    #   # => ["/etc/onetime/config.yaml"]
    #
    # @example Finding custom config files
    #   find_configs("database.yaml")
    #   # => ["/etc/onetime/database.yaml", "./etc/database.yaml"]
    def find_configs(filename = nil)
      filename ||= 'config.yaml'
      paths      = Onetime.mode?(:cli) ? UTILITY_PATHS : SERVICE_PATHS
      paths.collect do |path|
        f = File.join File.expand_path(path), filename
        Onetime.ld "[init] Looking for #{f}"
        f if File.exist?(f)
      end.compact
    end

    # Makes a deep copy of OT.conf, then merges the system settings data, and
    # replaces OT.config with the merged data.
    def apply_config(other)
      new_config = deep_merge(OT.conf, string_keys(other))
      OT.replace_config! new_config
    end

    # Deep merge with nil-preservation semantics.
    #
    # When YAML config resolves a key to nil (e.g. `ttl_options: <%= nil %>`),
    # the DEFAULTS value is preserved — nil means "not specified", not "empty".
    # This is the v2.nil? branch below: if the loaded config has nil for a key,
    # the original (DEFAULTS) value wins.
    #
    # Consequence: DEFAULTS.ttl_options.max determines the effective TTL ceiling
    # unless the deployment explicitly sets TTL_OPTIONS. An empty string would
    # NOT trigger this preservation (it's truthy), so `ttl_options: ""` would
    # replace the array with "" — use nil, not empty string, to inherit defaults.
    #
    # @param original [Hash] Base hash with default values
    # @param other [Hash] Hash with values that override defaults
    # @return [Hash] A new hash containing the merged result
    def deep_merge(original, other)
      return deep_clone(other) if original.nil?
      return deep_clone(original) if other.nil?

      original_clone = deep_clone(original)
      other_clone    = deep_clone(other)
      merger         = proc do |_key, v1, v2|
        if v1.is_a?(Hash) && v2.is_a?(Hash)
          v1.merge(v2, &merger)
        elsif v2.nil?
          v1 # nil in loaded config = "not specified" → keep default
        else
          v2
        end
      end
      original_clone.merge(other_clone, &merger)
    end
  end

  # A simple map of our config options using our naming conventions
  # to the names that are used by other libraries. This makes it easier
  # for us to have our own consistent naming conventions.
  unless defined?(KEY_MAP)
    KEY_MAP = {
      # NOTE: validation_type_for is NOT mapped because it's the correct setter name
      # in Truemail. The getter is validation_type_by_domain (asymmetric API).
      'allowed_domains_only' => 'whitelist_validation',
      'allowed_emails' => 'whitelisted_emails',
      'blocked_emails' => 'blacklisted_emails',
      'allowed_domains' => 'whitelisted_domains',
      'blocked_domains' => 'blacklisted_domains',
      'blocked_mx_ip_addresses' => 'blacklisted_mx_ip_addresses',

      # An example mapping for testing.
      'example_internal_key' => 'example_external_key',
    }
  end
end
