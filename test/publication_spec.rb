# frozen_string_literal: true

require "socket" unless defined?(Socket)
require "tmpdir" unless defined?(Dir.mktmpdir)
require "kitchen/config"
require "open3" unless defined?(Open3)

# Run separately from the network-free unit suite. Real Fog, including Keystone
# discovery, connects only to an ephemeral loopback server.
class PublicationCloud
  SERVER = "14b6e261-c102-4c1d-9700-2f97e676bfa4"
  BOOT = "7affb232-62f0-414c-9c55-51f76efee779"
  IMAGE = "3af90768-ad1a-4bad-b7db-cd3b1bb58f9e"

  attr_reader :url, :actions, :image, :server, :booted, :requests
  attr_accessor :fail_delete, :lose_response

  def run
    @requests = []
    @actions = []
    listener = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{listener.local_address.ip_port}"
    thread = Thread.new do
      loop do
        socket = listener.accept
        begin
          serve(socket)
        ensure
          socket.close
        end
      end
    rescue IOError
      raise unless listener.closed?
    end
    yield
  ensure
    listener&.close
    thread&.value
  end

  def stop
    @server.merge!("status" => "SHUTOFF", "OS-EXT-STS:power_state" => 4)
  end

  private

  def serve(socket)
    method, path = socket.readline.split
    headers = {}
    until (line = socket.readline.strip).empty?
      key, value = line.split(": ", 2)
      headers[key.downcase] = value
    end
    body = socket.read(headers["content-length"].to_i)
    @requests << "#{method} #{path}"
    status, payload, extra = respond(method, path, headers, body)
    return unless status

    data = payload ? JSON.generate(payload) : ""
    socket.write("HTTP/1.1 #{status} Test\r\nContent-Type: application/json\r\n" \
      "Content-Length: #{data.bytesize}\r\nConnection: close\r\n#{extra}\r\n#{data}")
  end

  def respond(method, path, headers, body)
    if method == "POST" && path == "/v3/auth/tokens"
      catalog = { "compute" => "/nova/v2.1/project", "image" => "/glance" }.map do |type, suffix|
        { type: type, endpoints: [{ region: "test", interface: "public", url: @url + suffix }] }
      end
      token = { expires_at: "2099-01-01T00:00:00Z", user: { id: "u", name: "user" }, project: { id: "project" }, catalog: catalog }
      return [201, { token: token }, "X-Subject-Token: synthetic\r\n"]
    end
    return [401] unless headers["x-auth-token"] == "synthetic"

    case "#{method} #{path.split("?").first}"
    when "GET /nova/"
      [200, { versions: [{ id: "v2.1", version: "2.99", status: "CURRENT" }] }]
    when "POST /nova/v2.1/project/servers"
      request = JSON.parse(body).fetch("server")
      @booted = request.fetch("imageRef")
      @server = {
        "id" => SERVER, "tenant_id" => "project", "status" => "ACTIVE",
        "OS-SRV-USG:launched_at" => "2026-12-10T01:01:01.000000",
        "image" => { "id" => @booted }, "metadata" => request.fetch("metadata", {}),
        "os-extended-volumes:volumes_attached" => [], "OS-EXT-STS:task_state" => nil,
        "addresses" => { "private" => [{ "addr" => "192.0.2.1", "version" => 4 }] }
      }
      [202, { server: { id: SERVER, links: [] } }]
    when "GET /nova/v2.1/project/servers/#{SERVER}"
      @server ? [200, { server: @server }] : [404]
    when "POST /nova/v2.1/project/servers/#{SERVER}/action"
      action = JSON.parse(body).fetch("createImage")
      @actions << [headers["x-openstack-nova-api-version"], action]
      @image = action.fetch("metadata").merge("name" => action.fetch("name"), "id" => IMAGE,
        "owner" => "project", "visibility" => "private", "image_type" => "snapshot",
        "instance_uuid" => SERVER, "status" => "active", "size" => 65536)
      [202, nil, "Location: #{@url}/glance/v2/images/#{IMAGE}\r\n"] unless lose_response
    when "GET /glance/v2/schemas/image"
      [200, { properties: { visibility: { enum: %w{community public private shared} }, os_hidden: {} } }]
    when "GET /glance/v2/images/#{BOOT}"
      [200, { id: BOOT, os_type: "linux" }]
    when "GET /glance/v2/images"
      [200, { images: path.include?("os_hidden=true") ? [] : [@image].compact }]
    when "GET /glance/v2/images/#{IMAGE}"
      [200, @image]
    when "DELETE /nova/v2.1/project/servers/#{SERVER}"
      return [409, { error: "busy" }] if fail_delete

      @server = nil
      [204]
    else
      [404, { error: "Unexpected request" }]
    end
  end
