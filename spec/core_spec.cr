require "spec"
require "../src/garnet-ecs"

module CoreSpec
  struct Position < Garnet::Component
    getter x : Float32, y : Float32

    def initialize(@x = 0_f32, @y = 0_f32)
    end

    def nudge! : Nil
      @x += 100
    end
  end

  struct Velocity < Garnet::Component
    getter dx : Float32, dy : Float32

    def initialize(@dx = 1_f32, @dy = 0_f32)
    end
  end

  struct Frozen < Garnet::Component
  end

  struct Health < Garnet::Component
    getter points : Int32

    def initialize(@points = 10)
    end
  end

  class Score
    property points = 0
  end

  record Hit, amount : Int32

  enum Screen
    Title
    Playing
    Paused
  end

  class Counter
    include Garnet::Plugin
    getter closed = false
    getter calls = 0

    def build(world : Garnet::World) : Nil
      world.add_resource(Score.new)
      world.schedule.add(:update, name: "counter") { |_, _| @calls += 1 }
    end

    def close(world : Garnet::World) : Nil
      @closed = true
    end
  end

  class Dependent
    include Garnet::Plugin

    def build(world : Garnet::World) : Nil
      world.require_plugin(Counter)
    end
  end
end

include CoreSpec

describe Garnet::Mut do
  it "writes field assignments and mutating methods back through queries" do
    world = Garnet::World.new
    mover = world.spawn(Position.new, Velocity.new(2, 3))
    world.spawn(Position.new(5, 5))

    world.query(Garnet::Mut(Position), Velocity) do |_, position, velocity|
      position.x += velocity.dx
      position.y = velocity.dy
    end
    mover[Position].should eq(Position.new(2, 3))

    mover.mut(Position).nudge!
    mover[Position].x.should eq(102)
    mover.mut(Position).set(y: 7)
    mover[Position].y.should eq(7)
  end

  it "records a new revision only when a value changes" do
    world = Garnet::World.new
    entity = world.spawn(Position.new)
    before = world.revision?(entity, Position)
    entity.mut(Position).x
    world.revision?(entity, Position).should eq(before)
    entity.mut(Position).x = 4
    world.revision?(entity, Position).not_nil!.should be > before.not_nil!
  end

  it "edits detached builder components" do
    builder = Garnet::Entity.new
    builder << Position.new
    builder.mut(Position).x = 3
    builder[Position].x.should eq(3)
  end
end

describe "Component#copy_with" do
  it "replaces named fields and converts numbers to the field type" do
    Position.new(1, 2).copy_with(y: 9).should eq(Position.new(1, 9))
    Health.new.copy_with(points: 3_i64).points.should eq(3)
  end
end

describe "World#query" do
  it "matches any number of components with has, without and first?" do
    world = Garnet::World.new
    a = world.spawn(Position.new, Velocity.new, Health.new)
    world.spawn(Position.new, Velocity.new, Health.new, Frozen.new)
    world.spawn(Position.new, Health.new)

    seen = [] of Garnet::Entity
    world.query(Position, Velocity, Health, without: {Frozen}) { |entity, _, _, _| seen << entity }
    seen.should eq([a])

    count = 0
    world.query(Health, has: {Velocity}) { count += 1 }
    count.should eq(2)

    match = world.first?(Velocity, without: {Frozen}).not_nil!
    match[0].should eq(a)
    world.first?(Frozen, Velocity, without: {Health}).should be_nil
    world.count(Health).should eq(3)
  end

  it "filters by components changed since the running system last ran" do
    world = Garnet::World.new
    moved = world.spawn(Position.new)
    world.spawn(Position.new)
    reported = [] of Array(Garnet::Entity)
    world.schedule.add(:post_update) do |w, _|
      changed = [] of Garnet::Entity
      w.query(Position, changed: {Position}) { |entity, _| changed << entity }
      reported << changed
    end

    world.frame(0_f32)
    reported.last.size.should eq(2)
    world.frame(0_f32)
    reported.last.should be_empty
    moved.mut(Position).x = 1
    world.frame(0_f32)
    reported.last.should eq([moved])
  end
end

describe "World resources" do
  it "stores one value per type" do
    world = Garnet::World.new
    world.resource?(Score).should be_nil
    score = world.resource(Score) { Score.new }
    world.resource(Score).points += 2
    score.points.should eq(2)
    world.remove_resource(Score).should be(score)
    expect_raises(Garnet::World::Error, /Score/) { world.resource(Score) }
  end
end

describe "World events" do
  it "delivers each event once to each system and expires after a frame" do
    world = Garnet::World.new
    received = [] of Int32
    world.schedule.add(:update, order: 1) { |w, _| w.events(Hit) { |hit| received << hit.amount } }
    world.schedule.add(:update, order: 2) { |w, _| w.emit(Hit.new(received.size + 1)) }

    world.frame(0_f32)
    received.should be_empty
    world.frame(0_f32)
    received.should eq([1])
    world.frame(0_f32)
    received.should eq([1, 2])

    world.emit(Hit.new(9))
    world.events(Hit).map(&.amount).should contain(9)
    world.frame(0_f32)
    world.frame(0_f32)
    world.frame(0_f32)
    world.events(Hit).map(&.amount).should_not contain(9)
  end
