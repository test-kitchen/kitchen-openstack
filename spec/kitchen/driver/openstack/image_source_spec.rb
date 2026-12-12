# frozen_string_literal: true

RSpec.describe Kitchen::Driver::Openstack::ImageSource do
  include_context "with a configured driver"

  let(:options) { { name: "linux-release", project_id: "project", prepared: true } }
  let(:config) { { openstack_region: "test", openstack_auth_url: "https://example.org/v3", publish_image: options } }
  let(:policy) { described_class.new(config, instance) }
  let(:source) do
    policy.destination.merge(server_id: SecureRandom.uuid, token: SecureRandom.uuid, boot_id: SecureRandom.uuid)
  end
  let(:state) do
    { last_action: "verify", last_attempted_action: "verify", last_action_id: SecureRandom.uuid,
      instance_session_id: SecureRandom.uuid, server_id: source[:server_id], openstack_source: source }
  end

  it "binds a verified source to its original destination and instance" do
    expect(policy.verified(state)).to eq(source)
    %i{name project_id instance cloud}.each do |key|
      changed = source.merge(key => "changed")
      expect { policy.verified(state.merge(openstack_source: changed)) }.to raise_error(Kitchen::ActionFailed)
    end
    config[:openstack_region] = "another-region"
    expect { policy.verified(state) }.to raise_error(Kitchen::ActionFailed)
  end

  it "rejects missing or changed state and unsuccessful verification" do
    {
      last_action: "create", last_attempted_action: "converge", last_action_id: nil, last_error: "failed",
      instance_session_id: nil, publication_cleanup_pending: true, verification_in_progress: true,
      server_id: SecureRandom.uuid, openstack_source: nil,
    }.each do |key, value|
      expect { policy.verified(state.merge(key => value)) }.to raise_error(Kitchen::ActionFailed)
    end
  end

  it "does not accept truthy strings as preparation" do
    options[:prepared] = "true"
    expect { policy.verified(state) }.to raise_error(Kitchen::ActionFailed)
  end

  it "rejects non-string identifiers without coercion" do
    %i{server_id token boot_id}.each do |key|
      changed = source.merge(key => 123)
      expect { policy.verified(state.merge(openstack_source: changed)) }.to raise_error(Kitchen::ActionFailed)
    end
    expect { policy.verified(state.merge(last_action_id: 123)) }.to raise_error(Kitchen::ActionFailed)
    expect(described_class.uuid?(SecureRandom.uuid.to_sym)).to be(false)
  end

  it "rejects ambiguous configuration and sharing options" do
    [{ name: " " }, { project_id: nil }, { timeout: 0 }, { visibility: "public" }, { members: ["other"] }].each do |change|
      config[:publish_image] = options.merge(change)
      expect { policy.destination }.to raise_error(Kitchen::ActionFailed)
    end
  end

  it "rejects volume configuration before calling Cinder" do
    config[:block_device_mapping] = { make_volume: true }
    expect { driver.finalize_config!(instance) }.to raise_error(Kitchen::ActionFailed, /volumes/)
  end

  it "rejects Windows" do
    allow(platform).to receive(:os_type).and_return("windows")
    expect { policy.destination }.to raise_error(Kitchen::ActionFailed, /Linux/)
  end
end
