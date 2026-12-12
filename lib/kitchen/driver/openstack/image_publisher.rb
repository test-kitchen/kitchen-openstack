# frozen_string_literal: true

module Kitchen
  module Driver
    class Openstack < Kitchen::Driver::Base
      # The Core publication lock spans this transaction. Nova has no idempotency
      # key, so a recorded attempt only ever reconciles, even after a crash.
      class ImagePublisher
        # @param api [SnapshotApi] project-scoped services
        # @param receipt [Kitchen::StateFile] separate from transient guest state
        # @param source [Hash] launch identity
        # @param timeout [Integer] polling timeout in seconds
        def initialize(api, receipt, source, timeout)
          @api = api
          @receipt = receipt
          @source = source
          @timeout = timeout
        end

        # @param state [Hash] Core verification state
        # @return [String] active, private Glance UUID
        # @raise [ActionFailed] if publication cannot be confirmed
        def publish(state)
          identity = @source.merge(session: state[:instance_session_id], verification: state[:last_action_id])
          if File.exist?(@receipt.path)
            @record = @receipt.read
            unless @record.slice(*identity.keys) == identity && ImageSource::UUID.match?(@record[:request_id]) &&
                (!@record.key?(:image_id) || ImageSource::UUID.match?(@record[:image_id]))
              raise ActionFailed, "Publication receipt does not match this verified source"
            end
          else
            raise ActionFailed, "Glance destination already exists" if @api.candidate

            @api.check_source!
            @record = identity.merge(request_id: SecureRandom.uuid)
            @receipt.write_atomically(@record)
            remember(@api.create(@record[:request_id]))
          end

          wait_for_image
        end

        private

        # @param id [String] Nova response or verified recovered UUID
        # @return [void]
        def remember(id)
          @record[:image_id] = id
          @receipt.write_atomically(@record)
        end

        # @return [String] the published image ID
        # @raise [ActionFailed] on timeout or an unsafe result
        def wait_for_image
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
          loop do
            id = @record[:image_id] || @api.candidate
            if id && ready?(id)
              @api.check_source!
              return id
            end

            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining <= 0
              raise ActionFailed, "Glance image unconfirmed. Retry kitchen publish with the same source and receipt"
            end

            sleep [remaining, 2].min
          end
        end

        # @param id [String] exact candidate UUID
        # @return [Boolean] whether the detail and list views agree
        def ready?(id)
          image = @api.image(id)
          return false unless image

          validate!(image, id)
          remember(id) unless @record[:image_id]
          return false unless image["status"] == "active"

          unless image["size"].is_a?(Integer) && image["size"] > 0
            raise ActionFailed, "Glance returned an active image without a disk payload"
          end

          candidate = @api.candidate
          raise ActionFailed, "Conflicting Glance image UUID" if candidate && candidate != id

          candidate == id
        end

        # @param image [Hash] full Glance v2 image
        # @param id [String] requested UUID
        # @return [void]
        # @raise [ActionFailed] on foreign ownership, unsafe visibility or failed upload
        def validate!(image, id)
          unless image.is_a?(Hash) && image["id"] == id && image["name"] == @source[:name] &&
              image["owner"] == @source[:project_id] && image["visibility"] == "private" &&
              image["instance_uuid"] == @source[:server_id] && image["image_type"] == "snapshot" &&
              image["kitchen_request"] == @record[:request_id] && !image.key?("block_device_mapping") &&
              image.fetch("os_type", "linux") == "linux" && image.fetch("os_hidden", false) == false
            raise ActionFailed, "Cannot confirm private Glance snapshot identity and ownership"
          end
          unless %w{queued saving active}.include?(image["status"])
            raise ActionFailed, "Glance image failed or has an unsupported status"
          end
        end
      end
    end
  end
end
