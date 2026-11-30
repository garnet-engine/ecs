require "./spec_helper"

include GameplaySpec

describe "Garnet gameplay timers" do
  it "runs after and every callbacks on the frame clock and closes them" do
    world = Garnet::World.new
    calls = [] of String
    once = world.after(250.milliseconds) { calls << "once" }
    repeat = world.every(200.milliseconds, times: 3) { calls << "tick" }
    world.plugin?(Garnet::Gameplay).should_not be_nil

    frames(world, 2)
    calls.should eq(["tick"])
    once.closed?.should be_false
    frames(world, 1)
    calls.should eq(["tick", "once"])
    once.closed?.should be_true
    frames(world, 10)
    calls.count("tick").should eq(3)
    repeat.closed?.should be_true
    world.resource(Garnet::Callbacks).size.should eq(0)
  end

  it "fires every interval elapsed in a long frame, supports immediate start, pausing and closing" do
    world = Garnet::World.new
    count = 0
    timer = world.every(100.milliseconds, immediately: true) { count += 1 }
    world.frame(0.001_f32)
    count.should eq(1)
    world.frame(0.35_f32)
    count.should eq(4)
    timer.enabled = false
    frames(world, 5)
    count.should eq(4)
    timer.enabled = true
    timer.close
    frames(world, 5)
    count.should eq(4)
  end

  it "cancels callbacks whose owner is destroyed and validates intervals" do
    world = Garnet::World.new
    owner = world.spawn
    fired = false
    registration = world.after(100.milliseconds, owner: owner) { fired = true }
    world.destroy(owner)
    frames(world, 3)
    fired.should be_false
    registration.closed?.should be_true
    expect_raises(ArgumentError) { world.every(0.seconds) { } }
    expect_raises(ArgumentError) { world.after(-1.seconds) { } }
  end

  it "respects time scale, real time and the fixed clock" do
    world = Garnet::World.new(fixed_seconds: 0.05_f32)
    scaled = real = fixed = 0
    world.every(100.milliseconds) { scaled += 1 }
    world.every(100.milliseconds, clock: :real) { real += 1 }
    world.every(100.milliseconds, clock: :fixed) { fixed += 1 }
    world.game_time.pause
    frames(world, 4)
    {scaled, real, fixed}.should eq({0, 4, 0})
    world.game_time.resume
    world.game_time.scale.should eq(1.0)
    world.game_time.scale = 0.5
    frames(world, 4)
    {scaled, real, fixed}.should eq({2, 8, 2})
    world.game_time.real_elapsed.should be_close(0.8.seconds, 1.millisecond)
    world.game_time.elapsed.should be_close(0.2.seconds, 1.millisecond)
    expect_raises(ArgumentError) { world.game_time.scale = -1 }
  end

  it "belongs to the plugin that scheduled it during build" do
    world = Garnet::World.new
    count = 0
    world.add_plugin(OwnerPlugin.new(->{ count += 1; nil }))
    frames(world, 2)
    count.should eq(2)
    world.remove_plugin(OwnerPlugin)
    frames(world, 2)
    count.should eq(2)
  end

  it "ticks Timer components, emitting TimerFinished" do
    world = Garnet::World.new
    once = world.spawn(Garnet::Timer.new(250.milliseconds, tag: "once"))
    loop = world.spawn(Garnet::Timer.new(100.milliseconds, repeat: true))
    finished = [] of String?
    world.schedule.add(:update, name: "spec.read") do |w, _|
      w.events(Garnet::TimerFinished) { |event| finished << event.tag }
    end
    frames(world, 3)
    finished.count("once").should eq(1)
    finished.count(nil).should eq(3)
    once[Garnet::Timer].finished?.should be_true
    once[Garnet::Timer].just_finished?.should be_true
    frames(world, 1)
    once[Garnet::Timer].just_finished?.should be_false
    once.mut(Garnet::Timer).reset
    once[Garnet::Timer].progress.should eq(0.0)
    loop.mut(Garnet::Timer).pause
    frames(world, 3)
    finished.count(nil).should eq(4)
    loop[Garnet::Timer].paused?.should be_true
    loop[Garnet::Timer].remaining.should be <= 100.milliseconds
  end

  it "gates actions with Cooldown and emits CooldownReady" do
    world = Garnet::World.new
    gun = world.spawn(Garnet::Cooldown.new(200.milliseconds, tag: "gun"))
    world.frame(STEP)
    gun.mut(Garnet::Cooldown).trigger.should be_true
    gun.mut(Garnet::Cooldown).trigger.should be_false
    gun[Garnet::Cooldown].ready?.should be_false
    frames(world, 1)
    gun[Garnet::Cooldown].progress.should be_close(0.5, 1e-6)
    frames(world, 1)
    gun[Garnet::Cooldown].ready?.should be_true
    world.events(Garnet::CooldownReady).map(&.tag).should eq(["gun"])
    Garnet::Cooldown.new(1.second, ready: false).ready?.should be_false
  end

  it "destroys entities when their Lifetime runs out" do
    world = Garnet::World.new
    spark = world.spawn(Garnet::Lifetime.new(250.milliseconds))
    child = Garnet::Entity.new
    world.adopt(child, spark)
    frames(world, 2)
    spark.dead?.should be_false
    spark[Garnet::Lifetime].progress.should be_close(0.8, 1e-6)
    frames(world, 1)
    spark.dead?.should be_true
    child.dead?.should be_true
    world.events(Garnet::LifetimeExpired).size.should eq(1)
  end

  it "keeps fixed-clock components in lockstep with fixed updates" do
    world = Garnet::World.new(fixed_seconds: 0.1_f32)
    timer = world.spawn(Garnet::Timer.new(300.milliseconds, clock: :fixed))
    world.frame(0.25_f32)
    timer[Garnet::Timer].elapsed.should be_close(200.milliseconds, 1.microsecond)
    world.frame(0.06_f32)
    timer[Garnet::Timer].finished?.should be_true
  end
end

class OwnerPlugin
  include Garnet::Plugin

  def initialize(@tick : Proc(Nil))
  end

  def build(world : Garnet::World) : Nil
    world.every(100.milliseconds) { @tick.call }
  end
end
