# frozen_string_literal: true

RSpec.describe Kitchen::Driver::Openstack::Publication do
  include_context "with a configured driver"

  let(:config) { { openstack_region: "test", openstack_auth_url: "https://example.org/v3" } }

  it "keeps clean builds disabled by default and until preparation is confirmed" do
    expect(driver.finalize_config!(instance)).not_to respond_to(:publish)
    config[:publish_image] = { name: "release", project_id: "project" }
    expect(driver.finalize_config!(instance)).not_to respond_to(:publish)
  end

  it "does not advertise publishing on Core without its lifecycle lock" do
    config[:publish_image] = { name: "release", project_id: "project", prepared: true }
    allow(Kitchen::StateFile).to receive(:method_defined?).and_call_original
    allow(Kitchen::StateFile).to receive(:method_defined?).with(:with_publication_lock).and_return(false)
    expect(driver.finalize_config!(instance)).not_to respond_to(:publish)
  end

  it "does not leak raw service errors or their causes" do
    driver.extend(described_class)
    config[:publish_image] = { name: "release", project_id: "project", prepared: true }
    source = Kitchen::Driver::Openstack::ImageSource.new(config, instance).destination.merge(
      server_id: SecureRandom.uuid, boot_id: SecureRandom.uuid, token: SecureRandom.uuid)
    state = { server_id: source[:server_id], openstack_source: source, last_action: "verify",
              last_attempted_action: "verify", last_action_id: SecureRandom.uuid, instance_session_id: SecureRandom.uuid }
    allow(instance).to receive(:state_path).and_return("/unused/.kitchen/example.yml")
    allow(Fog::OpenStack::Image::V2).to receive(:new).and_raise(Excon::Error::Forbidden, "sensitive")
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Forbidden/) do |error|
      expect(error.message).not_to include("sensitive")
      expect(error.cause).to be_nil
    end
  end
end