end

describe "World observers" do
  it "reports added and removed components, including adopted builders and destruction" do
    world = Garnet::World.new
    added = [] of Int32
    removed = [] of Int32
    world.on_add(Health) { |_, health| added << health.points }
    world.on_remove(Health) { |_, health| removed << health.points }

    entity = world.spawn(Health.new(1))
    entity << Health.new(2)
    parent = Garnet::Entity.new
    child = Garnet::Entity.new
    child << Health.new(3)
    parent << child
    world.adopt(parent)
    added.should eq([1, 3])

    entity.delete(Health)
    world.destroy(parent)
    removed.should eq([2, 3])
  end
end

describe "World states" do
  it "runs systems only in the active state and calls transition hooks" do
    world = Garnet::World.new
    world.add_state(Screen::Title)
    log = [] of String
    screens = world.state(Screen)
    screens.on_enter(Screen::Title) { log << "enter title" }
    screens.on_exit(Screen::Title) { log << "exit title" }
    screens.on_enter(Screen::Playing) { log << "enter playing" }
    screens.on_pause(Screen::Playing) { log << "pause playing" }
    screens.on_resume(Screen::Playing) { log << "resume playing" }
    world.schedule.add(:update, in_state: Screen::Playing) { log << "play" }

    world.frame(0_f32)
    screens.set(Screen::Playing)
    world.frame(0_f32)
    screens.push(Screen::Paused)
    world.frame(0_f32)
    screens.stack.should eq([Screen::Playing, Screen::Paused])
    screens.pop
    world.frame(0_f32)

    log.should eq(["enter title", "exit title", "enter playing", "play", "pause playing", "resume playing", "play"])
  end
end

describe Garnet::Plugin do
  it "owns its registrations, installs dependencies once and closes with the world" do
    world = Garnet::World.new
    world.add_plugin(Dependent.new)
    counter = world.plugin(Counter)
    world.require_plugin(Counter).should be(counter)
    expect_raises(Garnet::World::Error) { world.add_plugin(Counter.new) }

    world.frame(0_f32)
    counter.calls.should eq(1)
    world.remove_plugin(Counter)
    counter.closed.should be_true
    world.frame(0_f32)
    counter.calls.should eq(1)

    again = world.add_plugin(Counter.new)
    world.close
    again.closed.should be_true
  end
end

describe Garnet::Schedule do
  it "runs startup once, then phases in frame order" do
    world = Garnet::World.new(fixed_seconds: 0.5_f32)
    order = [] of Symbol
    {% for phase in %i(render prepare_render audio post_update update fixed_update input startup) %}
      world.schedule.add({{phase}}) { order << {{phase}} }
    {% end %}
    world.frame(0.5_f32)
    world.frame(0.25_f32)
    order.should eq(%i(startup input fixed_update update post_update audio prepare_render render input update post_update audio prepare_render render))
    world.schedule.fixed_alpha.should eq(0.5_f32)
  end

  it "names, disables and lists systems, and defers registration during a frame" do
    world = Garnet::World.new
    calls = [] of Symbol
    world.schedule.add(:update, name: "late") do |w, _|
      calls << :late
      w.schedule.add(:post_update, name: "added") { calls << :added }
    end
    world.frame(0_f32)
    calls.should eq([:late, :added])
    world.schedule.disable("late").should be_true
    world.frame(0_f32)
    calls.should eq([:late, :added, :added])
    names = world.schedule.systems.map(&.name)
    names.should contain("late")
    names.should contain("garnet.entity_updates")
  end
end

describe "World#run" do
  it "drives a world until the driver stops or exit is requested, then closes it" do
    world = Garnet::World.new
    expect_raises(Garnet::World::Error, /Driver/) { world.run }

    world = Garnet::World.new
    frames = 0
    world.schedule.add(:update) { |w, _| w.exit if (frames += 1) == 3 }
    world.driver = Garnet::HeadlessDriver.new
    world.run
    frames.should eq(3)
    world.closed?.should be_true
  end
end

describe "World inspection" do
  it "lists roots, names and components" do
    world = Garnet::World.new
    root = world.spawn(Garnet::Name.new("root"), Position.new)
    child = world.spawn(Health.new, parent: root)
    world.roots.should eq([root])
    world.find?("root").should eq(root)
    root.name?.should eq("root")
    names = [] of String
    world.each_component(root) { |name, _| names << name }
    names.sort.should eq(["CoreSpec::Position", "Garnet::Name"])
    world.entity_count.should eq(2)
    world.reparent(child, nil)
    world.roots.should eq([root, child])
    world.destroy(root)
    world.roots.should eq([child])
  end
end
