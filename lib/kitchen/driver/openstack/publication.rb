# frozen_string_literal: true

require_relative "image_source"
require_relative "source_server"
require_relative "snapshot_api"
require_relative "image_publisher"

module Kitchen
  module Driver
    class Openstack < Kitchen::Driver::Base
      # Core checks respond_to?(:publish) before starting a destructive build.
      # Only advertise this hook on explicitly configured, supported instances.
      module Publication
        # @param state [Hash] passed under Core's publication lock
        # @return [String] reusable Glance UUID
        # @raise [ActionFailed] if the image cannot be published safely
        def publish(state)
          policy = ImageSource.new(config, instance)
          source = policy.verified(state)
          root = File.dirname(instance.state_path, 2)
          receipt = Kitchen::StateFile.new(root, "openstack/#{source[:server_id]}")
          options = openstack_server.except(:openstack_service_type, :openstack_service_name)
          options[:openstack_endpoint_type] ||= "public"
          glance = Fog::OpenStack::Image::V2.new(options).extend(SnapshotApi::GlanceSchema)
          api = SnapshotApi.new(compute, glance, source)
          id = ImagePublisher.new(api, receipt, source, policy.timeout).publish(state)
          info "Private Glance image ready. Set image_id: #{id}"
          id
        rescue ActionFailed
          raise
        rescue ::StandardError => e
          # Service exceptions can contain request credentials and response bodies.
          raise ActionFailed, "OpenStack publication unconfirmed (#{e.class}). Preserve the source and receipt for retry", cause: nil
        end
      end
    end
  end
end
