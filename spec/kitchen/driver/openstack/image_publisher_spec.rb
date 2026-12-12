# frozen_string_literal: true

require "tmpdir"

RSpec.describe Kitchen::Driver::Openstack::ImagePublisher do
  let(:api) { instance_double(Kitchen::Driver::Openstack::SnapshotApi) }
  let(:receipt) { double("atomic receipt", path: File.join(@root, "receipt.yml")) }
  let(:source) { { name: "release", server_id: SecureRandom.uuid, project_id: "project" } }
  let(:state) { { instance_session_id: SecureRandom.uuid, last_action_id: SecureRandom.uuid } }
  let(:publisher) { described_class.new(api, receipt, source, 10, clock: -> { @now }) }
  let(:id) { SecureRandom.uuid }
  let(:image) do
    { "id" => id, "name" => source[:name], "owner" => source[:project_id],
      "instance_uuid" => source[:server_id], "visibility" => "private",
      "image_type" => "snapshot", "status" => "active", "size" => 65536 }
  end

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  before do
    allow(receipt).to receive(:write_atomically) do |record|
      File.write(receipt.path, JSON.generate(record))
    end
    allow(receipt).to receive(:read) { JSON.parse(File.read(receipt.path), symbolize_names: true) }
    allow(api).to receive(:candidate).and_return(nil, image)
    allow(api).to receive(:check_source!)
    allow(api).to receive(:create) do |request_id|
      expect(receipt.read).to include(source.merge(request_id: request_id))
      image["kitchen_request"] = request_id
      id
    end
    allow(api).to receive(:image).with(id).and_return(image)
    @now = 0
    allow(publisher).to receive(:sleep) { |duration| @now += duration }
  end

  it "waits through propagation, queueing and saving, then confirms source and unique destination again" do
    statuses = [nil, "queued", "saving", "active"]
    allow(api).to receive(:image).with(id) do
      status = statuses.shift
      image.merge("status" => status) if status
    end
    expect(publisher.publish(state)).to eq(id)
    expect(receipt.read[:image_id]).to eq(id)
    expect(publisher).to have_received(:sleep).exactly(3).times
    expect(api).to have_received(:check_source!).twice
  end

  it "never posts on destination collision or preflight failure" do
    allow(api).to receive(:candidate).and_return(image, nil)
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /already exists/)
    allow(api).to receive(:check_source!).and_raise(Kitchen::ActionFailed, "unsafe")
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /unsafe/)
    expect(api).not_to have_received(:create)
  end

  it "never posts when the durable write fails" do
    allow(receipt).to receive(:write_atomically).and_raise(Errno::ENOSPC)
    expect { publisher.publish(state) }.to raise_error(Errno::ENOSPC)
    expect(api).not_to have_received(:create)
  end

  it "keeps the UUID on timeout and refuses a later name match with another UUID" do
    allow(api).to receive(:image).with(id).and_return(nil)
    allow(api).to receive(:candidate).and_return(nil)
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /unconfirmed/)
    expect(receipt.read[:image_id]).to eq(id)
    allow(api).to receive(:image).with(id).and_return(image)
    allow(api).to receive(:candidate).and_return(image.merge("id" => SecureRandom.uuid))
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /Conflicting/)
    expect(api).to have_received(:create).once
  end

  it "does not submit again after an uncertain request even when nothing is listed" do
    allow(api).to receive(:create).and_raise(Excon::Error::Timeout)
    allow(api).to receive(:candidate).and_return(nil)
    expect { publisher.publish(state) }.to raise_error(Excon::Error::Timeout)
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /unconfirmed/)
    expect(api).to have_received(:create).once
  end

  it "will not reuse a receipt for a new verification or a new session" do
    publisher.publish(state)
    state.keys.each do |key|
      expect { publisher.publish(state.merge(key => SecureRandom.uuid)) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    end
    expect(api).to have_received(:create).once
  end

  it "pins the first recovery UUID before requesting its details, even across a timeout" do
    allow(api).to receive(:create) do |request_id|
      image["kitchen_request"] = request_id
      raise Excon::Error::Timeout
    end
    expect { publisher.publish(state) }.to raise_error(Excon::Error::Timeout)
    allow(api).to receive(:image).with(id) do
      expect(receipt.read[:image_id]).to eq(id)
      nil
    end
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /unconfirmed/)
    allow(api).to receive(:candidate).and_return(image.merge("id" => SecureRandom.uuid))
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /Conflicting/)
    expect(api).to have_received(:create).once
  end

  it "requires the full active and private snapshot identity in the final listing" do
    [{ "visibility" => "shared" }, { "status" => "deactivated" }, { "size" => nil },
     { "kitchen_request" => SecureRandom.uuid }].each do |change|
      allow(api).to receive(:candidate) { image.merge(change) if image["kitchen_request"] }
      expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed)
    end
    expect(api).to have_received(:create).once
  end

  it "rejects a malformed detail response even when the listing is valid" do
    allow(api).to receive(:image).with(id).and_return(false)
    expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
  end

  {
    "visibility" => [nil, "community", "shared", "public"],
    "size" => [nil, 0], "os_type" => ["windows"], "os_hidden" => [true],
    "status" => [nil, "killed", "deleted", "deactivated", "unknown"],
    "instance_uuid" => [nil, SecureRandom.uuid], "image_type" => ["backup"],
    "kitchen_request" => [nil, SecureRandom.uuid], "id" => [SecureRandom.uuid],
    "name" => ["similar"], "owner" => [nil, "other"], "block_device_mapping" => ["[]"],
  }.each do |key, values|
    it "rejects unexpected #{key} without submitting a replacement" do
      values.each do |value|
        allow(api).to receive(:image).with(id) { image.merge(key => value) }
        expect { publisher.publish(state) }.to raise_error(Kitchen::ActionFailed)
      end
      expect(api).to have_received(:create).once
    end
  end
end
