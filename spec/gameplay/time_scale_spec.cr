require "./spec_helper"

include GameplaySpec

describe "GameTime with World#time_scale" do
  it "scales Clock::Frame by both layers, leaves Clock::Real unscaled and keeps fixed steps whole" do
    world = Garnet::World.new(fixed_seconds: 0.1_f32)
    world.game_time.scale = 0.5
    world.time_scale.scale = 0.5
    fixed_ticks = 0
    world.every(100.milliseconds, clock: :fixed) { fixed_ticks += 1 }
    frames(world, 8)
    time = world.game_time
    time.real_elapsed.should be_close(800.milliseconds, 1.microsecond)
    time.elapsed.should be_close(200.milliseconds, 1.microsecond)
    # World scale halves the fixed tick count; game scale halves each tick's clock time.
    time.fixed_elapsed.should be_close(200.milliseconds, 1.microsecond)
    fixed_ticks.should eq(2)
  end

  it "holds frame timers and tweens during a hit-stop while real timers run" do
    world = Garnet::World.new
    frame = real = 0
    world.every(100.milliseconds) { frame += 1 }
    world.every(100.milliseconds, clock: :real) { real += 1 }
    world.time_scale.hit_stop(300.milliseconds)
    frames(world, 3)
    {frame, real}.should eq({0, 3})
    frames(world, 2)
    {frame, real}.should eq({2, 5})
  end
end
