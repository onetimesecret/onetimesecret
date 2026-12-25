# lib/onetime/boot.rb
#
# frozen_string_literal: true

# =============================================================================
# Boot State & Runtime State Contract
# =============================================================================
#
# This application has two separate state management systems that work together
# during initialization but serve different purposes:
#
# 1. BOOT STATE (this file - boot.rb)
#    - Tracks the boot lifecycle: NOT_STARTED → STARTING → STARTED/FAILED
#    - Answers: "Has boot! been called? Did it succeed?"
#    - Controls whether boot! can run again
#    - Reset via: Onetime.reset_ready!
#
# 2. RUNTIME STATE (runtime.rb)
#    - Holds computed values from initializers (secrets, config, features)
#    - Organized into domains: Security, Localization, Infrastructure, etc.
#    - Answers: "What values did initializers compute during boot?"
#    - Reset via: Onetime::Runtime.reset!
#
# Initialization Flow:
# ┌─────────────────────────────────────────────────────────────────────────┐
# │  boot!(:mode)                                                           │
# │    ├─ boot_state = BOOT_STARTING                                        │
# │    ├─ Load config from YAML                                             │
# │    ├─ Run initializers (each may call Runtime.update_*)                 │
# │    │    ├─ GlobalSecretInitializer → Runtime.update_security(...)       │
# │    │    ├─ LocalizationInitializer → Runtime.update_internationalization│
# │    │    └─ ...                                                          │
# │    └─ boot_state = BOOT_STARTED                                         │
# └─────────────────────────────────────────────────────────────────────────┘
#
# Initializers are discovered from lib/onetime/initializers/ and executed
# in dependency order. Each initializer may populate Runtime state.
#
# Test Reset Quick Reference:
#   reset_ready!            → Re-run boot! (Runtime overwritten by initializers)
#   Runtime.reset!          → Reset computed values only (rarely needed alone)
#   reset_all_boot_state!   → Nuclear option: complete clean slate
#
# !! INVALID STATE WARNING !!
#    Calling Runtime.reset! alone (without reset_ready!) creates an
#    inconsistent state: boot claims STARTED but Runtime holds defaults.
#    This WILL cause subtle bugs. Always use reset_all_boot_state! for
#    complete resets.
#
# ✓ SAFE PATTERN:
#   Calling reset_ready! without Runtime.reset! is safe because the next
#   boot! call will run initializers that overwrite Runtime state anyway.
#
# Edge Cases:
# - Partial boot failure: If boot! fails mid-way, some Runtime domains
#   may have been updated. reset_all_boot_state! handles this correctly.
# - Re-entrant boot in test mode: boot! auto-calls reset_ready! when
#   boot_state is BOOT_FAILED and OT.testing? is true.
# - Partial-to-full boot in test mode: a full boot! (connect_to_db=true)
#   after a completed partial one (connect_to_db=false) resets and boots
#   fully, instead of reusing a state that skipped the database
#   initializers. Every tryout file in a run shares one process, so the
#   first file to boot would otherwise decide for all the files after it.
#
# =============================================================================

require_relative 'initializers'
require_relative 'log_scrubber'

