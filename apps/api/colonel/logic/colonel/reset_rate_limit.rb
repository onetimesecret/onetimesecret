# apps/api/colonel/logic/colonel/reset_rate_limit.rb
#
# frozen_string_literal: true

require_relative '../base'
require 'onetime/operations/ratelimit/reset'
require 'onetime/operations/ratelimit/registry'

module ColonelAPI
  module Logic
    module Colonel
      # Reset (clear) a rate limiter's Redis state for one subject (Colonel).
      #
      # Thin adapter over {Onetime::Operations::RateLimit::Reset} — the single,
      # audited implementation whose keys the `bin/ots ratelimit keys` CLI also
      # emits as a `DEL` (ticket #44). This class keeps only the HTTP concerns
      # (param validation); the op owns the delete + the ColonelAuditEvent.
      #
      # Clearing a limiter lets a throttled subject act again, so the UI gates this
      # behind an AdminConfirmDialog typed-confirmation. A reset that actually
      # removed a key records EXACTLY ONE audit event (verb `ratelimit.reset`);
      # resetting an already-clear subject is an idempotent no-op that records none.
      #
      # Security invariant (epic #20): BOTH the router (role=colonel) AND this
      # logic (verify_one_of_roles!(colonel: true)) enforce the colonel role.
      class ResetRateLimit < ColonelAPI::Logic::Base
        attr_reader :kind, :subject, :result

        def process_params
          @kind    = params['kind'].to_s.strip
          @subject = params['subject'].to_s.strip
        end

        def raise_concerns
          verify_one_of_roles!(colonel: true)

          raise_form_error('Limiter kind is required', field: :kind) if kind.empty?
          raise_form_error('Subject is required', field: :subject) if subject.empty?

          unless Onetime::Operations::RateLimit::Registry.known?(kind)
            raise_not_found("Unknown rate limiter: #{kind}")
          end

          # TIER 2 (#4326): a reset removes an active defence. The composed token
          # DEPENDS on the two required-field guards above — without them an
          # empty kind and subject would compose the non-blank string ":" and
          # slip past the blank-expected tripwire in require_confirmation!.
          guard_destructive_action!(
            tier: :sensitive,
            confirm_with: "#{kind}:#{subject}",
            confirm_subject: 'the limiter kind and subject joined by a colon',
            field: :kind,
          )

          refuse_self_colonel_reset!
          refuse_self_login_reset!
        end

        # INTERLOCK (#4329 review): a colonel may not clear their OWN colonel_*
        # limiter over HTTP. Those buckets exist to bound the ACTING colonel:
        # colonel_elevation is the sole backstop against step-up brute force
        # (Auth::Config.valid_login_and_password? is an internal request and never
        # trips Rodauth's own lockout — see colonel_rate_limiter.rb), colonel_destructive
        # keeps the tier-1 count under the audit cap, and colonel_mutation bounds
        # the surface. Self-clearing any of them from a cookie turns the bucket into
        # a no-op — brute-force elevation, reset, repeat — so recovery of one's own
        # colonel lockout is CLI-only (shell access is the higher bar the registry
        # already documents). Resetting a PEER colonel's bucket is unaffected: that
        # is the operator-recovery use case. The confirmation token here is
        # caller-supplied (kind:subject) and proves nothing, so this guard — not
        # the token — is what stops the loop.
        def refuse_self_colonel_reset!
          return unless kind.start_with?('colonel_')
          return unless subject == cust&.extid.to_s

          raise_form_error(
            'Refusing to clear your own colonel rate limiter over the API; a leaked ' \
            'colonel cookie could otherwise reset its own lockout in a loop. Clear it ' \
            "from the CLI instead (bin/ots ratelimit keys #{kind} #{subject}).",
            field: :subject,
          )
        end

        # The same refusal for the 'login' limiter of the caller's own account. On
        # simple-mode sign-in, POST /auth/reauth and POST /auth/link-sso it bounds
        # guesses of the password that the step-up also asks for. Any other
        # account's sign-in limiter stays resettable: that is the support case.
        #
        # The message names the address as the limiter keys on it, in lower case,
        # and both lockouts: the CLI prints the exact keys of the subject only.
        def refuse_self_login_reset!
          return unless kind == 'login' && own_login_subject?

          raise_form_error(
            'Refusing to clear the sign-in rate limiter of your own account over the API; ' \
            'a leaked colonel cookie could otherwise guess the account password without a ' \
            'limit on sign-in. Ask another colonel to clear it, or use the CLI: ' \
            "bin/ots ratelimit keys login #{cust.email.to_s.downcase} for the account lockout, " \
            'and the same with :<masked IP> after the address for the lockout of one client.',
            field: :subject,
          )
        end

        # Whether this reset would delete a sign-in limiter key of the caller's
        # own account. Reset deletes `login:*:{subject}` and the keys that match
        # `login:*:{subject}:*`, so a subject of "{email}:{ip}" names one per-IP
        # key and one that stops at a colon inside the address matches them all.
        # Compared in normalized form because the limiter's callers do not all
        # key on the same form: sign-in uses the submitted address in lower case,
        # the /auth routes use the address as the account stores it. A full-mode
        # accounts row whose address differs from the customer's (the drift that
        # `customers doctor` reports) is not compared.
        def own_login_subject?
          own = OT::Utils.normalize_email(cust&.email)
          return false if own.empty?

          named = OT::Utils.normalize_email(subject.scrub)
          named == own || named.start_with?("#{own}:") || own.start_with?("#{named}:")
        end

        def process
          @result = Onetime::Operations::RateLimit::Reset.new(
            kind: kind,
            subject: subject,
            actor: cust.extid,
          ).call

          success_data
        end

        def success_data
          {
            record: {
              kind: result.kind,
              subject: result.subject,
              cleared: result.status == :success,
            },
            details: {
              deleted: result.deleted,
              message: result.status == :success ? 'Rate limiter reset' : 'No active rate-limit state to reset',
            },
          }
        end
      end
    end
  end
end
