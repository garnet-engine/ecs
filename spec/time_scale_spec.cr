require "spec"
require "../src/garnet-ecs"

private def record_deltas(world : Garnet::World) : Hash(Symbol, Array(Float32))
  seen = Hash(Symbol, Array(Float32)).new { |hash, key| hash[key] = [] of Float32 }
  schedule = world.schedule
  schedule.add(:input) { |_, seconds| seen[:input] << seconds }
  schedule.add(:fixed_update) { |_, seconds| seen[:fixed] << seconds }
  schedule.add(:update) { |_, seconds| seen[:update] << seconds }
  schedule.add(:update, delta: :unscaled) { |_, seconds| seen[:update_unscaled] << seconds }
  schedule.add(:post_update) { |_, seconds| seen[:post_update] << seconds }
  schedule.add(:audio) { |_, seconds| seen[:audio] << seconds }
  schedule.add(:prepare_render) { |_, seconds| seen[:prepare_render] << seconds }
  schedule.add(:prepare_render, delta: :scaled) { |_, seconds| seen[:prepare_scaled] << seconds }
  schedule.add(:render) { |_, seconds| seen[:render] << seconds }
  seen
end

describe Garnet::TimeScale do
  it "passes unscaled time to every phase at the default scale" do
    world = Garnet::World.new(fixed_seconds: 0.25_f32)
    seen = record_deltas(world)
    world.driver = Garnet::HeadlessDriver.new(frames: 2)
    world.run
    seen.each_value(&.should(eq([0.25_f32, 0.25_f32])))
  end

  it "scales Update and PostUpdate, keeps other phases unscaled and drives fixed ticks with scaled time" do
    world = Garnet::World.new(fixed_seconds: 0.25_f32)
    world.time_scale.scale = 0.5
    world.time_scale.should be(world.resource(Garnet::TimeScale))
    seen = record_deltas(world)
    world.driver = Garnet::HeadlessDriver.new(frames: 4)
    world.run
    {:update, :post_update, :prepare_scaled}.each { |phase| seen[phase].should eq([0.125_f32] * 4) }
    {:input, :update_unscaled, :audio, :prepare_render, :render}.each { |phase| seen[phase].should eq([0.25_f32] * 4) }
    # Half speed: two whole fixed steps in four frames, each still 0.25 s.
    seen[:fixed].should eq([0.25_f32, 0.25_f32])
  end

  it "runs no fixed ticks while frozen and reports both frame durations" do
    world = Garnet::World.new(fixed_seconds: 0.25_f32)
    world.time_scale.scale = 0
    ticks = 0
    world.schedule.add(:fixed_update) { ticks += 1 }
    3.times { world.frame(0.25) }
    ticks.should eq(0)
    world.schedule.frame_seconds.should eq(0.25)
    world.schedule.scaled_frame_seconds.should eq(0.0)
    world.time_scale.scale = 1
    world.frame(0.25)
    ticks.should eq(1)
  end

  it "freezes for a hit-stop's unscaled duration, scaling a partial frame in proportion" do
    world = Garnet::World.new(fixed_seconds: 0.1_f32)
    time = world.time_scale
    updates = [] of Float32
    inputs = [] of Float32
    ticks = 0
    world.schedule.add(:update) { |_, seconds| updates << seconds }
    world.schedule.add(:input) { |_, seconds| inputs << seconds }
    world.schedule.add(:fixed_update) { ticks += 1 }
    time.hit_stop(250.milliseconds)
    time.hit_stopped?.should be_true
    time.effective_scale.should eq(0.0)
    2.times { world.frame(0.1) }
    updates.should eq([0_f32, 0_f32])
    ticks.should eq(0)
    time.hit_stop_remaining.should be_close(50.milliseconds, 1.microsecond)
    world.frame(0.1)
    # Frozen for the first 0.05 s of this frame, running for the last 0.05 s.
    updates.last.should be_close(0.05_f32, 1e-6_f32)
    time.hit_stopped?.should be_false
    world.frame(0.1)
    updates.last.should be_close(0.1_f32, 1e-6_f32)
    ticks.should eq(1)
    inputs.should eq([0.1_f32] * 4)
  end

  it "resolves stacked hit-stops to the strongest and lets each expire" do
    world = Garnet::World.new
    time = world.time_scale
    time.scale = 0.5
    time.hit_stop(300.milliseconds, scale: 0.5)
    time.hit_stop(100.milliseconds, scale: 0.0)
    time.hit_stop(200.milliseconds, scale: 0.8)
    time.hit_stop_scale.should eq(0.0)
    deltas = Array.new(4) do
      world.frame(0.1)
      world.schedule.scaled_frame_seconds
    end
    # Base 0.5 × the strongest active: 0 for 0.1 s, then 0.5 until 0.3 s, then 1.
    deltas[0].should eq(0.0)
    deltas[1].should be_close(0.025, 1e-9)
    deltas[2].should be_close(0.025, 1e-9)
    deltas[3].should be_close(0.05, 1e-9)
    time.hit_stopped?.should be_false
    time.hit_stop_scale.should eq(1.0)
  end

  it "validates scales, hit-stops and delta choices" do
    world = Garnet::World.new
    time = world.time_scale
    expect_raises(ArgumentError, /finite and nonnegative/) { time.scale = -1 }
    expect_raises(ArgumentError, /between 0 and 1/) { time.hit_stop(1.second, scale: 2) }
    expect_raises(ArgumentError, /between 0 and 1/) { time.hit_stop(1.second, scale: Float64::NAN) }
    expect_raises(ArgumentError, /nonnegative/) { time.hit_stop(-1.second) }
    time.hit_stop(0.seconds)
    time.hit_stopped?.should be_false
    time.hit_stop(1.second, scale: 0.2)
    time.hit_stop_remaining.should eq(1.second)
    time.effective_scale.should eq(0.2)
    time.clear_hit_stops
    time.effective_scale.should eq(1.0)
    expect_raises(ArgumentError, /frame phases/) { world.schedule.add(:fixed_update, delta: :scaled) { } }
    expect_raises(ArgumentError, /frame phases/) { world.schedule.add(:startup, delta: :unscaled) { } }
  end

  it "belongs to one World, and the schedule runs unscaled without it" do
    slow = Garnet::World.new
    normal = Garnet::World.new
    normal.resource?(Garnet::TimeScale).should be_nil
    slow.time_scale.scale = 0.25
    slow.time_scale.hit_stop(1.second)
    normal.frame(0.1)
    normal.schedule.scaled_frame_seconds.should eq(0.1)
    normal.resource?(Garnet::TimeScale).should be_nil
    slow.frame(0.1)
    slow.schedule.scaled_frame_seconds.should eq(0.0)
    normal.time_scale.should_not be(slow.time_scale)
    normal.time_scale.effective_scale.should eq(1.0)
    slow.remove_resource(Garnet::TimeScale)
    slow.frame(0.1)
    slow.schedule.scaled_frame_seconds.should eq(0.1)
  end
end
