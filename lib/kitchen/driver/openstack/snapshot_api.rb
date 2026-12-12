# frozen_string_literal: true

require "uri" unless defined?(URI)

module Kitchen
  module Driver
    class Openstack < Kitchen::Driver::Base
      # Raw Fog responses retain Nova's attachment extension and Glance properties.
      class SnapshotApi
        # Fog 1.1.5 has no image schema request. Use its authenticated request
        # method on this connection only. Before Glance 2.5 private images
        # could have members, so visibility alone would not prove privacy.
        module GlanceSchema
          # @return [Hash] image properties advertised by Glance
          def image_properties
            response = request(method: "GET", path: "schemas/image", expects: [200])
            response.body.fetch("properties")
          end
        end

        # @param compute [Object] Fog Nova service
        # @param glance [Object] Fog Image v2 service
        # @param source [Hash] launch identity
        def initialize(compute, glance, source)
          @compute = compute
          @glance = glance
          @source = source
          ImageSource.check_project!(compute, source[:project_id])
          ImageSource.check_project!(glance, source[:project_id])
          properties = glance.image_properties
          @supports_hidden = properties.key?("os_hidden")
          choices = properties.dig("visibility", "enum")
          unless choices.is_a?(Array) && choices.include?("private") && choices.include?("shared")
            raise ActionFailed, "Glance must distinguish private from shared images (v2.5 or newer)"
          end
        end

        # @return [void]
        # @raise [ActionFailed] when the live source differs from the verified guest
        def check_source!
          boot = @glance.get_image_by_id(@source[:boot_id]).body
          unless boot.is_a?(Hash) && boot["id"] == @source[:boot_id] && boot["os_type"] == "linux"
            raise ActionFailed, "Glance must identify the original boot image as Linux"
          end

          response = @compute.get_server_details(@source[:server_id])
          server = response.body["server"]
          unless response.status == 200 && server.is_a?(Hash) && server["id"] == @source[:server_id] &&
              server["tenant_id"] == @source[:project_id] && server["metadata"].is_a?(Hash) &&
              server["metadata"][ImageSource::OWNER_KEY] == @source[:token]
            raise ActionFailed, "Nova source ownership mismatch"
          end
          unless server["image"].is_a?(Hash) && server["image"]["id"] == @source[:boot_id] &&
              server["os-extended-volumes:volumes_attached"] == []
            raise ActionFailed, "Cannot confirm image boot and absence of attached volumes"
          end
          unless server["status"] == "SHUTOFF" && server["OS-EXT-STS:power_state"] == 4 &&
              server.fetch("OS-EXT-STS:task_state", :unknown).nil?
            raise ActionFailed, "Wait for a stopped and idle Nova source before publishing"
          end
        end

        # A second page is ambiguous. Never follow a URL supplied by Glance.
        # @return [String, nil] sole candidate UUID, or nil if none is visible
        # @raise [ActionFailed] for ambiguous responses
        def candidate
          filters = { name: @source[:name], owner: @source[:project_id], visibility: "all", limit: 2 }
          if @supports_hidden
            hidden = @glance.list_images(filters.merge(os_hidden: "true")).body
            unless hidden["images"] == [] && !hidden["next"]
              raise ActionFailed, "Hidden Glance destination already exists"
            end
          end
          result = @glance.list_images(filters).body
          images = result["images"]
          unless images.is_a?(Array) && images.size <= 1 && !result["next"]
            raise ActionFailed, "Ambiguous Glance destination"
          end
          return if images.empty?

          image = images.first
          unless image.is_a?(Hash) && ImageSource::UUID.match?(image["id"]) &&
              image["name"] == @source[:name] && image["owner"] == @source[:project_id]
            raise ActionFailed, "Unexpected Glance destination"
          end

          image["id"]
        end

        # @param id [String] exact UUID
        # @return [Hash, nil] image data or nil during propagation
        def image(id)
          @glance.get_image_by_id(id).body
        rescue Fog::OpenStack::Image::NotFound
          nil
        end

        # Fog's create_image assumes a Location header and queries Nova images.
        # Use the action directly to preserve both sides of microversion 2.45.
        # @param request_id [String] durable request marker
        # @return [String] exact Glance UUID
        # @raise [ActionFailed] when Nova's response cannot be trusted
        def create(request_id)
          action = { "name" => @source[:name], "metadata" => { "kitchen_request" => request_id } }
          response = @compute.server_action(@source[:server_id], { "createImage" => action }, [202])
          location = response.headers["Location"]
          if location && response.body.to_s.empty?
            uri = URI.parse(location)
            id = uri.path[%r{/images/([^/]+)\z}, 1] if uri.is_a?(URI::HTTP) && uri.host && !uri.query && !uri.fragment
          elsif !location && response.body.is_a?(Hash)
            id = response.body["image_id"]
          end
          return id if ImageSource::UUID.match?(id)

          raise ActionFailed, "Nova returned no unambiguous image UUID. Retry publish to reconcile"
        rescue URI::InvalidURIError
          raise ActionFailed, "Invalid Nova image location. Retry publish to reconcile"
        end
      end
    end
  end
end
