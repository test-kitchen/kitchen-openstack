# frozen_string_literal: true

require "digest" unless defined?(Digest)
require "securerandom" unless defined?(SecureRandom)

module Kitchen
  module Driver
    class Openstack < Kitchen::Driver::Base
      # Bind an opt-in launch to its cloud, immutable boot image and destination.
      class ImageSource
        # Canonical UUID shape for server, image and request identifiers.
        UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

        # Reserved metadata shared between Kitchen state and the Nova server.
        OWNER_KEY = "kitchen_image_source"

        # @param value [Object] untrusted state, configuration or service field
        # @return [Boolean] whether the value is a canonical UUID string
        def self.uuid?(value)
          value.is_a?(String) && UUID.match?(value)
        end

        # @param config [Kitchen::LazyHash] resolved driver options
        # @param instance [Kitchen::Instance] source instance
        def initialize(config, instance)
          @config = config
          @instance = instance
        end

        # @return [Hash] destination fixed before Nova creates the source
        # @raise [ActionFailed] unless the request is for one private Linux image
        def destination
          options = @config[:publish_image]
          unless options.is_a?(Hash) && (options.keys - %i{name project_id prepared timeout}).empty? &&
              valid_string?(options[:name]) && valid_string?(options[:project_id]) &&
              timeout.is_a?(Integer) && timeout > 0
            raise ActionFailed, "publish_image requires an exact name and project_id, with optional prepared and timeout only"
          end
          if @config[:block_device_mapping] || @instance.platform.os_type == "windows"
            raise ActionFailed, "Only image-backed Linux servers without volumes can be published"
          end
          if @config[:openstack_management_url] || @config[:disable_ssl_validation] ||
              !valid_string?(@config[:openstack_region]) || !valid_string?(@config[:openstack_auth_url])
            raise ActionFailed, "Publishing requires a region and a verified service catalogue"
          end

          { name: options[:name], project_id: options[:project_id], instance: @instance.name, cloud: cloud }
        end

        # @return [Integer] seconds to wait for Glance
        def timeout
          @config[:publish_image].fetch(:timeout, 600)
        end

        # @param state [Hash] Core's verified guest state
        # @return [Hash] recorded launch identity
        # @raise [ActionFailed] if the verification or source cannot be trusted
        def verified(state)
          unless state[:last_action] == "verify" && state[:last_attempted_action] == "verify" &&
              state[:last_error].nil? && !state[:verification_in_progress] && !state[:publication_cleanup_pending] &&
              ImageSource.uuid?(state[:instance_session_id]) && ImageSource.uuid?(state[:last_action_id]) &&
              @config[:publish_image][:prepared] == true
            raise ActionFailed, "Verify the source and explicitly confirm guest preparation before publishing"
          end

          source = owned(state)
          expected = destination
          unless source.slice(*expected.keys) == expected && ImageSource.uuid?(source[:boot_id])
            raise ActionFailed, "Publication destination or boot image changed"
          end

          source
        end

        # Also checked during cleanup, even after removing publish_image.
        # @param state [Hash] Kitchen state
        # @return [Hash] recorded identity
        # @raise [ActionFailed] if state refers to another source
        def owned(state)
          source = state[:openstack_source]
          unless source.is_a?(Hash) && source[:cloud] == cloud && source[:instance] == @instance.name &&
              ImageSource.uuid?(source[:token]) && ImageSource.uuid?(source[:server_id]) && source[:server_id] == state[:server_id]
            raise ActionFailed, "Cannot confirm Kitchen ownership of this OpenStack source"
          end

          source
        end

        # @param service [Object] Fog Compute or Glance v2 service
        # @param project [String] expected project ID
        # @return [void]
        # @raise [ActionFailed] on absent or cross-project Keystone scope
        def self.check_project!(service, project)
          tenant = service.current_tenant
          unless tenant.is_a?(Hash) && !project.to_s.empty? && tenant["id"] == project
            raise ActionFailed, "OpenStack service is not scoped to the publication project"
          end
        end

        private

        # @return [String] stable scope fingerprint without credentials
        def cloud
          keys = %i{openstack_auth_url openstack_region openstack_endpoint_type openstack_service_type openstack_management_url}
          Digest::SHA256.hexdigest(keys.map { |key| @config[key] }.to_json)
        end

        # @param value [Object] literal destination field
        # @return [Boolean] whether OpenStack can use the value verbatim
        def valid_string?(value)
          value.is_a?(String) && value.bytesize.between?(1, 255) && value == value.strip && !value.match?(/[[:cntrl:]]/)
        end
      end
    end
  end
end
