# frozen_string_literal: true

require "time" unless defined?(Time.iso8601)

module Kitchen
  module Driver
    class Openstack < Kitchen::Driver::Base
      # Read the raw Nova response. Fog's servers.get loses both HTTP 203 and
      # the difference between an incomplete HTTP 200 and a missing server.
      class SourceServer
        # @param compute [Object] Fog Nova service
        # @param source [Hash] recorded launch identity
        def initialize(compute, source)
          @compute = compute
          @source = source
          ImageSource.check_project!(compute, source[:project_id])
        end

        # @return [String] Nova's exact launch timestamp, captured before verification
        # @raise [ActionFailed] if this is not the guest Kitchen just started
        def launch_time
          server = details
          unless server["status"] == "ACTIVE" && valid_launch_time?(server["OS-SRV-USG:launched_at"])
            raise ActionFailed, "Nova did not confirm the source launch time"
          end

          check_disk!(server)
          server["OS-SRV-USG:launched_at"]
        end

        # @return [void]
        # @raise [ActionFailed] unless the original guest is stopped and idle
        def check_stopped!
          server = details
          check_disk!(server)
          unless valid_launch_time?(@source[:launched_at]) && server["status"] == "SHUTOFF" &&
              server["OS-EXT-STS:power_state"] == 4 && server.fetch("OS-EXT-STS:task_state", :unknown).nil?
            raise ActionFailed, "Wait for the original launch to be stopped and idle before publishing"
          end
        end

        # @return [Fog::OpenStack::Compute::Server, nil] owned server or a confirmed 404
        def for_cleanup
          server = details(allow_absent: true)
          return unless server

          # Failed creates can need cleanup before the first launch completes.
          unless @source[:launch_pending] == true || valid_launch_time?(@source[:launched_at])
            raise ActionFailed, "Missing local Nova launch time"
          end

          @compute.servers.new(server)
        end

        private

        # @param allow_absent [Boolean] allow a 404 during cleanup only
        # @return [Hash, nil] authoritative server details or confirmed absence
        # @raise [ActionFailed] on incomplete, non-authoritative or changed identity
        def details(allow_absent: false)
          begin
            response = @compute.get_server_details(@source[:server_id])
          rescue Fog::OpenStack::Compute::NotFound
            return if allow_absent

            raise ActionFailed, "Nova source is missing"
          end

          server = response.body["server"] if response.body.is_a?(Hash)
          unless response.status == 200 && server.is_a?(Hash) && server["id"] == @source[:server_id] &&
              server["tenant_id"] == @source[:project_id] && server["metadata"].is_a?(Hash) &&
              server["metadata"][ImageSource::OWNER_KEY] == @source[:token]
            raise ActionFailed, "Cannot confirm Nova source ownership"
          end
          if @source.key?(:launched_at) && server["OS-SRV-USG:launched_at"] != @source[:launched_at]
            raise ActionFailed, "Nova source launch changed or is missing"
          end

          server
        end

        # @param timestamp [Object] Nova's OS-SRV-USG:launched_at value
        # @return [Boolean] whether the launch time is present and parseable
        def valid_launch_time?(timestamp)
          timestamp.is_a?(String) && !!Time.iso8601(timestamp)
        rescue ArgumentError
          false
        end

        # @param server [Hash] Nova server details
        # @return [void]
        # @raise [ActionFailed] when the boot image or attachment list cannot be confirmed
        def check_disk!(server)
          unless server["image"].is_a?(Hash) && server["image"]["id"] == @source[:boot_id] &&
              server["os-extended-volumes:volumes_attached"] == []
            raise ActionFailed, "Cannot confirm image boot and absence of attached volumes"
          end
        end
      end
    end
  end
end
