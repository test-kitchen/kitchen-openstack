# frozen_string_literal: true

RSpec.describe Kitchen::Driver::Openstack::SnapshotApi do
  let(:source) do
    { server_id: SecureRandom.uuid, boot_id: SecureRandom.uuid, token: SecureRandom.uuid,
      name: "linux-release", project_id: "project", launched_at: "2026-12-10T01:01:01.000000" }
  end
  let(:scope) { { "id" => "project" } }
  let(:compute) { double("Nova", current_tenant: scope) }
  let(:properties) { { "visibility" => { "enum" => %w{private public shared community} } } }
  let(:glance) { double("Glance", current_tenant: scope, image_properties: properties) }
  let(:api) { described_class.new(compute, glance, source) }
  let(:id) { SecureRandom.uuid }
  let(:request_id) { SecureRandom.uuid }
  let(:location) { "https://glance.example/v2/images/#{id}" }
  let(:server) do
    {
      "id" => source[:server_id], "tenant_id" => "project",
      "OS-SRV-USG:launched_at" => source[:launched_at],
      "metadata" => { "kitchen_image_source" => source[:token] },
      "status" => "SHUTOFF", "OS-EXT-STS:power_state" => 4, "OS-EXT-STS:task_state" => nil,
      "image" => { "id" => source[:boot_id] }, "os-extended-volumes:volumes_attached" => [],
    }
  end

  def response(body, status = 200, headers = {})
    Excon::Response.new(body: body, headers: headers, status: status)
  end

  describe "#create" do
    before do
      action = { "createImage" => { "name" => source[:name], "metadata" => { "kitchen_request" => request_id } } }
      expect(compute).to receive(:server_action).with(source[:server_id], action, [202]).and_return(result)
    end

    context "before 2.45" do
      let(:result) { response("", 202, "Location" => location) }

      it "extracts the UUID without following the Location" do
        expect(api.create(request_id)).to eq(id)
      end
    end

    context "from 2.45" do
      let(:result) { response({ "image_id" => id }, 202) }

      it "uses the body UUID" do
        expect(api.create(request_id)).to eq(id)
      end
    end

    [[:conflict, { "image_id" => SecureRandom.uuid }], [:missing, ""], [:invalid, { "image_id" => "../foo" }],
     [:path, ""], [:query, ""]].each do |kind, body|
      context "with a #{kind} response" do
        let(:result) do
          headers = case kind
                    when :conflict then { "Location" => location }
                    when :path then { "Location" => "https://example.org/servers/#{id}" }
                    when :query then { "Location" => "https://example.org/?redirect=/images/#{id}" }
                    else {}
                    end
          response(body, 202, headers)
        end

        it "rejects the result" do
          expect { api.create(request_id) }.to raise_error(Kitchen::ActionFailed)
        end
      end
    end
  end

  describe "#check_source!" do
    let(:boot) { { "id" => source[:boot_id], "os_type" => "linux" } }

    before do
      allow(glance).to receive(:get_image_by_id).with(source[:boot_id]).and_return(response(boot))
      allow(compute).to receive(:get_server_details).with(source[:server_id]).and_return(response({ "server" => server }))
    end

    it "accepts an owned, stopped Linux guest with an explicit empty attachment list" do
      expect { api.check_source! }.not_to raise_error
    end

    {
      "id" => SecureRandom.uuid, "tenant_id" => "different", "metadata" => {},
      "status" => "ACTIVE", "OS-EXT-STS:power_state" => 1, "OS-EXT-STS:task_state" => "rebuilding",
      "image" => "", "os-extended-volumes:volumes_attached" => [{ "id" => SecureRandom.uuid }],
    }.each do |key, value|
      it "fails closed for missing or unsafe #{key}" do
        server.delete(key)
        expect { api.check_source! }.to raise_error(Kitchen::ActionFailed)
        server[key] = value
        expect { api.check_source! }.to raise_error(Kitchen::ActionFailed)
      end
    end

    it "rejects a rebuilt source with a different boot image" do
      server["image"]["id"] = SecureRandom.uuid
      expect { api.check_source! }.to raise_error(Kitchen::ActionFailed)
    end

    it "requires evidence of Linux" do
      boot.delete("os_type")
      expect { api.check_source! }.to raise_error(Kitchen::ActionFailed)
      boot["os_type"] = "windows"
      expect { api.check_source! }.to raise_error(Kitchen::ActionFailed)
    end
  end

  it "requires exact authenticated project scopes for both services" do
    allow(compute).to receive(:current_tenant).and_return(nil, scope)
    allow(glance).to receive(:current_tenant).and_return({ "id" => "other" })
    2.times { expect { api }.to raise_error(Kitchen::ActionFailed, /project/) }
  end

  it "requires Glance to distinguish shared and private images" do
    properties["visibility"]["enum"] = %w{private public}
    expect { api }.to raise_error(Kitchen::ActionFailed, /shared/)
  end

  it "also rejects hidden name collisions on Glance 2.7 and newer" do
    properties["os_hidden"] = {}
    allow(glance).to receive(:list_images).with(hash_including(os_hidden: "true"))
      .and_return(response({ "images" => [{ "id" => id }] }))
    expect { api.candidate }.to raise_error(Kitchen::ActionFailed, /Hidden/)
  end

  it "handles 404 during propagation" do
    allow(glance).to receive(:get_image_by_id).with(id).and_raise(Fog::OpenStack::Image::NotFound)
    expect(api.image(id)).to be_nil
  end

  it "refuses an ambiguous, truncated or foreign listing" do
    item = { "name" => source[:name], "owner" => "project", "id" => id }
    allow(glance).to receive(:list_images).with({ name: "linux-release", owner: "project", visibility: "all", limit: 2 })
      .and_return(response({ "images" => [item, item] }),
        response({ "images" => [item], "next" => "/v2/images?marker=#{id}" }),
        response({ "images" => [item.merge("owner" => "other")] }))
    3.times { expect { api.candidate }.to raise_error(Kitchen::ActionFailed) }
  end
end
