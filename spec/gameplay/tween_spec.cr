require "./spec_helper"

include GameplaySpec

describe "Garnet component tweens" do
  it "tweens several fields with easing and emits TweenFinished" do
    world = Garnet::World.new
    ship = world.spawn(Transform.new)
    tween = ship.tween(Transform, to: {x: 100, scale: 3, layer: 10}, over: 1.second, ease: :in_quad, tag: "fly")
    frames(world, 5)
    transform = ship[Transform]
    transform.x.should be_close(25_f32, 1e-3)
    transform.scale.should be_close(1.5, 1e-6)
    transform.layer.should eq(3)
    tween.finished?.should be_false
    frames(world, 6)
    ship[Transform].should eq(Transform.new(100, 0, 3.0, 10))
    tween.finished?.should be_true
    events = world.events(Garnet::TweenFinished)
    events.size.should eq(1)
    events[0].tag.should eq("fly")
    events[0].entity.should be(ship)
    events[0].id.should eq(tween.id)
    world.tweens.size.should eq(0)
  end

  it "accepts custom curves, explicit from values and delays that read start values late" do
    world = Garnet::World.new
    box = world.spawn(Transform.new(x: 0))
    bezier = Garnet::Animation::CubicBezier.new(0.0, 0.0, 1.0, 1.0)
    box.tween(Transform, to: {x: 10}, over: 200.milliseconds)
    late = box.tween(Transform, by: {x: 5}, over: 200.milliseconds, delay: 200.milliseconds, ease: bezier)
    frames(world, 2)
    box[Transform].x.should be_close(10_f32, 1e-4)
    frames(world, 2)
    box[Transform].x.should be_close(15_f32, 1e-4)
    late.finished?.should be_true

    box.tween(Transform, from: {y: 50}, to: {y: 60}, over: 1.second)
    world.frame(STEP)
    box[Transform].y.should be_close(51_f32, 1e-4)
  end

  it "repeats, yoyos, pauses and closes" do
    world = Garnet::World.new
    lamp = world.spawn(Transform.new)
    pulse = lamp.tween(Transform, to: {x: 10}, over: 200.milliseconds, repeat: 1, yoyo: true)
    frames(world, 1)
    lamp[Transform].x.should be_close(5_f32, 1e-4)
    frames(world, 2)
    lamp[Transform].x.should be_close(5_f32, 1e-4)
    pulse.paused = true
    frames(world, 3)
    lamp[Transform].x.should be_close(5_f32, 1e-4)
    pulse.paused = false
    frames(world, 2)
    lamp[Transform].x.should eq(0_f32)
    pulse.finished?.should be_true

    forever = lamp.tween(Transform, to: {y: 1}, over: 100.milliseconds, repeat: Garnet::Tween::FOREVER)
    forever.total.should be_nil
    frames(world, 25)
    forever.finished?.should be_false
    forever.close
    frames(world, 1)
    world.tweens.size.should eq(0)
    world.events(Garnet::TweenFinished).size.should eq(0)

    # Restarting a closed tween before it leaves the runner queues it once.
    lamp.mut(Transform).x = 0
    again = lamp.tween(Transform, to: {x: 10}, over: 1.second)
    again.close
    world.tweens.start(again)
    world.tweens.start(again)
    frames(world, 1)
    lamp[Transform].x.should be_close(1_f32, 1e-4)
  end

  it "stops when the entity is destroyed or loses the component, and cancels by entity or tag" do
    world = Garnet::World.new
    a = world.spawn(Transform.new)
    b = world.spawn(Transform.new)
    c = world.spawn(Transform.new)
    ta = a.tween(Transform, to: {x: 1}, over: 1.second)
    tb = b.tween(Transform, to: {x: 1}, over: 1.second)
    tc = c.tween(Transform, to: {x: 1}, over: 1.second, tag: "ui")
    td = c.tween(Transform, to: {y: 1}, over: 1.second)
    world.destroy(a)
    b.delete(Transform)
    world.frame(STEP)
    ta.closed?.should be_true
    tb.closed?.should be_true
    world.tweens.cancel("ui").should eq(1)
    tc.closed?.should be_true
    c.cancel_tweens.should eq(1)
    td.closed?.should be_true
  end

  it "interpolates custom value types and rejects relative tweens they cannot add" do
    world = Garnet::World.new
    sprite = world.spawn(Sprite.new)
    sprite.tween(Sprite, to: {tint: Tint.new(1, 0.5)}, over: 200.milliseconds)
    frames(world, 1)
    sprite[Sprite].tint.r.should be_close(0.5_f32, 1e-5)
    expect_raises(Garnet::Error, /relatively/) do
      sprite.tween(Sprite, by: {tint: Tint.new(1, 1)}, over: 1.second)
    end
  end

  it "tweens arbitrary values through blocks and on_finish callbacks" do
    world = Garnet::World.new
    seen = [] of Float64
    colors = [] of Tint
    world.tween(400.milliseconds, ease: :linear) { |t| seen << t }
      .on_finish { seen << -1.0 }
    world.tween(from: Tint.new(0, 0), to: Tint.new(1, 1), over: 200.milliseconds) { |tint| colors << tint }
    frames(world, 4)
    seen.map(&.round(3)).should eq([0.25, 0.5, 0.75, 1.0, -1.0])
    colors.last.should eq(Tint.new(1, 1))
    expect_raises(ArgumentError) { world.tween(-1.seconds) { } }
  end

  it "runs on the real clock while the game is paused" do
    world = Garnet::World.new
    menu = world.spawn(Transform.new)
    actor = world.spawn(Transform.new)
    menu.tween(Transform, to: {x: 10}, over: 200.milliseconds, clock: :real)
    actor.tween(Transform, to: {x: 10}, over: 200.milliseconds)
    world.game_time.pause
    frames(world, 2)
    menu[Transform].x.should eq(10_f32)
    actor[Transform].x.should eq(0_f32)
  end

  it "plays sequences and parallel groups with callbacks, repeat and yoyo" do
    world = Garnet::World.new
    coin = world.spawn(Transform.new)
    calls = 0
    group = world.tween_sequence(repeat: 1, tag: "bob") do |s|
      s.tween(coin, Transform, by: {y: -10}, over: 200.milliseconds)
      s.call { calls += 1 }
      s.parallel do |p|
        p.tween(coin, Transform, by: {y: 10}, over: 200.milliseconds)
        p.tween(coin, Transform, to: {x: 4}, over: 100.milliseconds)
      end
      s.wait 100.milliseconds
    end
    group.total.should eq(1.second)
    frames(world, 2)
    coin[Transform].y.should be_close(-10_f32, 1e-4)
    calls.should eq(1)
    frames(world, 1)
    coin[Transform].y.should be_close(-5_f32, 1e-4)
    coin[Transform].x.should be_close(4_f32, 1e-4)
    frames(world, 2)
    coin[Transform].y.should be_close(0_f32, 1e-4)
    frames(world, 2)
    coin[Transform].y.should be_close(-10_f32, 1e-4)
    calls.should eq(2)
    frames(world, 4)
    group.finished?.should be_true
    coin[Transform].y.should be_close(0_f32, 1e-4)
    world.events(Garnet::TweenFinished).map(&.tag).should eq(["bob"])

    swing = world.spawn(Transform.new)
    yoyo = world.tween_parallel(yoyo: true, repeat: 1) do |p|
      p.tween(swing, Transform, to: {x: 10}, over: 200.milliseconds)
    end
    frames(world, 3)
    swing[Transform].x.should be_close(5_f32, 1e-4)
    frames(world, 1)
    swing[Transform].x.should eq(0_f32)
    yoyo.finished?.should be_true
    expect_raises(Garnet::Error, /forever/) do
      world.tween_sequence { |s| s.tween(swing, Transform, to: {x: 1}, over: 1.second, repeat: Garnet::Tween::FOREVER) }
    end
  end
end
