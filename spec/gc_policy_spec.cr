require "spec"
require "../src/garnet-ecs"

private def churn(bytes : Int) : Nil
  # Short-lived garbage that the optimizer can't drop.
  sink = 0_u64
  (bytes // 4096).times do
    buffer = Bytes.new(4096)
    sink &+= buffer.to_unsafe.address
  end
  sink.should_not eq(1)
end

describe Garnet::GCPolicy do
  it "turns automatic collection off while installed and restores it after" do
    world = Garnet::World.new
    Garnet::GCRuntime.automatic?.should be_true
    policy = world.add_plugin(Garnet::GCPolicy.new(valve_interval: nil))
    Garnet::GCRuntime.automatic?.should be_false
    world.resource(Garnet::GCPolicy).should be(policy)
    policy.markers.should eq(Garnet::GCRuntime.markers)
    world.close
    Garnet::GCRuntime.automatic?.should be_true
    world.resource?(Garnet::GCPolicy).should be_nil
  end

  it "leaves automatic collection on in Automatic mode" do
    policy = Garnet::GCPolicy.new(mode: :automatic, valve_interval: nil)
    policy.install
    Garnet::GCRuntime.automatic?.should be_true
    churn(32 * 1024 * 1024)
    policy.frame_boundary.should be_false
    policy.uninstall
  end

  it "collects at the boundary once allocation crosses the threshold" do
    policy = Garnet::GCPolicy.new(min_threshold: 1_i64 * 1024 * 1024, valve_interval: nil)
    policy.install
    begin
      policy.frame_boundary
      before = Garnet::GCRuntime.collections
      churn(policy.threshold + 1024 * 1024)
      # Automatic collection is off, so nothing ran during the churn.
      Garnet::GCRuntime.collections.should eq(before)
      policy.frame_boundary.should be_true
      policy.last_reason.should eq(Garnet::GCPolicy::Reason::Threshold)
      Garnet::GCRuntime.collections.should be > before
      policy.frame_boundary.should be_false
    ensure
      policy.uninstall
    end
  end

  it "counts native memory released or orphaned toward a collection" do
    policy = Garnet::GCPolicy.new(native_pressure_limit: 1_i64 * 1024 * 1024, valve_interval: nil)
    policy.install
    begin
      policy.frame_boundary
      policy.note_native_release(512 * 1024)
      policy.frame_boundary.should be_false
      Garnet::GCRuntime.note_native(600 * 1024)
      policy.frame_boundary.should be_true
      policy.last_reason.should eq(Garnet::GCPolicy::Reason::NativePressure)
      policy.native_bytes.should eq(0)
    ensure
      policy.uninstall
    end
  end

  it "serves World#request_collect at the next boundary, with unmap" do
    world = Garnet::World.new
    policy = world.add_plugin(Garnet::GCPolicy.new(valve_interval: nil))
    world.request_collect(unmap: true)
    policy.collect_requested?.should be_true
    before = policy.collections
    world.frame(0.016_f32)
    world.frame_boundary
    policy.collections.should eq(before + 1)
    policy.last_reason.should eq(Garnet::GCPolicy::Reason::Requested)
    policy.collect_requested?.should be_false
    world.close
  end

  it "collects on request without a policy, and otherwise changes nothing" do
    world = Garnet::World.new
    Garnet::GCRuntime.automatic?.should be_true
    before = Garnet::GCRuntime.collections
    world.frame_boundary
    Garnet::GCRuntime.collections.should eq(before)
    world.request_collect
    world.frame_boundary
    Garnet::GCRuntime.collections.should be > before
    Garnet::GCRuntime.automatic?.should be_true
  end

  it "is driven by HeadlessDriver every frame" do
    world = Garnet::World.new
    policy = world.add_plugin(Garnet::GCPolicy.new(valve_interval: nil))
    world.request_collect
    world.driver = Garnet::HeadlessDriver.new(frames: 2)
    world.run
    policy.collections.should be >= 1
    Garnet::GCRuntime.automatic?.should be_true
  end

  it "re-enables automatic collection when the heap runs far past budget" do
    policy = Garnet::GCPolicy.new(min_threshold: 1_i64 * 1024 * 1024, hard_limit_factor: 1.0, valve_interval: 1.millisecond)
    policy.install
    begin
      policy.frame_boundary
      deadline = Time.instant + 5.seconds
      until policy.valve_trips > 0 || Time.instant > deadline
        churn(4 * 1024 * 1024)
      end
      policy.valve_trips.should be > 0
      policy.frame_boundary
      Garnet::GCRuntime.automatic?.should be_false
    ensure
      policy.uninstall
    end
    Garnet::GCRuntime.automatic?.should be_true
  end

  it "records pause telemetry" do
    policy = Garnet::GCPolicy.new(valve_interval: nil)
    policy.install
    begin
      before = policy.pauses.collections
      policy.request_collect
      policy.frame_boundary
      policy.pauses.collections.should be > before
      policy.pauses.stop_the_world_max.should be > Time::Span.zero
    ensure
      policy.uninstall
    end
  end

  {% if flag?(:execution_context) %}
    it "waits for a busy Jobs pool before collecting, up to max_deferred_frames" do
      jobs = Garnet::Jobs.new(2)
      policy = Garnet::GCPolicy.new(max_deferred_frames: 2, valve_interval: nil)
      policy.install
      release = Channel(Nil).new
      begin
        future = jobs.submit { release.receive; 1 }
        deadline = Time.instant + 2.seconds
        until jobs.busy > 0 || Time.instant > deadline
          Thread.yield
        end
        jobs.idle?.should be_false
        policy.request_collect
        policy.frame_boundary(jobs).should be_false
        policy.frame_boundary(jobs).should be_false
        policy.deferrals.should eq(2)
        policy.frame_boundary(jobs).should be_true
        release.send(nil)
        future.wait.should eq(1)
      ensure
        policy.uninstall
        jobs.close
      end
    end
  {% end %}
end
