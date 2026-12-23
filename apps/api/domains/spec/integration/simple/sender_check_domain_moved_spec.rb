# apps/api/domains/spec/integration/simple/sender_check_domain_moved_spec.rb
#
# frozen_string_literal: true

# The sender checks and the rollback of a check request, for a domain moved
# to another organization or removed while they run.
#
# They write the MailerConfig, which has its own key. Like the config
# handlers (see domain_config_removed_spec.rb) they write only while the
# domain they loaded is still stored for the same organization. A check
# whose write is refused drops its result. A definite no is the exception.

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')
require 'onetime/operations/domains/transfer'
require 'onetime/operations/validate_sender_domain'
require 'onetime/jobs/publisher'
require 'onetime/jobs/workers/dns_record_check_worker'
require 'onetime/jobs/workers/domain_validation_worker'
require 'onetime/mail/sender_strategies'

RSpec.describe 'Sender checks for a domain moved or removed while they run', type: :integration do
  include Rack::Test::Methods
  include CsrfTestHelpers

  def app
    @rack_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    Onetime.boot! :test
  end

  let(:test_run_id) { SecureRandom.hex(8) }
  let(:test_password) { 'Test123!@#' }
  let(:model) { Onetime::CustomDomain::MailerConfig }
  let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }

  let!(:owner) do
    Onetime::Customer.new(email: "sender-moved-#{test_run_id}@test.local").tap do |customer|
      customer.update_passphrase(test_password)
      customer.verified = 'true'
      customer.role     = 'customer'
      customer.save
    end
  end

  let!(:organization) do
    Onetime::Organization.create!("Sender Moved Org #{test_run_id}", owner, "contact-#{test_run_id}@test.local")
  end

  let!(:destination) do
    Onetime::Organization.new(display_name: "Sender Destination Org #{test_run_id}").tap(&:save)
  end

  let!(:domain) { Onetime::CustomDomain.create!("sender-#{test_run_id}.example.com", organization.objid) }

  let(:records_match) { true }
  let(:records) { [{ 'type' => 'TXT', 'name' => 'a.example.com', 'value' => 'token', 'value_matches' => records_match, 'error' => nil }] }

  let(:validated_record) { { type: 'TXT', host: 'a.example.com', verified: records_match } }

  # What happens while the check asks DNS.
  let(:meanwhile) { -> {} }

  before do
    model.create!(
      domain_id: domain.identifier,
      provider: 'lettermint',
      from_address: 'noreply@example.com',
      verification_status: 'pending',
    )
    model.update_for_domain!(domain.identifier) do |config|
      config.dns_check_status      = lifecycle::QUEUED
      config.provider_check_status = lifecycle::QUEUED
    end
    stored.dns_records.value = [{ 'type' => 'TXT', 'name' => 'a.example.com', 'value' => 'token' }]

    strategy = double('SenderStrategy')
    allow(strategy).to receive(:check_dns_records) do
      meanwhile.call
      { records: records, checked_at: Time.now }
    end
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).and_return(strategy)
    # No provider credentials: the provider check takes the DNS answer.
    allow(Onetime::Mail::Mailer).to receive(:provider_credentials).and_return({})

    validation = instance_double(Onetime::Operations::ValidateSenderDomain)
    allow(validation).to receive(:call) do
      meanwhile.call
      Onetime::Operations::ValidateSenderDomain::Result.new(
        domain: 'example.com',
        provider: 'lettermint',
        dns_records: [validated_record],
        all_verified: validated_record[:verified],
        verification_status: validated_record[:verified] ? 'verified' : 'failed',
        verified_at: validated_record[:verified] ? Time.now : nil,
        persisted: false,
        error: nil,
        rate_limit: nil,
      )
    end
    allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(validation)
  end

  # The domain goes first: an organization that lists a domain refuses
  # removal.
  after do
    Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy!
    model.delete_for_domain!(domain.identifier)
    [destination, organization].each do |org|
      org.domains.delete!
      org.destroy!
    end
    owner.destroy!
  end

  def stored = model.find_by_domain_id(domain.identifier)

  # As another process does it: on a connection of its own.
  def move_domain
    Fiber.new(storage: {}) do
      Onetime::Operations::Domains::Transfer.new(
        domain: Onetime::CustomDomain.find_by_identifier(domain.identifier),
        to_org: destination,
        actor: 'spec',
        dry_run: false,
      ).call
    end.resume
  end

  def remove_domain
    Fiber.new(storage: {}) { Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy! }.resume
  end

  def deliver(worker_class, redelivered: false)
    delivery = Struct.new(:delivery_tag, :routing_key, :redelivered).new(1, worker_class::QUEUE_NAME, redelivered)
    delivery.define_singleton_method(:redelivered?) { redelivered }
    message_id = SecureRandom.uuid
    if redelivered
      base_worker = Onetime::Jobs::Workers::BaseWorker
      Familia.dbclient.set(
        Onetime::Jobs::QueueConfig.processing_claim_key(message_id),
        "#{base_worker::CLAIM_PROCESSING}:#{base_worker::MAX_LEASE_TAKEOVERS}",
        ex: 600,
      )
    end
    worker = worker_class.new
    allow(Onetime::Utils::RetryHelper).to receive(:sleep) # no delay between attempts
    worker.work_with_params(
      { domain_id: domain.identifier }.to_json, delivery, Struct.new(:message_id, :headers).new(message_id, nil)
    )
  end

  def leftover_keys
    Familia.dbclient.keys("*#{domain.identifier}*").grep(/mailer/)
  end

  checks = {
    'the DNS record check' => {
      fields: [:dns_check_status, :dns_verified],
      message: ->(spec) { spec.deliver(Onetime::Jobs::Workers::DnsRecordCheckWorker) },
      inline: ->(spec) { Onetime::Jobs::Publisher.enqueue_dns_record_check(spec.domain.identifier) },
    },
    'the provider check' => {
      fields: [:provider_check_status, :provider_verified],
      message: ->(spec) { spec.deliver(Onetime::Jobs::Workers::DomainValidationWorker) },
      inline: ->(spec) { Onetime::Jobs::Publisher.enqueue_domain_validation(spec.domain.identifier) },
    },
  }

  checks.each do |name, check|
    { 'in its worker' => :message, 'inline, with jobs disabled' => :inline }.each do |place, run|
      describe "#{name}, #{place}" do
        let(:status_field) { check[:fields].first }
        let(:outcome) { stored.parse_boolean_field(stored.public_send(check[:fields].last)) }

        it 'records its result for a stored domain (control)', :aggregate_failures do
          check[run].call(self)

          expect(stored.public_send(status_field)).to eq(lifecycle::COMPLETED)
          expect(outcome).to be(true)
        end

        context 'when the domain moves to another organization meanwhile' do
          let(:meanwhile) { -> { move_domain } }

          it 'drops its result', :aggregate_failures do
            expect(check[run].call(self)).to eq(run == :message ? :ack : true)

            expect(stored.public_send(status_field)).not_to eq(lifecycle::COMPLETED)
            expect(outcome).to be_nil
            expect(stored.verification_status).to eq('pending')
            expect(stored.dns_check_results.value.to_a).to be_empty
          end
        end

        # The move or the removal does not verify or demote it: the check
        # reads as in progress until it is run again.
        context 'when the sender was verified before' do
          before { model.update_for_domain!(domain.identifier) { |config| config.verification_status = 'verified' } }

          def state = [stored.verification_status, lifecycle.active?(stored.public_send(status_field)), outcome]

          context 'when the domain moves and the check passed' do
            let(:meanwhile) { -> { move_domain } }

            it 'stays verified, with the check in progress' do
              check[run].call(self)

              expect(state).to eq(['verified', true, nil])
            end
          end

          context 'when the domain moves and the check got no answer' do
            let(:meanwhile) { -> { move_domain } }
            let(:records) { [{ 'type' => 'TXT', 'name' => 'a.example.com', 'value_matches' => false, 'error' => 'timeout' }] }
            let(:validated_record) { { type: 'TXT', host: 'a.example.com', verified: false, error_type: 'timeout' } }

            it 'stays verified, with the check in progress' do
              check[run].call(self)

              expect(state).to eq(['verified', true, nil])
            end
          end

          it 'stays verified, with the check queued, when the domain is not stored' do
            Familia.dbclient.del(domain.dbkey)
            check[run].call(self)

            expect(state).to eq(['verified', true, nil])
          end
        end

        # The one result that is recorded after a move: dropped, it would
        # leave a sender in use whose records are known to be wrong.
        context 'when the domain of a verified sender moves and the answer is a definite no' do
          let(:meanwhile) { -> { move_domain } }
          let(:records_match) { false }

          before { model.update_for_domain!(domain.identifier) { |config| config.verification_status = 'verified' } }

          it 'demotes the sender', :aggregate_failures do
            check[run].call(self)

            expect(stored.verification_status).not_to eq('verified')
            expect(outcome).to be(false)
          end
        end

        context 'when the check ends with an error after the move' do
          let(:meanwhile) do
            moved = false
            -> {
              move_domain unless moved
              moved = true
              raise 'check broke'
            }
          end

          it 'does not mark the check failed' do
            begin
              check[run].call(self)
            rescue RuntimeError => ex
              raise unless ex.message == 'check broke'
            end

            expect([stored.public_send(status_field), stored.last_error.to_s]).not_to include(lifecycle::FAILED, 'check broke')
          end
        end

        context 'when the domain is removed meanwhile' do
          let(:meanwhile) { -> { remove_domain } }

          it 'stores nothing for it', :aggregate_failures do
            expect(check[run].call(self)).to eq(run == :message ? :ack : true)

            expect(stored).to be_nil
            expect(leftover_keys).to be_empty
          end

          context 'with a definite no' do
            let(:records_match) { false }

            it 'stores nothing for it', :aggregate_failures do
              check[run].call(self)

              expect(stored).to be_nil
              expect(leftover_keys).to be_empty
            end
          end
        end

        it 'does not run for a config whose domain is not stored', :aggregate_failures do
          Familia.dbclient.del(domain.dbkey)

          expect(check[run].call(self)).to eq(run == :message ? :ack : true)
          expect(stored.public_send(status_field)).to eq(lifecycle::QUEUED)
        end
      end
    end
  end

  # The DNS validation is part of the provider check. Its definite no counts
  # after a move too, also when the provider says verified.
  describe 'when only the DNS validation found a definite no after the move' do
    let(:meanwhile) { -> { move_domain } }
    let(:records_match) { false }

    before do
      model.update_for_domain!(domain.identifier) do |config|
        config.verification_status = 'verified'
        config.dns_check_status    = lifecycle::COMPLETED
      end
      allow(Onetime::Mail::ProviderRegistry).to receive(:missing_required_credentials).and_return([])
      allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).and_return(
        double('SenderStrategy', check_provider_verification_status: { verified: true, status: 'verified', message: 'ok' }),
      )
    end

    it 'demotes a verified sender inline, with no DNS record check alongside' do
      model.update_for_domain!(domain.identifier) { |config| config.dns_check_status = nil }

      Onetime::Jobs::Publisher.enqueue_domain_validation(domain.identifier)

      expect(stored.verification_status).to eq('failed')
    end

    it 'demotes a verified sender in the worker, and does not store the pass of the provider', :aggregate_failures do
      deliver(Onetime::Jobs::Workers::DomainValidationWorker)

      expect(stored.verification_status).not_to eq('verified')
      expect(stored.parse_boolean_field(stored.provider_verified)).to be_nil
    end
  end

  # Without RabbitMQ a request runs the DNS record check and then the domain
  # validation. The second one loads the domain again, so it writes after a
  # move, beside a DNS record check that left no result.
  describe 'when the domain moves during the DNS record check of an inline request' do
    let(:moves) { [] }
    let(:meanwhile) { -> { moves << move_domain if moves.empty? } }
    let(:provider_answer) { { verified: nil, status: 'error', message: 'HTTP 503' } }

    before do
      allow(Onetime::Mail::ProviderRegistry).to receive(:missing_required_credentials).and_return([])
      allow(Onetime::Mail::SenderStrategies.for_provider('lettermint')).to receive(:check_provider_verification_status)
        .and_return(provider_answer)
    end

    def request_inline
      Onetime::Jobs::Publisher.enqueue_dns_record_check(domain.identifier)
      Onetime::Jobs::Publisher.enqueue_domain_validation(domain.identifier)
      expect(moves.size).to eq(1)
      stored.verification_status
    end

    it 'does not verify a sender that was never verified when the provider gives no answer' do
      expect(request_inline).to eq('failed')
    end

    it 'keeps a verified sender verified' do
      model.update_for_domain!(domain.identifier) { |config| config.verification_status = 'verified' }

      expect(request_inline).to eq('verified')
    end

    context 'when the DNS record check got no answer and the provider says verified' do
      let(:records) { [{ 'type' => 'TXT', 'name' => 'a.example.com', 'value_matches' => false, 'error' => 'timeout' }] }
      let(:provider_answer) { { verified: true, status: 'verified', message: 'ok' } }

      it 'does not verify a sender that was never verified' do
        expect(request_inline).to eq('failed')
      end
    end
  end

  # The write that closes the check stores the definite no when its own write
  # failed. It is made after a move too.
  describe 'when the write of a definite no fails after the move' do
    let(:records_match) { false }
    let(:moves) { [] }
    let(:meanwhile) { -> { moves << move_domain if moves.empty? } }

    # Raises for the given writes of the check. The first one marks it as
    # processing.
    def fail_writes(*numbers)
      writes = 0
      nested = false
      allow(model).to receive(:record_job_result!).and_wrap_original do |original, *args, **options, &block|
        next original.call(*args, **options, &block) if nested # record_job_result! calls itself

        writes += 1
        raise Familia::OptimisticLockError, 'changed during 3 attempts' if numbers.include?(writes)

        begin
          nested = true
          original.call(*args, **options, &block)
        ensure
          nested = false
        end
      end
    end

    before { model.update_for_domain!(domain.identifier) { |config| config.verification_status = 'verified' } }

    {
      'the DNS record check' => [Onetime::Jobs::Workers::DnsRecordCheckWorker, [2]],
      'the provider check' => [Onetime::Jobs::Workers::DomainValidationWorker, [2]],
      'the provider check, when its second write fails too' => [Onetime::Jobs::Workers::DomainValidationWorker, [2, 3]],
    }.each do |name, (worker_class, failed_writes)|
      it "demotes a verified sender in #{name}" do
        fail_writes(*failed_writes)
        deliver(worker_class)

        expect(moves.size).to eq(1)
        expect(stored.verification_status).not_to eq('verified')
      end
    end

    context 'when only the provider said no' do
      let(:records_match) { true }

      before do
        allow(Onetime::Mail::ProviderRegistry).to receive(:missing_required_credentials).and_return([])
        allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).and_return(
          double('SenderStrategy', check_provider_verification_status: { verified: false, status: 'not_found', message: 'not found' }),
        )
      end

      [[2], [2, 3]].each do |failed_writes|
        it "demotes a verified sender after #{failed_writes.size} failed write(s)" do
          fail_writes(*failed_writes)
          deliver(Onetime::Jobs::Workers::DomainValidationWorker)

          expect(moves.size).to eq(1)
          expect(stored.verification_status).not_to eq('verified')
        end
      end
    end
  end

  # The refused message has no copy of the domain from an earlier read, so
  # only a removed domain is told apart.
  [Onetime::Jobs::Workers::DnsRecordCheckWorker, Onetime::Jobs::Workers::DomainValidationWorker].each do |worker_class|
    it "leaves the check alone when #{worker_class.name.split('::').last} is refused a message of a domain that is not stored" do
      Familia.dbclient.del(domain.dbkey)

      expect(deliver(worker_class, redelivered: true)).to eq(:reject)
      expect([stored.dns_check_status, stored.provider_check_status]).to eq([lifecycle::QUEUED, lifecycle::QUEUED])
    end
  end

  describe 'the rollback of a check request' do
    before do
      conf             = OT.conf.dup
      features         = conf['features'] || {}
      conf['features'] = features.merge(
        'organizations' => (features['organizations'] || {}).merge('custom_mail_enabled' => true),
      )
      allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))

      model.update_for_domain!(domain.identifier) do |config|
        config.dns_check_status      = lifecycle::COMPLETED
        config.provider_check_status = lifecycle::COMPLETED
        config.verification_status   = 'failed'
      end

      reset_csrf_token
      csrf_post '/auth/login', { login: owner.email, password: test_password }
      reset_csrf_token

      allow(Onetime::Jobs::Publisher).to receive(:enqueue_dns_record_check) do
        meanwhile.call
        raise Onetime::Problem, 'broker down'
      end
    end

    def statuses = [stored.dns_check_status, stored.provider_check_status, stored.verification_status]

    def request_check
      csrf_post "/api/domains/#{domain.extid}/email-config/validate"
      last_response
    end

    it 'restores the record of a stored domain (control)' do
      request_check

      expect(statuses).to eq([lifecycle::COMPLETED, lifecycle::COMPLETED, 'failed'])
    end

    context 'when the domain moved to another organization meanwhile' do
      let(:meanwhile) { -> { move_domain } }

      it 'writes nothing, and the reply is still the one for the failed enqueue', :aggregate_failures do
        response = request_check

        expect(statuses).to eq([lifecycle::QUEUED, lifecycle::QUEUED, 'pending'])
        expect(response.status).to eq(500)
      end
    end

    # A check requested by the organization that had the domain before ends
    # after this request's reset. The provider said verified, but the DNS
    # validation found a record missing, and only the status is written for
    # that.
    context 'when a check from before a move found a definite no meanwhile' do
      let(:meanwhile) do
        -> {
          earlier_copy        = Onetime::CustomDomain.find_by_identifier(domain.identifier)
          earlier_copy.org_id = destination.objid
          Onetime::Models::Features::GuardedConfigWrites.for_domain(earlier_copy) do
            Onetime::Operations::CheckProviderVerification.new(
              mailer_config: stored, dns_outcome: false, domain_id: domain.identifier,
            ).call
          end
        }
      end

      before do
        allow(Onetime::Mail::ProviderRegistry).to receive(:missing_required_credentials).and_return([])
        allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).and_return(
          double('SenderStrategy', check_provider_verification_status: { verified: true, status: 'verified', message: 'ok' }),
        )
        model.update_for_domain!(domain.identifier) do |config|
          config.dns_verified          = true
          config.provider_check_status = lifecycle::PROCESSING
          config.verification_status   = 'verified'
        end
      end

      it 'does not put the verified status back' do
        request_check

        expect(statuses).to eq([lifecycle::COMPLETED, lifecycle::FAILED, 'failed'])
      end
    end
  end
end
