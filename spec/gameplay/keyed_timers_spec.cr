require "./spec_helper"

include GameplaySpec

describe Garnet::Timers do
  it "holds several named timers on one entity and emits keyed finish events" do
    world = Garnet::World.new
    hunter = world.spawn
    hunter.timers[:ward].start(350.milliseconds)
    hunter.timers[:wound].start(100.milliseconds)
    hunter.timers[:recoil].start(0.25)
    hunter.timers.keys.should eq([:ward, :wound, :recoil])
    hunter.timers[:ward].running?.should be_true
    hunter.timers[:notice].running?.should be_false
    hunter.timers[:notice].remaining.should eq(Time::Span.zero)

    finished = [] of Symbol
    world.on_event(Garnet::TimersFinished) { |event| finished << event.key if event.entity == hunter }
    frames(world, 1)
    finished.should eq([:wound])
    hunter.timers[:wound].finished?.should be_true
    hunter.timers[:wound].just_finished?.should be_true
    hunter.timers[:ward].remaining_seconds.should be_close(0.25, 1e-6)
    hunter.timers[:ward].progress.should be_close(0.1 / 0.35, 1e-6)
    frames(world, 2)
    finished.should eq([:wound, :recoil])
    frames(world, 1)
    finished.should eq([:wound, :recoil, :ward])
    hunter.timers[:wound].just_finished?.should be_false
  end

  it "restarts, pauses, resets, repeats and stops keys independently" do
    world = Garnet::World.new
    entity = world.spawn
    count = 0
    world.on_event(Garnet::TimersFinished) { |event| count += 1 if event.key == :pulse }
    entity.timers[:pulse].start(100.milliseconds, repeat: true)
    entity.timers[:fuse].start(1.second)
    world.frame(0.35_f32)
    count.should eq(3)
    entity.timers[:pulse].remaining_seconds.should be_close(0.05, 1e-6)

    entity.timers[:fuse].pause
    frames(world, 3)
    entity.timers[:fuse].paused?.should be_true
    entity.timers[:fuse].remaining_seconds.should be_close(0.65, 1e-6)
    entity.timers[:fuse].resume
    entity.timers[:fuse].reset
    entity.timers[:fuse].remaining.should eq(1.second)
    entity.timers[:fuse].start(2.seconds)
    entity.timers[:fuse].duration.should eq(2.seconds)

    entity.timers[:pulse].stop
    entity.timers.keys.should eq([:fuse])
    expect_raises(ArgumentError) { entity.timers[:bad].start(0.seconds, repeat: true) }
  end

  it "is a value: copies don't share state and Mut writes mark it changed" do
    world = Garnet::World.new
    entity = world.spawn(Garnet::Timers.new)
    copy = entity[Garnet::Timers]
    entity.timers[:a].start(1.second)
    copy.includes?(:a).should be_false

    changed = 0
    world.schedule.add(:post_update, name: "watch") do |w, _|
      w.query(Garnet::Timers, changed: {Garnet::Timers}) { changed += 1 }
    end
    frames(world, 1)
    changed.should eq(1)
    world.query(Garnet::Mut(Garnet::Timers)) { |_, timers| timers.start(:b, 2.seconds) }
    entity[Garnet::Timers].includes?(:b).should be_true
  end

  it "limits the keys it holds inline" do
    timers = Garnet::Timers.new
    {:a, :b, :c, :d, :e, :f, :g, :h}.each { |key| timers.start(key, 1.second) }
    timers.keys.size.should eq(Garnet::Timers::CAPACITY)
    expect_raises(ArgumentError) { timers.start(:overflow, 1.second) }
  end

  it "advances manual keys only when the owner ticks them" do
    world = Garnet::World.new
    actor = world.spawn
    actor.timers[:attack].start(0.38, clock: :manual)
    actor.timers[:flash].start(100.milliseconds)
    finished = [] of Symbol
    world.on_event(Garnet::TimersFinished) { |event| finished << event.key }
    frames(world, 5)
    actor.timers[:attack].remaining_seconds.should eq(0.38)
    finished.should eq([:flash])

    dt = 1.0 / 60
    expected = 0.38
    3.times do
      actor.timers.tick(dt)
      expected -= dt
    end
    # Manual ticks subtract exactly like a hand-written counter.
    actor.timers[:attack].remaining_seconds.should eq(expected)
    actor.timers.tick(1.second)
    actor.timers[:attack].remaining_seconds.should eq(0.0)
    actor.timers[:attack].finished?.should be_true
    finished.should eq([:flash, :attack])
  end
end

describe Garnet::Clock do
  it "lets systems tick manual Timer, Cooldown and Lifetime components" do
    world = Garnet::World.new
    entity = world.spawn(Garnet::Timer.new(200.milliseconds, clock: :manual),
      Garnet::Cooldown.new(100.milliseconds, ready: false, clock: :manual),
      Garnet::Lifetime.new(50.milliseconds, clock: :manual))
    frames(world, 10)
    entity.dead?.should be_false
    entity[Garnet::Timer].elapsed.should eq(Time::Span.zero)
    entity.mut(Garnet::Timer).tick(0.25).should eq(1)
    entity[Garnet::Timer].finished?.should be_true
    entity.mut(Garnet::Cooldown).tick(100.milliseconds).should be_true
    entity.mut(Garnet::Lifetime).tick(0.05_f32).should be_true
    entity.dead?.should be_false
    world.game_time.delta_seconds(:manual).should eq(0.0)
  end

  it "rejects the manual clock for callbacks, tweens and scripts" do
    world = Garnet::World.new
    entity = world.spawn(Transform.new)
    expect_raises(ArgumentError, /Manual/) { world.after(1.second, clock: :manual) { } }
    expect_raises(ArgumentError, /Manual/) { world.every(1.second, clock: :manual) { } }
    expect_raises(ArgumentError, /Manual/) { entity.tween(Transform, to: {x: 1}, over: 1.second, clock: :manual) }
    expect_raises(ArgumentError, /Manual/) { world.script(clock: :manual) { |s| s.wait 1.second } }
  end
end
