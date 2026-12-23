# lib/onetime/mail/sender_strategies/sendgrid_sender_strategy.rb
#
# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'
require_relative 'base_sender_strategy'

module Onetime
  module Mail
    module SenderStrategies
      # SendGridSenderStrategy - SendGrid sender domain provisioning.
      #
      # Provisions sender authentication through SendGrid's Domain
      # Authentication API (formerly "whitelabeling").
      #
      # SendGrid provides several DNS records including:
      #   - CNAME for branded links (em1234.example.com)
      #   - CNAME for DKIM signing (s1._domainkey.example.com)
      #   - TXT for SPF (if using subdomain)
      #
      # Configuration:
      #   api_key: SendGrid API key with domain authentication permissions
      #
      # API Reference:
      #   https://docs.sendgrid.com/api-reference/domain-authentication
      #
      class SendGridSenderStrategy < BaseSenderStrategy
        API_BASE_URI          = 'https://api.sendgrid.com/v3'
        DOMAIN_LIST_PAGE_SIZE = 50

        # Structured error for SendGrid API failures
        class APIError < StandardError
          attr_reader :status_code, :response_body

          def initialize(message, status_code:, response_body: nil)
            super(message)
            @status_code   = status_code
            @response_body = response_body
          end
        end

        # Provisions domain authentication via SendGrid API.
        #
        # Creates a new domain authentication entry and returns the DNS
        # records that must be configured for DKIM and branded links.
        #
        # @param mailer_config [CustomDomain::MailerConfig] Mailer configuration
        # @param credentials [Hash] Must include 'api_key'
        # @return [Hash] Provisioning result:
        #   - :success [Boolean]
        #   - :message [String]
        #   - :dns_records [Array<Hash>] Formatted DNS records
        #   - :provider_data [Hash] SendGrid-specific data (domain_id, subdomain, etc.)
        #   - :error [String, nil] Error message if failed
        #
        def provision_dns_records(mailer_config, credentials:)
          domain = extract_domain(mailer_config.from_address)

          unless domain
            return {
              success: false,
              message: 'Invalid from_address: cannot extract domain',
              dns_records: [],
              error: 'invalid_from_address',
            }
          end

          api_key = credentials['api_key']
          unless api_key && !api_key.empty?
            return {
              success: false,
              message: 'SendGrid API key is required',
              dns_records: [],
              error: 'missing_api_key',
            }
          end

          log_info "[sendgrid-sender] Provisioning sender authentication for #{domain}"

          response = post_request(
            '/whitelabel/domains',
            { domain: domain, automatic_security: true },
            api_key: api_key,
          )

          if response[:success]
            data        = response[:data]
            dns_records = build_dns_records(data)

            {
              success: true,
              message: "Domain authentication created for #{domain}",
              dns_records: dns_records,
              provider_data: {
                domain_id: data['id'],
                subdomain: data['subdomain'],
                dns: data['dns'],
                valid: data['valid'],
              },
            }
          else
            {
              success: false,
              message: response[:error] || 'SendGrid API error',
              dns_records: [],
              error: response[:error],
            }
          end
        rescue StandardError => ex
          log_error "[sendgrid-sender] Provisioning failed: #{ex.message}"
          {
            success: false,
            message: "Provisioning failed: #{ex.message}",
            dns_records: [],
            error: ex.message,
          }
        end

        # Checks verification status of domain authentication.
        #
        # Queries SendGrid to find the domain and triggers validation.
        #
        # @param mailer_config [CustomDomain::MailerConfig] Mailer configuration
        # @param credentials [Hash] Must include 'api_key'; optionally 'domain_id'
        # @return [Hash] Verification status:
        #   - :verified [Boolean, nil] Tri-state, see below
        #   - :status [String] 'verified', 'pending', 'failed', 'not_found'
        #   - :message [String]
        #   - :details [Hash, nil] Per-record validation results
        #
        # Checks provider-level verification via SendGrid /whitelabel/domains/:id/validate.
        # SendGrid validates all DNS records on its side and returns per-record results.
        # DNS propagation is checked independently by check_dns_records (inherited
        # from BaseSenderStrategy), which works with provisioned records.
        #
        # Tri-state :verified contract (shared by all sender strategies):
        #   true  - SendGrid confirms the domain is verified
        #   false - SendGrid authoritatively says it is NOT verified (records
        #           pending, or the domain authentication is absent)
        #   nil   - the answer could not be determined (missing/blank API key,
        #           SendGrid API error such as 401/5xx, transport failure).
        #           Callers must NOT treat nil as a failed check — a rotated
        #           API key must never demote a verified domain.
        def check_provider_verification_status(mailer_config, credentials:)
          domain = extract_domain(mailer_config.from_address)

          unless domain
            return {
              verified: false,
              status: 'invalid',
              message: 'Invalid from_address: cannot extract domain',
            }
          end

          api_key = credentials['api_key']
          unless api_key && !api_key.empty?
            return {
              verified: nil,
              status: 'error',
              message: 'SendGrid API key is required',
            }
          end

          log_info "[sendgrid-sender] Checking verification status for #{domain}"

          # First, find the domain ID if not provided
          domain_id = credentials['domain_id'] || find_domain_id(domain, api_key: api_key)

          unless domain_id
            return {
              verified: false,
              status: 'not_found',
              message: "Domain authentication not found for #{domain}",
            }
          end

          # Trigger validation check
          response = post_request(
            "/whitelabel/domains/#{domain_id}/validate",
            {},
            api_key: api_key,
          )

          if response[:success]
            data      = response[:data]
            results   = data['validation_results']
            # Without per-record results (none, or an empty list) only
            # SendGrid's own flag counts: false when it says so, nil when the
            # response has neither.
            all_valid = if results.nil? || results == {}
                          data['valid']
                        else
                          data['valid'] == true || all_records_valid?(results)
                        end

            {
              verified: all_valid,
              status: all_valid ? 'verified' : 'pending',
              message: all_valid ? "Domain #{domain} is verified" : 'DNS records pending verification',
              details: results,
            }
          else
            {
              verified: nil,
              status: 'error',
              message: response[:error] || 'Validation check failed',
            }
          end
        rescue StandardError => ex
          log_error "[sendgrid-sender] Verification check failed: #{ex.message}"
          {
            verified: nil,
            status: 'error',
            message: "Verification check failed: #{ex.message}",
          }
        end

        # Deletes domain authentication from SendGrid.
        #
        # @param mailer_config [CustomDomain::MailerConfig] Mailer configuration
        # @param credentials [Hash] Must include 'api_key'; optionally 'domain_id'
        # @return [Hash] Deletion result:
        #   - :outcome [Symbol] :deleted, :absent, or :failed
        #   - :deleted [Boolean] True only for an actual deletion
        #   - :message [String]
        #   - :error [String, nil] Nonempty on failure, nil otherwise
        #
        def delete_sender_identity(mailer_config, credentials:)
          domain = extract_domain(mailer_config.from_address)
          return deletion_failure('Invalid from_address: cannot extract domain') unless domain

          api_key = credentials['api_key']
          return deletion_failure('SendGrid API key is required') if api_key.to_s.strip.empty?

          log_info "[sendgrid-sender] Deleting sender authentication for #{domain}"
          domain_id = credentials['domain_id'] || find_domain_id(domain, api_key: api_key)
          return deletion_result(outcome: :absent, message: "Domain authentication not found for #{domain}") unless domain_id

          response = delete_request("/whitelabel/domains/#{domain_id}", api_key: api_key)
          if response[:success] == true
            deletion_result(outcome: :deleted, message: "Domain authentication deleted for #{domain}")
          else
            deletion_failure(response[:error])
          end
        rescue StandardError => ex
          log_error "[sendgrid-sender] Delete failed: #{ex.message}"
          deletion_failure("Delete failed: #{deletion_error_message(ex)}")
        end

        protected

        def validate_config!
          # Validation happens at call time with provided credentials
        end

        private

        def deletion_failure(message)
          message = 'Delete failed' if !message.is_a?(String) || message.strip.empty?
          deletion_result(outcome: :failed, message: message, error: message)
        end

        # Converts SendGrid DNS response to standardized format.
        #
        # SendGrid returns DNS records in this structure:
        #   {
        #     "dns": {
        #       "mail_cname": { "host": "...", "type": "cname", "data": "..." },
        #       "dkim1": { "host": "...", "type": "cname", "data": "..." },
        #       "dkim2": { "host": "...", "type": "cname", "data": "..." }
        #     }
        #   }
        #
        # @param data [Hash] SendGrid API response
        # @return [Array<Hash>] Standardized DNS records
        #
        def build_dns_records(data)
          dns     = data['dns'] || {}
          records = []

          dns.each do |key, record|
            next unless record.is_a?(Hash)

            records << {
              type: (record['type'] || 'CNAME').upcase,
              name: record['host'],
              value: record['data'],
              purpose: key, # e.g., 'mail_cname', 'dkim1', 'dkim2'
            }
          end

          records
        end

        # Checks if all validation results indicate success.
        #
        # @param validation_results [Hash] Per-record validation data
        # @return [Boolean]
        #
        def all_records_valid?(validation_results)
          return false unless validation_results.is_a?(Hash)

          validation_results.values.all? do |result|
            result.is_a?(Hash) && result['valid'] == true
          end
        end

        # Finds domain authentication ID by domain name.
        #
        # Paginates through SendGrid's domain authentication list using
        # limit/offset (see #each_domain_authentication_page) and stops at the
        # first page holding the domain.
        #
        # @param domain [String] Domain to search for
        # @param api_key [String] SendGrid API key
        # @return [Integer, nil] Domain ID or nil if not found
        # @raise [APIError] if a page could not be read
        #
        def find_domain_id(domain, api_key:)
          each_domain_authentication_page(api_key: api_key) do |domains|
            id = domain_authentication_id(domains, domain)
            return id if id
          end
          nil
        end

        # Every domain authentication on the account, for callers that resolve
        # many domains at once: one paginated walk instead of one per domain.
        # Match entries with {#domain_authentication_id}, the same comparison
        # {#find_domain_id} makes.
        #
        # @param api_key [String] SendGrid API key
        # @return [Array<Hash>] all validated entries
        # @raise [APIError] if any page is incomplete or invalid
        #
        def domain_authentications(api_key:)
          domains = []
          each_domain_authentication_page(api_key: api_key) { |page| domains.concat(page) }
          domains
        end

        # Domain names compare case-insensitively over the full name, as
        # SMTP2GO's lookup does; the returned ID is the provider's, unchanged.
        #
        # @param domains [Array<Hash>] domain authentication entries
        # @param domain [String] Domain to search for
        # @return [Integer, nil] the entry's ID, or nil when no entry matches
        #
        def domain_authentication_id(domains, domain)
          validate_domain_authentications!(domains)
          match = domains.find { |d| d['domain'].casecmp?(domain) }
          match && match['id']
        end

        def validate_domain_authentications!(domains)
          unless domains.is_a?(Array)
            raise APIError.new('Invalid domain authentication list: expected an array', status_code: nil)
          end

          domains.each do |entry|
            next if entry.is_a?(Hash) && entry['domain'].is_a?(String) &&
                    !entry['domain'].strip.empty? && entry['domain'].match?(/\A\S+\z/) &&
                    entry['id'].is_a?(Integer) && entry['id'].positive?

            raise APIError.new('Invalid domain authentication entry: domain and valid id required', status_code: nil)
          end
        end

        # Yields each page of the domain authentication list.
        #
        # The list reference documents limit/offset but no default or maximum
        # page size, so a short page does not prove the list is exhausted:
        # the offset advances by the entries actually returned and only an
        # empty page ends the walk. A page larger than the requested limit,
        # or one repeating an ID from an earlier page, means the offset did
        # not advance as requested and fails the walk instead of looping.
        # https://www.twilio.com/docs/sendgrid/api-reference/domain-authentication/list-all-authenticated-domains
        #
        # @return [Boolean] true when every page was read
        # @raise [APIError] if a request failed or returned something other than a list
        #
        def each_domain_authentication_page(api_key:)
          limit  = DOMAIN_LIST_PAGE_SIZE
          offset = 0
          seen   = Set.new

          loop do
            response = get_request(
              "/whitelabel/domains?limit=#{limit}&offset=#{offset}",
              api_key: api_key,
            )
            unless response[:success] == true
              raise APIError.new(
                response[:error] || 'Domain authentication lookup failed',
                status_code: response[:status_code],
              )
            end

            domains = response[:data]
            validate_domain_authentications!(domains)
            return true if domains.empty?

            if domains.size > limit
              raise APIError.new('Invalid domain authentication list: page exceeds the requested limit', status_code: nil)
            end

            ids = domains.map { |entry| entry['id'] }
            if ids.any? { |id| seen.include?(id) }
              raise APIError.new('Invalid domain authentication list: page repeats an earlier entry', status_code: nil)
            end

            seen.merge(ids)
            yield domains

            offset += domains.size
          end
        end

        # Makes a GET request to SendGrid API.
        #
        # @param path [String] API path (without base URI)
        # @param api_key [String] SendGrid API key
        # @return [Hash] { success: Boolean, data: Hash/Array, error: String }
        #
        def get_request(path, api_key:)
          uri  = URI("#{API_BASE_URI}#{path}")
          http = build_http_client(uri)

          request                  = Net::HTTP::Get.new(uri)
          request['Authorization'] = "Bearer #{api_key}"
          request['Content-Type']  = 'application/json'

          execute_request(http, request)
        end

        # Makes a POST request to SendGrid API.
        #
        # @param path [String] API path (without base URI)
        # @param body [Hash] Request body
        # @param api_key [String] SendGrid API key
        # @return [Hash] { success: Boolean, data: Hash, error: String }
        #
        def post_request(path, body, api_key:)
          uri  = URI("#{API_BASE_URI}#{path}")
          http = build_http_client(uri)

          request                  = Net::HTTP::Post.new(uri)
          request['Authorization'] = "Bearer #{api_key}"
          request['Content-Type']  = 'application/json'
          request.body             = body.to_json

          execute_request(http, request)
        end

        # Makes a DELETE request to SendGrid API.
        #
        # @param path [String] API path (without base URI)
        # @param api_key [String] SendGrid API key
        # @return [Hash] { success: Boolean, data: Hash, error: String }
        #
        def delete_request(path, api_key:)
          uri  = URI("#{API_BASE_URI}#{path}")
          http = build_http_client(uri)

          request                  = Net::HTTP::Delete.new(uri)
          request['Authorization'] = "Bearer #{api_key}"
          request['Content-Type']  = 'application/json'

          execute_request(http, request)
        end

        # Builds configured HTTP client.
        #
        # @param uri [URI] Request URI
        # @return [Net::HTTP]
        #
        def build_http_client(uri)
          http              = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl      = true
          http.open_timeout = 15
          http.read_timeout = 30
          http
        end

        # Executes HTTP request and parses response.
        #
        # @param http [Net::HTTP] HTTP client
        # @param request [Net::HTTPRequest] Request to execute
        # @return [Hash] { success: Boolean, data: Hash/Array, error: String }
        #
        def execute_request(http, request)
          response = http.request(request)
          code     = response.code.to_i
          body     = response.body.to_s

          # Parse JSON response (handle empty body for DELETE)
          data = body.empty? ? {} : JSON.parse(body)

          if code.between?(200, 299)
            { success: true, data: data }
          else
            error_message = extract_error_message(data) || "HTTP #{code}"
            { success: false, data: data, error: error_message, status_code: code }
          end
        rescue JSON::ParserError
          { success: false, data: {}, error: "Invalid JSON response: #{body[0, 200]}" }
        end

        # Extracts error message from SendGrid error response.
        #
        # @param data [Hash] Parsed response body
        # @return [String, nil]
        #
        def extract_error_message(data)
          return nil unless data.is_a?(Hash)

          # SendGrid error format: { "errors": [{ "message": "..." }] }
          if data['errors'].is_a?(Array) && data['errors'].first
            data['errors'].first['message']
          elsif data['error']
            data['error']
          end
        end
      end
    end
  end
end
