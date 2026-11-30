require "./spec_helper"

include GameplaySpec

describe Garnet::Script do
  it "runs waits, calls and tweens in order, carrying leftover time between steps" do
    world = Garnet::World.new
    title = world.spawn(Transform.new)
    log = [] of String
    script = world.script(tag: "intro") do |s|
      s.call { log << "start" }
      s.wait 150.milliseconds
      s.call { log << "shown" }
      s.tween(title, Transform, to: {x: 10}, over: 100.milliseconds)
      s.emit(Ping.new(1))
    end
    log.should be_empty
    frames(world, 1)
    log.should eq(["start"])
    frames(world, 1)
    log.should eq(["start", "shown"])
    title[Transform].x.should be_close(5_f32, 1e-4)
    frames(world, 1)
    title[Transform].x.should eq(10_f32)
    script.finished?.should be_true
    world.events(Ping).should eq([Ping.new(1)])
    world.events(Garnet::ScriptFinished).map(&.tag).should eq(["intro"])
    world.scripts.size.should eq(0)
  end

  it "waits for conditions, frames and events" do
    world = Garnet::World.new
    ready = false
    log = [] of String
    world.script do |s|
      s.wait_until { ready }
      s.call { log << "ready" }
      s.wait_frames 2
      s.call { log << "frames" }
      s.wait_for(Ping) { |ping| ping.value == 2 }
      s.call { log << "ping" }
    end
    frames(world, 3)
    log.should be_empty
    ready = true
    frames(world, 1)
    log.should eq(["ready"])
    frames(world, 2)
    log.should eq(["ready", "frames"])
    world.emit(Ping.new(1))
    frames(world, 1)
    log.size.should eq(2)
    world.emit(Ping.new(2))
    frames(world, 1)
    log.last.should eq("ping")
  end

  it "runs parallel branches, races and repeats" do
    world = Garnet::World.new
    log = [] of String
    world.script do |s|
      s.parallel do |p|
        p.wait 200.milliseconds
        p.sequence do |q|
          q.wait 100.milliseconds
          q.call { log << "half" }
        end
      end
      s.call { log << "joined" }
      s.race do |r|
        r.wait 1.second
        r.wait_until { log.size >= 2 }
      end
      s.call { log << "raced" }
      s.repeat(3) { |r| r.call { log << "again" } }
    end
    frames(world, 1)
    log.should eq(["half"])
    frames(world, 1)
    log.should eq(["half", "joined", "raced", "again", "again", "again"])
  end

  it "yields endless loops that take no time once per frame" do
    world = Garnet::World.new
    count = 0
    script = world.script do |s|
      s.repeat { |r| r.call { count += 1 } }
    end
    frames(world, 3)
    count.should eq(3)
    script.close
    frames(world, 3)
    count.should eq(3)
  end

  it "is closed when its owner is destroyed and can pause" do
    world = Garnet::World.new
    boss = world.spawn(Transform.new)
    count = 0
    script = boss.script do |s|
      s.repeat do |r|
        r.wait 100.milliseconds
        r.call { count += 1 }
      end
    end
    frames(world, 2)
    count.should eq(2)
    script.paused = true
    frames(world, 2)
    count.should eq(2)
    script.paused = false
    world.destroy(boss)
    frames(world, 2)
    script.closed?.should be_true
    count.should eq(2)
    world.events(Garnet::ScriptFinished).should be_empty
  end

  it "closes a script that raises and propagates the error" do
    world = Garnet::World.new
    script = world.script { |s| s.call { raise "boom" } }
    expect_raises(Exception, "boom") { world.frame(STEP) }
    script.closed?.should be_true
    world.frame(STEP)
  end

  it "plays block tweens and tween groups inside scripts" do
    world = Garnet::World.new
    box = world.spawn(Transform.new)
    values = [] of Float64
    world.script(clock: :real) do |s|
      s.tween(200.milliseconds) { |t| values << t }
      s.tween(from: 0.0, to: 4.0, over: 200.milliseconds) { |v| values << v }
      s.tween_sequence do |q|
        q.tween(box, Transform, to: {x: 1}, over: 100.milliseconds)
        q.tween(box, Transform, to: {x: 3}, over: 100.milliseconds)
      end
    end
    world.game_time.pause
    frames(world, 6)
    values.map(&.round(3)).should eq([0.5, 1.0, 0.0, 2.0, 4.0]) # the second tween applies its start value with the 0 s left over
    box[Transform].x.should eq(3_f32)
  end
end
