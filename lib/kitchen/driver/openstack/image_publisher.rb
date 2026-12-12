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
        # @param clock [Proc] monotonic time in seconds
        def initialize(api, receipt, source, timeout, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          @api = api
          @receipt = receipt
          @source = source
          @timeout = timeout
          @clock = clock
        end

        # @param state [Hash] Core verification state
        # @return [String] active, private Glance UUID
        # @raise [ActionFailed] if publication cannot be confirmed
        def publish(state)
          identity = @source.merge(session: state[:instance_session_id], verification: state[:last_action_id])
          if File.exist?(@receipt.path)
            @record = @receipt.read
            unless @record.slice(*identity.keys) == identity && ImageSource.uuid?(@record[:request_id]) &&
                (!@record.key?(:image_id) || ImageSource.uuid?(@record[:image_id]))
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

        # @param id [String] Nova response or first unique recovery candidate
        # @return [void]
        def remember(id)
          @record[:image_id] = id
          @receipt.write_atomically(@record)
        end

        # @return [String] the published image ID
        # @raise [ActionFailed] on timeout or an unsafe result
        def wait_for_image
          deadline = @clock.call + @timeout
          loop do
            id = @record[:image_id] || recover_id
            if id && ready?(id)
              @api.check_source!
              return id
            end

            remaining = deadline - @clock.call
            if remaining <= 0
              raise ActionFailed, "Glance image unconfirmed. Retry kitchen publish with the same source and receipt"
            end

            sleep [remaining, 2].min
          end
        end

        # Persist before GET, including when the detail view still returns 404.
        # @return [String, nil] first unique UUID after a lost Nova response
        def recover_id
          listed = @api.candidate
          return unless listed

          id = listed.fetch("id")
          remember(id)
          validate!(listed, id)
          id
        end

        # @param id [String] exact candidate UUID
        # @return [Boolean] whether the detail and list views agree
        def ready?(id)
          image = @api.image(id)
          unless image.nil?
            validate!(image, id)
            return false unless image["status"] == "active"
          end

          candidate = @api.candidate
          return false unless candidate
          raise ActionFailed, "Conflicting Glance image UUID" if candidate["id"] != id

          validate!(candidate, id)
          !image.nil? && candidate["status"] == "active"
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
          if image["status"] == "active" && !(image["size"].is_a?(Integer) && image["size"] > 0)
            raise ActionFailed, "Glance returned an active image without a disk payload"
          end
        end
      end
    end
  end
end
