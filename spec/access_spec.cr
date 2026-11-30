require "spec"
require "../src/garnet-ecs"

module AccessSpec
  struct Body < Garnet::Component
    getter x : Float32, y : Float32, hp : Int32

    def initialize(@x = 0_f32, @y = 0_f32, @hp = 10)
    end
  end

  struct Brain < Garnet::Component
    getter alerted : Bool, target : Garnet::EntityHandle?

    def initialize(@alerted = false, @target = nil)
    end
  end

  struct Pickup < Garnet::Component
    getter cell : Tuple(Int32, Int32)

    def initialize(@cell)
    end
  end

  struct Seat < Garnet::Component
    getter number : Int32

    def initialize(@number)
    end
  end

  record Ping, value : Int32

  enum Menu
    Title
    Playing
    Paused
  end
end

include AccessSpec

describe "World#with" do
  it "reads and writes several components of one entity in place" do
    world = Garnet::World.new
    entity = world.spawn(Body.new(1, 2), Brain.new)
    revision = world.revision?(entity, Body).not_nil!
    world.with(entity, Garnet::Mut(Body), Garnet::Mut(Brain)) do |body, brain|
      body.x += 4
      body.hp -= 3
      brain.alerted = true
    end
    entity[Body].should eq(Body.new(5, 2, 7))
    entity[Brain].alerted.should be_true
    world.revision?(entity, Body).not_nil!.should be > revision
    entity.with(Body) { |body| body.y }.should eq(2)
    expect_raises(KeyError, /Pickup/) { entity.with(Pickup) { } }
    entity.with?(Pickup) { raise "unreachable" }.should be_false
  end
end

describe "World#commit" do
  it "makes a system's own spawns visible before the phase ends" do
    world = Garnet::World.new
    seen = [] of Int32
    world.schedule.add(:update) do |w, _|
      w.spawn(Seat.new(1))
      seen << w.count(Seat) # systems see their own spawns immediately
      w.spawn_now(Seat.new(w.count(Seat) + 1))
      seen << w.count(Seat)
      w.query(Seat) { expect_raises(Garnet::World::Error, /iterating/) { w.commit } }
    end
    world.frame(0_f32)
    seen.should eq([1, 2])
  end

  it "keeps insertion order after removals when asked" do
    world = Garnet::World.new
    world.keep_order(Seat)
    entities = (1..5).map { |number| world.spawn(Seat.new(number)) }
    world.destroy(entities[1])
    numbers = [] of Int32
    world.query(Seat) { |_, seat| numbers << seat.number }
    numbers.should eq([1, 3, 4, 5])
  end
end

describe "World events" do
  it "calls on_event observers for every emission" do
    world = Garnet::World.new
    log = [] of Int32
    registration = world.on_event(Ping) { |ping| log << ping.value }
    3.times { |frame| world.emit(Ping.new(frame)); world.frame(0_f32) }
    registration.close
    world.emit(Ping.new(9))
    log.should eq([0, 1, 2])
  end

  it "keeps events until a slow fixed tick has read them" do
    world = Garnet::World.new(fixed_seconds: 0.1_f32)
    seen = [] of Int32
    world.schedule.add(:fixed_update) { |w, _| w.events(Ping) { |ping| seen << ping.value } }
    world.schedule.add(:update) { |w, _| w.emit(Ping.new(w.schedule.frame_count.to_i)) }
    6.times { world.frame(1_f32 / 60) }
    world.frame(0.1_f32)
    seen.should eq([0, 1, 2, 3, 4, 5])
  end
end

describe "World#index" do
  it "follows insertions, Mut changes, removals and destruction" do
    world = Garnet::World.new
    cells = world.index(Pickup) { |pickup| pickup.cell }
    a = world.spawn(Pickup.new({1, 1}))
    b = world.spawn(Pickup.new({1, 1}))
    c = world.spawn(Pickup.new({2, 3}))
    cells[{1, 1}].should eq([a, b])
    cells.first?({2, 3}).should eq(c)
    b.mut(Pickup).cell = {2, 3}
    cells[{1, 1}].should eq([a])
    cells.count({2, 3}).should eq(2)
    world.destroy(c)
    a.delete(Pickup)
    cells.includes?({1, 1}).should be_false
    cells[{2, 3}].should eq([b])
    cells.key?(b).should eq({2, 3})
  end
end

describe "entity references" do
  it "resolve while alive and become nil after destruction" do
    world = Garnet::World.new
    target = world.spawn(Body.new)
    hunter = world.spawn(Brain.new(target: target.ref))
    hunter[Brain].target.not_nil!.resolve?(world).should eq(target)
    world.destroy(target)
    hunter[Brain].target.not_nil!.alive?(world).should be_false
  end
end

describe "immediate state changes" do
  it "applies set!, push! and pop! before returning" do
    world = Garnet::World.new
    menu = world.add_state(Menu::Title)
    log = [] of String
    menu.on_enter(Menu::Playing) { log << "enter playing" }
    menu.on_pause(Menu::Playing) { log << "pause playing" }
    menu.set!(Menu::Playing)
    menu.current.should eq(Menu::Playing)
    menu.push!(Menu::Paused)
    menu.current.should eq(Menu::Paused)
    menu.pop!
    menu.current.should eq(Menu::Playing)
    log.should eq(["enter playing", "pause playing"])
  end
end

describe "frame clocks" do
  it "accumulates Float64 deltas without Float32 drift" do
    world = Garnet::World.new(fixed_seconds: 0.25_f32)
    ticks = 0
    world.schedule.add(:fixed_update) { ticks += 1 }
    4000.times { world.frame(0.000_25) }
    ticks.should eq(4)
  end

  it "runs one fixed tick per HeadlessDriver frame by default" do
    world = Garnet::World.new(fixed_seconds: 0.14_f32)
    ticks = 0
    world.schedule.add(:fixed_update) { ticks += 1 }
    world.driver = Garnet::HeadlessDriver.new(frames: 5)
    world.run
    ticks.should eq(5)
  end
end

describe "Entity#with on builders" do
  it "reads and writes a detached entity's own components" do
    builder = Garnet::Entity.new
    builder << Body.new(1, 2)
    builder.with(Garnet::Mut(Body)) { |body| body.x += 3 }
    builder[Body].x.should eq(4)
    builder.with?(Brain) { raise "unreachable" }.should be_false
    expect_raises(KeyError) { builder.with(Brain) { } }
  end
end

describe "Schedule#frame_seconds" do
  it "keeps the frame delta's Float64 precision" do
    world = Garnet::World.new
    world.frame(0.1)
    world.schedule.frame_seconds.should eq(0.1)
  end
end