end

RSpec.describe "Core publication with real Fog on loopback" do
  let(:cloud) { PublicationCloud.new }
  let(:root) { @root }
  let(:settings) do
    {
      name: "openstack", image_id: PublicationCloud::BOOT, flavor_id: "1",
      openstack_auth_url: "#{cloud.url}/v3", openstack_project_id: "project",
      openstack_username: "user", openstack_api_key: "synthetic", openstack_region: "test",
      openstack_network_name: "private", glance_cache_wait_timeout: 5,
      publish_image: { name: "linux-release", project_id: "project", prepared: true, timeout: 3 }
    }
  end

  def kitchen
    data = { driver: settings, platforms: [{ name: "linux" }], suites: [{ name: "build" }],
             verifier: { name: "dummy" }, transport: { name: "dummy" }, provisioner: { name: "dummy" } }
    path = File.join(root, "kitchen.yml")
    File.write(path, YAML.dump(Kitchen::Util.stringified_hash(data)))
    loader = Kitchen::Loader::YAML.new(project_config: path, process_global: false, process_local: false)
    Kitchen::Config.new(kitchen_root: root, loader: loader, log_level: :error).instances.first
  end

  around do |example|
    Dir.mktmpdir do |dir|
      @root = dir
      cloud.run { example.run }
    end
  end

  before do
    @gemfile = Bundler.default_gemfile.to_s
    stub_const("ENV", { "HOME" => root, "NO_PROXY" => "*" })
  end

  def cli(*args)
    env = ENV.merge("BUNDLE_GEMFILE" => @gemfile,
      "BUNDLE_PATH" => Bundler.settings[:path], "PATH" => File.dirname(RbConfig.ruby))
    output, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", Gem.bin_path("test-kitchen", "kitchen"),
      *args, "build-linux", chdir: root, unsetenv_others: true)
    raise output unless status.success?

    output
  end

  it "routes snapshot export and verified publication through separate CLI commands" do
    kitchen
    cli("verify")
    cloud.stop
    cli("snapshot", "export")
    expect(cloud.actions).to be_empty
    expect(cli("publish")).to include("image_id: #{PublicationCloud::IMAGE}")
    expect(cloud.actions.size).to eq(1)
    cli("destroy")
    expect(cloud.server).to be_nil
  end

  it "uses verify and publish, retains the source, and boots the exact returned UUID" do
    instance = kitchen
    instance.create
    instance.package_action
    expect { instance.publish }.to raise_error(Kitchen::ActionFailed, /verify/)
    instance.verify
    expect { instance.publish }.to raise_error(Kitchen::ActionFailed, /stopped/)
    expect(cloud.actions).to be_empty
    cloud.stop
    id = kitchen.publish
    expect(id).to eq(PublicationCloud::IMAGE)
    expect(kitchen.publish).to eq(id)
    expect(cloud.actions.size).to eq(1)
    expect(cloud.actions.first.first).to eq("2.15")
    expect(cloud.server["id"]).to eq(PublicationCloud::SERVER)
    expect(cloud.requests.grep(/members/)).to be_empty
    instance.destroy
    expect(cloud.server).to be_nil
    settings.delete(:publish_image)
    settings[:image_id] = id
    kitchen.create
    expect(cloud.booted).to eq(id)
    kitchen.destroy
  end

  it "reconciles a dropped response in a fresh instance without replaying the action" do
    kitchen.verify
    cloud.stop
    cloud.lose_response = true
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /unconfirmed/)
    expect(cloud.actions.size).to eq(1)
    expect(kitchen.publish).to eq(PublicationCloud::IMAGE)
    expect(cloud.actions.size).to eq(1)
    kitchen.destroy
  end

  it "blocks a failed re-verification and refuses cleanup of a foreign server" do
    instance = kitchen
    instance.verify
    allow(instance.verifier).to receive(:call).and_raise(Kitchen::ActionFailed, "failed verification")
    expect { instance.verify }.to raise_error(Kitchen::InstanceFailure)
    cloud.stop
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /verify/)
    expect(cloud.actions).to be_empty
    cloud.server["metadata"].clear
    expect { kitchen.destroy }.to raise_error(Kitchen::InstanceFailure)
    expect(cloud.requests.grep(/^DELETE/)).to be_empty
    expect(File.exist?(instance.state_path)).to be(true)
  end

  it "retains the source when build cannot prove privacy" do
    instance = kitchen
    allow(instance.verifier).to receive(:call).and_wrap_original do |verify, state|
      verify.call(state)
      cloud.stop
    end
    allow(cloud).to receive(:respond).and_wrap_original do |respond, *args|
      result = respond.call(*args)
      cloud.image["visibility"] = "shared" if cloud.image
      result
    end
    expect { instance.build }.to raise_error(Kitchen::ActionFailed, /private/)
    expect(cloud.requests.grep(/^DELETE|members/)).to be_empty
    expect(cloud.server["id"]).to eq(PublicationCloud::SERVER)
    expect(File.exist?(instance.state_path)).to be(true)
    kitchen.destroy
  end

  it "leaves a failed build cleanup for destroy and blocks another publish" do
    instance = kitchen
    allow(instance.verifier).to receive(:call).and_wrap_original do |verify, state|
      verify.call(state)
      cloud.stop
    end
    cloud.fail_delete = true
    expect { instance.build }.to raise_error(Kitchen::InstanceFailure, /Destroy/)
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /Already published/)
    expect(cloud.actions.size).to eq(1)
    cloud.fail_delete = false
    kitchen.destroy
    expect(cloud.server).to be_nil
    expect(cloud.image["id"]).to eq(PublicationCloud::IMAGE)
  end

  it "retries a lost response through the CLI without verifying again" do
    instance = kitchen
    cli("verify")
    cloud.stop
    cloud.lose_response = true
    expect { cli("publish") }.to raise_error(RuntimeError, /unconfirmed/)
    expect(cli("publish")).to include("image_id: #{PublicationCloud::IMAGE}")
    expect(cloud.actions.size).to eq(1)
    expect(instance.last_error).to be_nil
  end

  it "blocks publication after failed verification and rejects the old receipt after a new pass" do
    instance = kitchen
    cli("verify")
    cloud.stop
    cloud.lose_response = true
    expect { cli("publish") }.to raise_error(RuntimeError, /unconfirmed/)
    allow(instance.verifier).to receive(:call).and_raise(Kitchen::ActionFailed, "failed verification")
    expect { instance.verify }.to raise_error(Kitchen::InstanceFailure)
    expect { cli("publish") }.to raise_error(RuntimeError, /verify/)
    cli("verify")
    expect { cli("publish") }.to raise_error(RuntimeError, /receipt/)
    expect(cloud.actions.size).to eq(1)
  end

  it "refuses when the final list shows a shared, deactivated image" do
    kitchen.verify
    cloud.stop
    allow(cloud).to receive(:respond).and_wrap_original do |respond, method, path, *args|
      result = respond.call(method, path, *args)
      if path.start_with?("/glance/v2/images?") && !path.include?("os_hidden=true") && cloud.image
        cloud.image.merge!("visibility" => "shared", "status" => "deactivated")
      end
      result
    end
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed)
    expect(cloud.image["visibility"]).to eq("shared")
  end

  it "rejects a different launch of the same verified server" do
    kitchen.verify
    cloud.stop
    cloud.server["OS-SRV-USG:launched_at"] = "2026-12-12T01:01:01.000000"
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /launch changed/)
    expect(cloud.actions).to be_empty
    expect { kitchen.destroy }.to raise_error(Kitchen::InstanceFailure)
    expect(cloud.requests.grep(/^DELETE/)).to be_empty
  end

  it "refuses to discard state after an incomplete 200 server lookup on cleanup" do
    instance = kitchen
    instance.verify
    allow(cloud).to receive(:respond).and_wrap_original do |respond, method, path, *args|
      if method == "GET" && path.end_with?(PublicationCloud::SERVER)
        [200, {}]
      else
        respond.call(method, path, *args)
      end
    end
    expect { instance.destroy }.to raise_error(Kitchen::InstanceFailure)
    expect(File.exist?(instance.state_path)).to be(true)
    expect(cloud.server).not_to be_nil
  end

  it "clears stale state on a confirmed Nova 404 without issuing a delete" do
    instance = kitchen
    instance.verify
    allow(cloud).to receive(:respond).and_wrap_original do |respond, method, path, *args|
      if method == "GET" && path.end_with?(PublicationCloud::SERVER)
        [404, { itemNotFound: { code: 404 } }]
      else
        respond.call(method, path, *args)
      end
    end
    instance.destroy
    expect(File.exist?(instance.state_path)).to be(false)
    expect(cloud.requests.grep(/^DELETE/)).to be_empty
  end

  it "refuses to delete when Nova server lookup is 203" do
    instance = kitchen
    instance.verify
    allow(cloud).to receive(:respond).and_wrap_original do |respond, method, path, *args|
      result = respond.call(method, path, *args)
      result[0] = 203 if method == "GET" && path.end_with?(PublicationCloud::SERVER)
      result
    end
    expect { instance.destroy }.to raise_error(Kitchen::InstanceFailure)
    expect(cloud.requests.grep(/^DELETE/)).to be_empty
  end

  it "refuses when lost response candidate is replaced after detail 404" do
    kitchen.verify
    cloud.stop
    cloud.lose_response = true
    expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /unconfirmed/)
    replacement = SecureRandom.uuid
    allow(cloud).to receive(:respond).and_wrap_original do |respond, method, path, *args|
      if path == "/glance/v2/images/#{PublicationCloud::IMAGE}"
        cloud.image["id"] = replacement
        [404, { error: "not found" }]
      elsif path == "/glance/v2/images/#{replacement}"
        [200, cloud.image]
      else
        respond.call(method, path, *args)
      end
    end
    2.times { expect { kitchen.publish }.to raise_error(Kitchen::ActionFailed, /Conflicting/) }
    receipt = File.join(root, ".kitchen", "openstack", "#{PublicationCloud::SERVER}.yml")
    expect(YAML.safe_load_file(receipt)["image_id"]).to eq(PublicationCloud::IMAGE)
    expect(cloud.requests.grep(/#{replacement}/)).to be_empty
    expect(cloud.actions.size).to eq(1)
  end

  it "blocks opted-in cleanup when the local record is missing" do
    instance = kitchen
    instance.verify
    state = YAML.safe_load_file(instance.state_path)
    state.delete("openstack_source")
    File.write(instance.state_path, YAML.dump(state))
    expect { instance.destroy }.to raise_error(Kitchen::InstanceFailure)
    expect(cloud.requests.grep(/^DELETE/)).to be_empty
  end
end
