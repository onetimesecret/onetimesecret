# lib/onetime/application/registry.rb
#
# frozen_string_literal: true

require_relative 'api_disabled'
require_relative 'mount_boundary_guard'

module Onetime
  module Application
    # Application Registry
    #
    # Discovers and manages Rack applications for URL mapping.
    #
    # Mount order must be handled carefully to resolve endpoint conflicts:
    # - Auth app (when enabled) should take over auth endpoints from the core web app
    # - More specific paths are mounted before general ones to avoid shadowing
    # - Rack uses "first match wins" principle based on mounting order
    # - Applications are processed sequentially in config.ru order
    #
    module Registry
      # These class instance vars are populated at start-time and then readonly.
      # rubocop:disable ThreadSafety/MutableClassInstanceVariable
      @application_classes   = []
      @mount_mappings        = {}
      @application_instances = {}
      @rack_url_map          = nil
      @rack_url_map_conf     = nil

      class << self
        attr_reader :application_classes, :mount_mappings, :application_instances

        def register_application_class(app_class)
          @application_classes << app_class unless @application_classes.include?(app_class)
          Onetime.ld "[registry] Registered application: #{app_class}"

          if Onetime.conf.nil?
            msg = "[register_application_class] Registering #{app_class} with nil config is probably not what you want"
            Onetime.app_logger.warn(msg)
          end
        end

        # Discover and map application classes to their respective routes
        def prepare_application_registry
          find_application_files
          create_mount_mappings
        rescue StandardError => ex
          Onetime.app_logger.error "[#{name}] #{ex.class}: #{ex.message}"
          Onetime.app_logger.error ex.backtrace.join("\n") if Onetime.debug?

          Onetime.not_ready
        end

        # Generate Rack::URLMap with proper mount ordering
        #
        # Applications are ordered to ensure proper endpoint resolution:
        # 1. More specific paths first to avoid being shadowed by general ones
        # 2. Auth app (when present) mounted before core web app to take over auth endpoints
        # 3. Rack processes mounts sequentially using "first match wins"
        #
        # The URLMap is returned wrapped in MountBoundaryGuard. URLMap selects
        # a mount from the raw PATH_INFO and the selected app normalizes the
        # path again before routing, so mount order alone does not keep a path
        # such as /auth%2flogin away from the app at /. The guard refuses a
        # request whose normalized path selects a different mount.
        #
        # With site.interface.api.enabled false, ApiDisabled is mounted in place
        # of the API applications that the web UI does not use, and those are
        # not built. mount_mappings still lists them: it records what was
        # discovered, not what is served.
        def generate_rack_url_map
          # Sort mappings by path specificity (longer/more specific paths first)
          sorted_mappings = ApiDisabled.apply(mount_mappings).sort_by { |path, _| [-path.length, path] }.to_h

          # Track warmup progress for [N of M] numbering
          total_apps     = sorted_mappings.size
          warmup_counter = 0

          mappings = sorted_mappings.transform_values do |app_class, _path|
            warmup_counter                   += 1
            # Pass warmup context to application initialization
            Thread.current[:warmup_context]   = { current: warmup_counter, total: total_apps }
            instance                          = app_class.new
            # Store instance for health checks
            @application_instances[app_class] = instance
            instance
          end

          if ApiDisabled.active?
            ApiDisabled::LOCATIONS.each { |location| mappings[location] = ApiDisabled.new }
            Onetime.app_logger.info '[registry] API disabled (API_ENABLED=false): /api/v1 and /api/v2 answer 404, ' \
                                    'API keys and bearer tokens are refused. The web UI is not affected'
          end

          MountBoundaryGuard.new(Rack::URLMap.new(mappings), mappings.keys)
        end

        # The mounted stack, built once and reused until its inputs change.
        #
        # For callers that mount the app REPEATEDLY in one process — a
        # Rack::Test harness asks its `app` once per EXAMPLE (rack-test 2.2
        # memoizes the Session, methods.rb:29), so a suite mounts the world
        # hundreds of times per run. generate_rack_url_map re-instantiates
        # every registered application, rebuilding each app's full middleware
        # stack and re-running warmup, which costs N apps × a full
        # construction each time and, worse, reverts state:
        #
        #   Middleware that seeds CLASS-level state from config in its
        #   constructor — Onetime::Middleware::DomainStrategy#initialize
        #   re-runs initialize_from_config — silently puts that
        #   state back to whatever the config says. The rebuild lands on the
        #   example's FIRST request, i.e. after its before hooks have run, so
        #   a spec that set the class state in a hook watches it disappear
        #   mid-example (#4221).
        #
        # Additive: production (config.ru) mounts once at boot via
        # generate_rack_url_map and is untouched by this accessor.
        #
        # Freshness. The cache is dropped wherever the inputs move:
        # every mount write (`register`, so prepare_application_registry
        # invalidates), reset!/hard_reset!, and a config swap — a completed
        # Onetime.boot! assigns a NEW OT.conf object, and the cached instances
        # captured the old one, so identity is the honest token. In-PLACE
        # config edits are deliberately NOT a trigger: a caller that mutates
        # OT.conf and needs the middleware to notice has to re-apply the
        # middleware's own config hook (which is what a rebuild did for it
        # only by accident).
        def rack_url_map
          conf_token = Onetime.conf.object_id

          if @rack_url_map.nil? || @rack_url_map_conf != conf_token
            @rack_url_map      = generate_rack_url_map
            @rack_url_map_conf = conf_token
          end

          @rack_url_map
        end

        # Drop the memoized mount from #rack_url_map. Called from every
        # mutation point of @mount_mappings; harmless to call redundantly.
        def invalidate_rack_url_map!
          @rack_url_map      = nil
          @rack_url_map_conf = nil
        end

        # Check health of all registered applications
        #
        # Aggregates initialization health status from all instantiated
        # applications. Returns false if any application failed to initialize.
        #
        # NOTE: This checks initialization success only. See Base#healthy? for
        # details on scope and limitations of health checking across different
        # router types (Otto, Roda, etc.).
        #
        # @return [Hash] Aggregated health status with per-application details
        def health_check
          results = {
            healthy: true,
            applications: {},
          }

          application_instances.each do |app_class, instance|
            health                                 = instance.health_check
            results[:applications][app_class.name] = health
            results[:healthy]                      = false unless health[:healthy]
          end

          results
        end

        # Check if all applications are healthy
        #
        # Convenience method that returns boolean health status across all
        # registered applications. Equivalent to `health_check[:healthy]`.
        #
        # @return [Boolean] true if all apps initialized successfully
        def healthy?
          health_check[:healthy]
        end

        # Reset registry state (for testing and development)
        #
        # Clears all mappings and classes, then re-registers any classes
        # that are already loaded in memory. This is necessary because Ruby's
        # require is idempotent - once a file is loaded, subsequent requires
        # do nothing.
        #
        # In production, this is called during boot. In tests, it's called
        # between test runs to ensure clean state.
        def reset!
          @mount_mappings        = {}
          @application_classes   = []
          @application_instances = {}
          invalidate_rack_url_map!

          # Re-register classes that are already loaded in memory
          reregister_loaded_applications
        end

        # Hard reset registry state without re-registration (for test isolation)
        #
        # Unlike reset!, this does NOT re-register loaded application classes.
        # Use this when tests need truly empty registry state, such as when
        # testing the registration process itself or when simulating pre-boot state.
        #
        # @note This is intended for test use only. Production code should use reset!
        def hard_reset!
          @mount_mappings        = {}
          @application_classes   = []
          @application_instances = {}
          invalidate_rack_url_map!
          # NOTE: Does NOT call reregister_loaded_applications
        end

        # Re-register application classes that are already in memory
        #
        # Singleton classes are skipped: the per-instance class Ruby creates
        # for a live application instance (e.g. one carrying a stubbed method)
        # is also `< Base` but has no uri_prefix of its own, so registering it
        # aborts create_mount_mappings partway and drops the remaining mounts.
        def reregister_loaded_applications
          ObjectSpace.each_object(Class)
            .select { |cls| cls < Onetime::Application::Base && cls.respond_to?(:uri_prefix) }
            .reject(&:singleton_class?)
            .reject { |cls| cls.instance_variable_get(:@abstract) == true } # Skip abstract base classes
            .reject { |cls| cls.should_skip_loading? }
            .each { |cls| register_application_class(cls) }
        end

        private

        def find_application_files
          apps_root = File.join(Onetime::HOME, 'apps')
          filepaths = Dir.glob(File.join(apps_root, '**/application.rb'))

          # Skip auth app unless in full mode - auth endpoints handled by Core Web App
          unless Onetime.auth_config.full_enabled?
            filepaths.reject! { |f| f.include?('web/auth/') }
          end

          # Skip billing app if not enabled in config
          unless Onetime.billing_config.enabled?
            filepaths.reject! { |f| f.include?('web/billing/') }
          end

          Onetime.app_logger.info "[registry] Scan found #{filepaths.size} application(s)"

          # Log auth mode after scan but before loading
          auth_mode_msg = case Onetime.auth_config.mode
          when 'simple' then 'Simple (Core handles /auth/*)'
          when 'disabled' then 'Disabled (authentication off)'
            else 'Full (Rodauth enabled)'
          end

          Onetime.log_box(
            ["AUTHENTICATION MODE: #{auth_mode_msg}"],
            logger_method: :auth_logger,
          )

          filepaths.each_with_index do |f, idx|
            pretty_path = Onetime::Utils.pretty_path(f)
            Onetime.app_logger.info "[registry] [#{idx + 1} of #{filepaths.size}] Loading: #{pretty_path}" if Onetime.debug?
            begin
              require f
            rescue LoadError => ex
              Onetime.app_logger.info "\n"
              Onetime.log_box(
                [
                  '❌ APPLICATION LOAD FAILED',
                  "   >> #{pretty_path} <<",
                ],
                level: :error,
              )
              Onetime.app_logger.info "\n"
              raise ex
            end
          end
        end

        # Maps all discovered application classes to their URL routes
        # @return [Array<Class>] Registered application classes
        def create_mount_mappings
          Onetime.li "[registry] Mapping #{application_classes.size} application(s) to routes"

          application_classes.each_with_index do |app_class, idx|
            # Skip abstract base classes
            if app_class.instance_variable_get(:@abstract) == true
              Onetime.app_logger.info " [#{idx + 1} of #{application_classes.size}] Skipping abstract class #{app_class}"
              next
            end

            # Skip classes that opt out of loading (same predicate
            # reregister_loaded_applications applies — previously only checked
            # there, leaving a registered-but-should-skip class mountable here).
            if app_class.should_skip_loading?
              Onetime.app_logger.info " [#{idx + 1} of #{application_classes.size}] Skipping #{app_class} (should_skip_loading?)"
              next
            end

            mount = app_class.uri_prefix

            unless mount.is_a?(String)
              raise ArgumentError, "Mount point must be a string (#{app_class} gave #{mount.class})"
            end

            Onetime.app_logger.info " [#{idx + 1} of #{application_classes.size}] Registering #{app_class} at #{mount}"

            register(mount, app_class)
          end

          application_classes
        end

        # Register an application with its mount path
        #
        # The single write point for @mount_mappings, and therefore where the
        # memoized #rack_url_map has to be dropped: prepare_application_registry
        # reaches the mount table only through here.
        def register(path, app_class)
          @mount_mappings[path] = app_class
          invalidate_rack_url_map!
        end
      end
    end
  end
end
