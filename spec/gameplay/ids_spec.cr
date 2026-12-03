require "./spec_helper"

include GameplaySpec

# Runs the same tween and script simulation on a fresh world and returns
# every id it hands out, in a fixed order, plus the finished events' ids.
private def simulate_ids : NamedTuple(started: Array(UInt64), finished: Array(UInt64), scripts: Array(UInt64))
  world = Garnet::World.new
  ship = world.spawn(Transform.new)
  started = [] of UInt64
  first = ship.tween(Transform, to: {x: 10}, over: 200.milliseconds)
  child = nil.as(Garnet::Tween?)
  group = world.tween_sequence do |sequence|
    child = sequence.tween(ship, Transform, by: {y: 5}, over: 100.milliseconds)
    sequence.wait 100.milliseconds
  end
  value = world.tween(from: 0.0, to: 1.0, over: 100.milliseconds) { |_value| }
  started.concat([first.id, child.try(&.id) || 0_u64, group.id, value.id])
  script = world.script do |steps|
    steps.tween(over: 100.milliseconds) { |_amount| }
    steps.wait 100.milliseconds
  end
  second = world.script(&.wait(100.milliseconds))
  finished = [] of UInt64
  scripts = [script.id, second.id]
  8.times do
    frames(world, 1)
    finished.concat(world.events(Garnet::TweenFinished).map(&.id))
    scripts.concat(world.events(Garnet::ScriptFinished).map(&.id))
  end
  {started: started, finished: finished.uniq, scripts: scripts[0, 2] + scripts[2..].uniq}
end

describe "Garnet tween and script ids" do
  it "numbers tweens and scripts per world, so identical simulations match" do
    a = simulate_ids
    b = simulate_ids
    a.should eq(b)
    # A group's children are numbered when the group starts, before the group.
    a[:started].should eq([1_u64, 2_u64, 4_u64, 5_u64])
    a[:scripts][0, 2].should eq([1_u64, 2_u64])
    a[:finished].should_not be_empty
    a[:finished].should contain(1_u64)
    a[:finished].should contain(4_u64)
    # The tween inside the script is numbered when its step starts.
    a[:finished].should contain(6_u64)
    a[:scripts][2..].sort.should eq([1_u64, 2_u64])
  end

  it "keeps a tween's id when it restarts" do
    world = Garnet::World.new
    tween = world.tween(over: 100.milliseconds) { |_amount| }
    id = tween.id
    frames(world, 2)
    tween.finished?.should be_true
    world.tweens.start(tween)
    tween.id.should eq(id)
  end

  it "leaves ids unassigned until a tween or script starts" do
    world = Garnet::World.new
    tween = Garnet::BlockTween.new(->(_amount : Float64) { }, nil, 1.second, Time::Span.zero, 0, false, Garnet::Animation::Ease::Linear, Garnet::Clock::Frame, nil)
    tween.id.should eq(0_u64)
    world.tweens.start(tween).id.should eq(1_u64)
  end
end
