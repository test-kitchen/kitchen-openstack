# frozen_string_literal: true

RSpec.describe Kitchen::Driver::Openstack::SourceServer do
  let(:source) do
    { project_id: "project", server_id: SecureRandom.uuid, token: SecureRandom.uuid, boot_id: SecureRandom.uuid }
  end
  let(:launched_at) { "2026-12-10T01:01:01.000000" }
  let(:guest) do
    { "id" => source[:server_id], "tenant_id" => source[:project_id],
      "metadata" => { "kitchen_image_source" => source[:token] },
      "image" => { "id" => source[:boot_id] }, "status" => "ACTIVE",
      "OS-SRV-USG:launched_at" => launched_at, "os-extended-volumes:volumes_attached" => [] }
  end
  let(:nova) { double("Nova", current_tenant: { "id" => "project" }) }
  let(:server) { described_class.new(nova, source) }

  before do
    allow(nova).to receive(:get_server_details).with(source[:server_id])
      .and_return(Excon::Response.new(status: 200, body: { "server" => guest }))
  end

  it "captures the exact launch time while the owned guest is active" do
    expect(server.launch_time).to eq(launched_at)
    [nil, 42, "", "invalid"].each do |value|
      guest["OS-SRV-USG:launched_at"] = value
      expect { server.launch_time }.to raise_error(Kitchen::ActionFailed, /launch time/)
    end
  end

  it "rejects a stopped guest without an initial launch record" do
    guest.merge!("status" => "SHUTOFF", "OS-EXT-STS:task_state" => nil, "OS-EXT-STS:power_state" => 4)
    expect { server.check_stopped! }.to raise_error(Kitchen::ActionFailed)
    expect { server.for_cleanup }.to raise_error(Kitchen::ActionFailed, /Missing local/)
  end

  it "can still clean up a failed launch with confirmed ownership" do
    source[:launch_pending] = true
    model = instance_double(Fog::OpenStack::Compute::Server)
    servers = double("Nova servers")
    allow(nova).to receive(:servers).and_return(servers)
    allow(servers).to receive(:new).with(guest).and_return(model)
    expect(server.for_cleanup).to be(model)
  end

  it "refuses to assume a missing timestamp still belongs to the original launch" do
    source[:launched_at] = server.launch_time
    guest.delete("OS-SRV-USG:launched_at")
    expect { server.check_stopped! }.to raise_error(Kitchen::ActionFailed, /launch changed/)
    expect { server.for_cleanup }.to raise_error(Kitchen::ActionFailed, /launch changed/)
  end

  it "only treats a Nova 404 as success during cleanup" do
    allow(nova).to receive(:get_server_details).and_raise(Fog::OpenStack::Compute::NotFound)
    expect(server.for_cleanup).to be_nil
    expect { server.check_stopped! }.to raise_error(Kitchen::ActionFailed, /missing/)
    expect { server.launch_time }.to raise_error(Kitchen::ActionFailed, /missing/)
  end

  it "rejects a non-authoritative launch and malformed cleanup responses" do
    allow(nova).to receive(:get_server_details).and_return(
      Excon::Response.new(status: 203, body: { "server" => guest }),
      Excon::Response.new(status: 200, body: nil),
      Excon::Response.new(status: 200, body: { "server" => [] }))
    expect { server.launch_time }.to raise_error(Kitchen::ActionFailed)
    2.times { expect { server.for_cleanup }.to raise_error(Kitchen::ActionFailed) }
  end
end