module Onetime
  module Initializers
    # Kubernetes-style boot state constants
    # Replaces ambiguous nil/true/false with explicit states
    BOOT_NOT_STARTED = :not_started  # boot! never called
    BOOT_STARTING    = :starting     # boot! in progress
    BOOT_STARTED     = :started      # boot! succeeded
    BOOT_FAILED      = :failed       # boot! failed with error

    @conf          = nil
    @boot_state    = BOOT_NOT_STARTED  # Explicit initial state
    @boot_error    = nil                # Stores error from failed boot
    @boot_registry = nil                # Instance-based registry (DI architecture)

    # Whether the completed boot ran the database initializers
    # (connect_to_db=true). Meaningful only while boot_state is BOOT_STARTED.
    @boot_connected_to_db = false

    # Session configuration defaults
    # Ensures middleware always has valid values even if site.session is not configured
    # NOTE: when the config loads from the default path, config.defaults.yaml is
    # deep-merged UNDER the operator's yaml (Config#load), so skip_paths
    # normally resolves from the defaults file even when the operator sets
    # other site.session keys. This copy is the fallback for explicit-path
    # config loads and a missing defaults file. Either way, an operator-defined
    # skip_paths REPLACES the shipped list wholesale — which is why boot! logs
    # the resolved list (#3997).
    SESSION_DEFAULTS = {
      'expire_after' => 86_400,      # 24 hours
      'absolute_timeout' => 2_592_000, # 30 days since sign-in; 0 disables
      'key' => 'onetime.session',
      'same_site' => 'lax',
      'httponly' => true,
      # Anonymous probe endpoints that must not mint a persisted session.
      # Exact-match, full external paths. See config.defaults.yaml.
      'skip_paths' => [
        '/health',
        '/health/advanced',
        '/auth/health',
        '/api/v1/status',
        '/api/v2/status',
        '/api/v3/status',
      ].freeze,
    }.freeze

    attr_reader :instance, :boot_registry, :boot_error

    # The loaded configuration, nil before boot. It answers #get (see
    # Onetime::Config::Reader): a Hash installed without the reader, as tests
    # do with instance_variable_set(:@conf, ...), gets it on first read and
    # is stored back. A frozen Hash is replaced by its wrapped copy
    # (Onetime::Config.wrap), so its identity changes once.
    def conf
      value = @conf
      return value if value.nil? || value.is_a?(Onetime::Config::Reader)

      @conf = Onetime::Config.wrap(value)
    end

    # Boot reads and interprets the configuration and applies it to the
    # relevant features and services. Must be called after applications
    # are loaded so that models have been required which is a pre-req
    # for attempting the database connection. Prior to that, Familia.members
    # is empty so we don't have any central list of models to work off
    # of.
    #
    # `mode` is a symbol, one of: :app, :cli, :test. It's used for logging
    # but otherwise doesn't do anything special (other than allow :cli to
    # continue even when it's cloudy with a chance of boot errors).
    #
    # When `db` is false, the database connections won't be initialized. This
    # is useful for testing or when you want to run code without necessary
    # loading all or any of the models.
    #
    # When `force: true` is passed in test mode, the existing boot state is
    # reset before booting so the suite gets a fresh boot against current
    # ENV/WebMock state. Ignored outside test mode (the underlying
    # reset_all_boot_state! raises in non-test modes).
    #
    # In test mode a repeat boot! reuses the completed boot, except when the
    # completed boot skipped the database initializers and this call wants
    # them: then it resets and boots fully (see boot_guard!).
    #
    def boot!(mode = nil, connect_to_db = true, force: false) # rubocop:disable Metrics/PerceivedComplexity
      # First thing: config loading and early initializers log before
      # SetupLoggers runs, and an event that is still in the async queue when
      # an appender arrives would otherwise be written unscrubbed.
      Onetime::LogScrubber.register!

      OT.mode = mode unless mode.nil?
      OT.env  = ENV['RACK_ENV'] || 'production'

      reset_all_boot_state! if force && OT.testing?

      # boot_guard! returns false if boot should be skipped (already complete in test mode)
      return nil unless boot_guard!(connect_to_db)

      starting!

      # Sets a unique, 64-bit hexadecimal ID for this process instance.
      @instance ||= Familia.generate_trace_id.freeze

      # Track boot start time
      boot_start = Onetime.now_in_μs

      # Default to diagnostics disabled. FYI: in test mode, the test config
      # YAML has diagnostics enabled. But the DSN values are nil so it
      # doesn't get enabled even after loading config.
      OT.d9s_enabled = false

      # Normalize environment variables prior to loading the YAML config.
      # The WarnDemoMode initializer logs that demo mode is on, once the
      # loggers exist.
      @demo_mode = Onetime::DemoMode.from_env
      OT::Config.before_load

      # Loads the configuration and renders all value templates (ERB)
      raw_conf = OT::Config.load

      # SAFETY MEASURE: Freeze the (inevitably) shared config
      # Skip freezing in test mode to allow config modifications for test isolation.
      # Tests may need to modify config values without triggering FrozenError.
      OT::Config.deep_freeze(raw_conf) unless OT.testing?

      # Normalize the configuration and make it available to the rest
      # of the initializers (via OT.conf).
      @conf = OT::Config.after_load(raw_conf)

      # Test/tryout datastore safety (fail closed + loud).
      #
      # Any boot in test mode MUST target the isolated test Valkey (port 2163),
      # never a dev/prod datastore. This lives here — not only in the
      # configure_familia initializer — because tryouts that boot with
      # connect_to_db=false SKIP that initializer (see the skip-list below),
      # which also leaves Familia.uri as boot found it: the 127.0.0.1:6379
      # default (= dev) unless a test helper set it first
      # (try/support/test_helpers.rb does). A bare `Familia.dbclient.flushdb`
      # in such a tryout would then truncate the dev database with no guard
      # ever running.
      #
      # Keyed on OT.mode (set from the boot! arg above) so it fires for every
      # `OT.boot!(:test, ...)` even when RACK_ENV isn't 'test' — e.g. running a
      # tryout in the default dev mode without flipping .test-mode. Sanctioned
      # test runs (pnpm test:*, or the .test-mode direnv lane) load
      # spec/config.test.yaml, whose uri is hardcoded to :2163, so they pass.
      if OT.mode?(:test) || ENV['RACK_ENV'] == 'test'
        redis_uri = conf.get('redis.uri').to_s
        unless redis_uri.match?(%r{:2163(?:[/?]|\z)})
          raise Onetime::Problem,
            'Test/tryout boot MUST use the test datastore (Redis port 2163), ' \
            "got: #{redis_uri.empty? ? '<unset>' : OT::Utils.redact_uri_userinfo(redis_uri)}. Enter test mode " \
            '(bin/setup --test / .test-mode) or run via `RACK_ENV=test`.'
        end
      end

      # Phase 1: Create registry instance (pure DI architecture)
      @boot_registry = Boot::InitializerRegistry.new

      # Phase 2: Discovery + Loading - Find initializers via ObjectSpace, build dependency graph
      # Initializer classes were already required (lib/onetime/initializers.rb).
      @boot_registry.autodiscover

      # Phase 3: Execution - Run initializers in dependency order (conditional on connect_to_db)
      if connect_to_db
        # Run all initializers in dependency order
        @boot_registry.run_all
      else
        # Run only non-database initializers
        ordered = @boot_registry.execution_order
        ordered.each do |init|
          # Skip database-related initializers
          next if [
            :'onetime.initializers.configure_familia',
            :'onetime.initializers.setup_connection_pool',
            :'onetime.initializers.check_global_banner',
            :'onetime.initializers.check_tenant_sso_trust',
          ].include?(init.name)

          # Check if initializer wants to skip itself (e.g., feature disabled)
          if init.should_skip?
            init.skip!
            next
          end

          init.run(@boot_registry.context)
        end
      end

      # Verify registry health
      health = @boot_registry.health_check
      unless health[:healthy]
        failed       = @boot_registry.initializers.select(&:failed?)
        failed_names = failed.map { |i| "#{i.name} (#{i.error.class}: #{i.error.message})" }
        raise OT::ConfigError, "Initializer(s) failed: #{failed_names.join(', ')}"
      end

      started!(connected_to_db: connect_to_db)

      # skip_paths is operator-overridable and an override REPLACES the shipped
      # list wholesale, with no error for an empty or malformed result. Surface
      # the resolved list so a config that silently re-enables per-probe
      # session minting (#3997) is visible at boot.
      OT.boot_logger.info "Session skip_paths: #{session_config['skip_paths'].inspect}"

      # Log completion with timing
      boot_elapsed_ms = ((Onetime.now_in_μs - boot_start) / 1000.0).round
      OT.boot_logger.info "--- Initialization complete (#{boot_elapsed_ms}ms)"

      # Let's be clear about returning the prepared configruation. Previously
      # we returned @conf here which was confusing because already made it
      # available above. Now it is clear that the only way the rest of the
      # code in the application has access to the processed configuration
      # is from within this boot! method.
      nil
    rescue OT::Problem => ex
      failed!(ex)
      OT.le "Problem booting: #{ex}"
      OT.ld ex.backtrace.join("\n")

      # NOTE: Prefer `raise` over `exit` here. Previously we used
      # exit and it caused unexpected behaviour in tests, where
      # rspec for example would report all 5 examples passed even
      # though there were 30+ testcases defined in the file. There
      # were no log messages to indicate where the problem occurred
      # possibly because:
      #
      # 1. RSpec captures each example's STDOUT/STDERR and only prints it
      #    once the example finishes.
      # 2. Calling `exit` in the middle of an example kills the process
      #    immediately—any pending output (your `OT.le` message, buffered
      #    IO, etc.) never gets flushed back through RSpec's reporter.
      #
      # We were fortunate to find the issue via rspec. We had mocked
      # the connect_database method but also called the original:
      #
      # allow(Onetime).to receive(:connect_databases).and_call_original
      #
      # Fatal errors (e.g. ConfigError) leave the application in an unusable
      # state — always re-raise so callers can present the message instead
      # of hitting nil errors downstream. SAFE_BOOT=1 in CLI mode bypasses
      # this for interactive debugging.
      raise ex if ex.is_a?(FatalBootError) && !safe_boot?
      raise ex unless mode?(:cli) # allows for debugging in the console
    rescue Redis::CannotConnectError => ex
      failed!(ex)
      OT.le "Cannot connect to the database #{OT::Utils.redact_uri_userinfo(Familia.uri)} (#{ex.class})"
      # Database connection failures leave the app unusable. SAFE_BOOT=1 in
      # CLI mode bypasses this so the REPL can come up for diagnosis.
      raise ex unless safe_boot?
    end

    # Replaces the global configuration instance with the provided data.
    def replace_config!(other)
      self.conf = other
    end

    # Boot state accessor with default (Ruby 3.0+ endless method)
    def boot_state = @boot_state || BOOT_NOT_STARTED

    # State predicates (Ruby 3.0+ endless methods)
    def ready? = boot_state == BOOT_STARTED
    def boot_started? = boot_state == BOOT_STARTED
    def boot_starting? = boot_state == BOOT_STARTING
    def boot_failed? = boot_state == BOOT_FAILED
    def boot_not_started? = boot_state == BOOT_NOT_STARTED
    def boot_connected_to_db? = @boot_connected_to_db == true

    # State transitions
    def starting!
      @boot_state = BOOT_STARTING
      @boot_error = nil
    end

    # @param connected_to_db [Boolean] whether the boot ran the database initializers
    def started!(connected_to_db: true)
      @boot_state           = BOOT_STARTED
      @boot_error           = nil
      @boot_connected_to_db = connected_to_db
    end

    def failed!(error)
      @boot_state = BOOT_FAILED
      @boot_error = error
    end

    # Backward compatibility: marks as failed with explicit message
    def not_ready
      failed!(StandardError.new('Explicitly marked not ready'))
    end

    # Resets boot state to initial, allowing boot! to run again.
    # This is intended for test cleanup where tests manipulate boot state.
    def reset_ready!
      @boot_state           = BOOT_NOT_STARTED
      @boot_error           = nil
      @boot_connected_to_db = false
    end

    # Resets ALL boot-related state for testing scenarios requiring a clean slate.
    #
    # This resets:
    # - Boot state (allows boot! to run again)
    # - Boot error (clears any stored error)
    # - Runtime state (all domains reset to defaults)
    # - Configuration (requires reload)
    # - Boot registry (clears initializer registry)
    #
    # Use this when you need a complete reset. For surgical resets, use the
    # individual methods: reset_ready!, Runtime.reset!, etc.
    #
    # @raise [RuntimeError] if called outside test mode
    # @return [nil]
    #
    def reset_all_boot_state!
      raise 'reset_all_boot_state! is only available in test mode' unless OT.testing?

      reset_ready!
      Runtime.reset!
      @conf                                 = nil
      @boot_registry                        = nil
      Thread.current[:initializer_registry] = nil
      nil
    end

    # Session configuration accessor
    # Moved from auth.yaml to site config as sessions are auth-mode agnostic
    def session_config
      defaults = SESSION_DEFAULTS.dup
      session  = conf&.get('site.session') || {}

      # Merge user config over defaults
      result = defaults.merge(session)

      # Fallback to site.secret if session secret is not set
      result['secret'] ||= conf&.get('site.secret')

      # Apply SSL fallback if secure not explicitly set: true when site.ssl is
      # configured OR the app runs in production (see ssl_enabled?), so the
      # Secure cookie flag fails safe in production even when the SSL env var
      # is unset (2026-08-02 audit, L-1). Onetime::Session::RackStore#set_cookie adds a
      # per-request upgrade for TLS-terminating proxies on top of this.
      result['secure'] = ssl_enabled? if result['secure'].nil?

      result
    end

    private

    # Returns true if boot should proceed, false if already complete (idempotent in test mode)
    # @param connect_to_db [Boolean] whether this boot! call wants the database initializers
    # @return [Boolean] whether boot! should continue execution
    # @raise [OT::Problem] if boot cannot proceed (already complete in prod, or invalid state)
    def boot_guard!(connect_to_db = true)
      # Kubernetes-style state guard with pattern matching (Ruby 3.0+)
      # Handles all four states explicitly to prevent ambiguity
      case [boot_state, OT.testing?]
      in [BOOT_STARTED, true] if connect_to_db && !boot_connected_to_db?
        # A completed partial boot (connect_to_db=false) skipped configure_familia
        # and the other database initializers. Reusing it would hand this caller a
        # boot without encryption keys or the identifier HMAC secret, so the first
        # Secret it creates raises KeyError. Boot fully from a clean slate instead.
        OT.boot_logger.info 'boot! upgrading a partial test boot (connect_to_db: false) to a full boot'
        reset_all_boot_state!
      in [BOOT_STARTED | BOOT_STARTING, true]
        # Idempotent in test mode - skip re-execution (handles re-entrant calls).
        # Warn so silent state-reuse across specs is audible; callers that want a
        # fresh boot should pass `force: true` to boot!.
        OT.boot_logger.warn 'boot! re-entered in test mode without force: — reusing existing state'
        return false
      in [BOOT_STARTED, false]
        raise OT::Problem, 'Boot already completed'
      in [BOOT_STARTING, false]
        raise OT::Problem, 'Boot already in progress'
      in [BOOT_FAILED, true]
        reset_ready!  # Allow retry in test mode
      in [BOOT_FAILED, false]
        raise OT::Problem, "Boot previously failed: #{boot_error&.message}"
      in [BOOT_NOT_STARTED, _]
        # Proceed normally - this is the expected initial state
      else
        raise OT::Problem, "Unknown boot state: #{boot_state}"
      end
      true
    end

    # Whether generated cookies/links should assume HTTPS. True when site.ssl
    # (SSL env var) is set, and ALSO whenever RACK_ENV resolves to production —
    # production must fail safe to Secure cookies even if the operator forgot
    # the SSL flag (2026-08-02 audit, L-1).
    def ssl_enabled?
      conf&.get('site.ssl') || env == 'production'
    end

    # CLI-only escape hatch: when SAFE_BOOT=1, boot! logs fatal errors but
    # does not re-raise, letting the REPL come up for inspection. Set via
    # `bin/ots --safe-boot <cmd>` or `SAFE_BOOT=1 bin/ots <cmd>`.
    def safe_boot?
      mode?(:cli) && Onetime::Utils.yes?(ENV.fetch('SAFE_BOOT', nil))
    end

    # Replaces the global configuration instance. This method is private to
    # prevent external modification of the shared configuration state
    # after initialization.
    def conf=(value)
      @conf = Onetime::Config.wrap(value)
    end
  end

  extend Initializers
end
