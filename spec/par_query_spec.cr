require "spec"
require "../src/garnet-ecs"

module ParQuerySpec
  struct Position < Garnet::Component
    getter x : Float64, y : Float64

    def initialize(@x = 0.0, @y = 0.0)
    end
  end

  struct Velocity < Garnet::Component
    getter dx : Float64, dy : Float64

    def initialize(@dx = 0.0, @dy = 0.0)
    end
  end

  struct Frozen < Garnet::Component
  end

  struct Tagged < Garnet::Component
  end

  record Hit, amount : Int32

  def self.world(count : Int32) : Garnet::World
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(4)
    count.times do |index|
      entity = world.spawn(Position.new(index.to_f, 0.0))
      entity << Velocity.new(1.0, index.to_f) unless index % 7 == 0
      entity << Frozen.new if index % 5 == 0
      entity << Tagged.new if index % 3 == 0
    end
    world
  end
end

private alias P = ParQuerySpec::Position
private alias V = ParQuerySpec::Velocity

describe "Garnet::World#par_query" do
  it "matches query for writes, has: and without: filters" do
    serial = ParQuerySpec.world(20_000)
    parallel = ParQuerySpec.world(20_000)
    serial.query(Garnet::Mut(P), V, has: {ParQuerySpec::Tagged}, without: {ParQuerySpec::Frozen}) do |_entity, position, velocity|
      position.x += velocity.dx
      position.y += velocity.dy
    end
    visited = Atomic(Int32).new(0)
    parallel.par_query(Garnet::Mut(P), V, has: {ParQuerySpec::Tagged}, without: {ParQuerySpec::Frozen}, chunk_size: 512) do |_entity, position, velocity|
      visited.add(1)
      position.x += velocity.dx
      position.y += velocity.dy
    end
    expected = [] of {Float64, Float64}
    actual = [] of {Float64, Float64}
    serial.query(P) { |_, position| expected << {position.x, position.y} }
    parallel.query(P) { |_, position| actual << {position.x, position.y} }
    actual.should eq(expected)
    visited.get.should be > 0
  end

  it "yields the same entities and read-only values as query" do
    world = ParQuerySpec.world(5_000)
    expected = Set(Int32).new
    world.query(P, V) { |entity, _, _| expected << entity.handle.slot }
    seen = Array(Int32).new(5_000, 0) # one writer per slot
    wrong = Atomic(Int32).new(0)
    world.par_query(P, V, chunk_size: 100) do |entity, position, velocity|
      wrong.add(1) unless position.x == entity.handle.slot.to_f && velocity.dx == 1.0
      seen[entity.handle.slot] += 1
    end
    wrong.get.should eq(0)
    seen.each_with_index { |count, slot| count.should eq(expected.includes?(slot) ? 1 : 0) }
  end

  it "stamps every write in one call with one reserved revision" do
    world = ParQuerySpec.world(3_000)
    before = world.revision
    world.par_query(Garnet::Mut(P), chunk_size: 128) { |_entity, position| position.x += 1 }
    world.revision.should eq(before + 1)
    revisions = Set(UInt64).new
    world.query(P) { |entity, _| revisions << world.revision?(entity, P).not_nil! }
    revisions.should eq(Set{before + 1})
  end

  it "keeps changed: filters correct for later systems" do
    world = ParQuerySpec.world(2_000)
    changed = [] of Int32
    world.schedule.add(:update, name: "watch") do |w, _|
      w.query(P, changed: {P}) { |entity, _| changed << entity.handle.slot }
    end
    world.schedule.add(:post_update, name: "move") do |w, _|
      w.par_query(Garnet::Mut(P), V, chunk_size: 64) do |entity, position, _|
        position.x += 1 if entity.handle.slot.even?
      end
    end
    world.frame(0.0_f32)
    changed.size.should eq(2_000) # first run sees everything
    changed.clear
    world.frame(0.0_f32)
    expected = [] of Int32
    world.query(P, V) { |entity, _, _| expected << entity.handle.slot if entity.handle.slot.even? }
    changed.sort.should eq(expected.sort)
    changed.clear
    world.frame(0.0_f32)
    changed.sort.should eq(expected.sort)
  end

  it "filters by changed: inside par_query" do
    world = ParQuerySpec.world(1_000)
    world.schedule.add(:update, name: "touch") do |w, _|
      w.query(Garnet::Mut(V)) { |entity, velocity| velocity.dx = 2.0 if entity.handle.slot < 100 }
    end
    hits = Atomic(Int32).new(0)
    world.schedule.add(:post_update, name: "react") do |w, _|
      w.par_query(V, changed: {V}, chunk_size: 16) { hits.add(1) }
    end
    world.frame(0.0_f32)
    hits.set(0)
    world.frame(0.0_f32)
    expected = 0
    world.query(V) { |entity, _| expected += 1 if entity.handle.slot < 100 }
    hits.get.should eq(expected)
  end

  it "rejects structural changes, queries and stray writes, even when small enough to run sequentially" do
    [10, 20_000].each do |count|
      world = ParQuerySpec.world(count)
      other = world.spawn(P.new)
      attempts = {
        "spawn"     => ->(w : Garnet::World, e : Garnet::Entity) { w.spawn(P.new); nil },
        "create"    => ->(w : Garnet::World, e : Garnet::Entity) { w.create; nil },
        "destroy"   => ->(w : Garnet::World, e : Garnet::Entity) { w.destroy(e); nil },
        "remove"    => ->(w : Garnet::World, e : Garnet::Entity) { w.remove(e, V); nil },
        "insert"    => ->(w : Garnet::World, e : Garnet::Entity) { e << ParQuerySpec::Tagged.new; nil },
        "replace"   => ->(w : Garnet::World, e : Garnet::Entity) { e << P.new; nil },
        "mut"       => ->(w : Garnet::World, e : Garnet::Entity) { other.mut(P).x = 3; nil },
        "query"     => ->(w : Garnet::World, e : Garnet::Entity) { w.query(P) { }; nil },
        "emit"      => ->(w : Garnet::World, e : Garnet::Entity) { w.emit(ParQuerySpec::Hit.new(1)); nil },
        "resource"  => ->(w : Garnet::World, e : Garnet::Entity) { w.add_resource(1); nil },
        "par_query" => ->(w : Garnet::World, e : Garnet::Entity) { w.par_query(P) { }; nil },
      }
      attempts.each do |label, attempt|
        error = expect_raises(Garnet::World::Error) do
          world.par_query(P, V) { |entity, _, _| attempt.call(world, entity) }
        end
        error.message.not_nil!.should contain("par_query")
        world.in_par_query?.should be_false
      end
      # The world is usable again afterwards.
      world.spawn(P.new)
      world.query(P) { }
    end
  end

  it "explains how to fix a misuse" do
    world = ParQuerySpec.world(10)
    error = expect_raises(Garnet::World::Error) do
      world.par_query(P) { |entity, _| entity << P.new }
    end
    error.message.not_nil!.should contain("Mut(ParQuerySpec::Position)")
  end

  it "re-raises block failures on the calling thread" do
    world = ParQuerySpec.world(10_000)
    expect_raises(KeyError, "boom") do
      world.par_query(P, chunk_size: 100) { |entity, _| raise KeyError.new("boom") if entity.handle.slot == 4321 }
    end
    world.in_par_query?.should be_false
  end

  it "rejects a non-positive chunk_size" do
    world = ParQuerySpec.world(10)
    expect_raises(ArgumentError, /chunk_size/) { world.par_query(P, chunk_size: 0) { } }
  end

  it "does nothing for missing or empty stores" do
    world = Garnet::World.new
    calls = 0
    world.par_query(P) { calls += 1 }
    world.spawn(V.new)
    world.par_query(P, V) { calls += 1 }
    calls.should eq(0)
  end

  it "works without workers" do
    world = ParQuerySpec.world(5_000)
    world.jobs = Garnet::Jobs.new(0)
    world.par_query(Garnet::Mut(P), V, chunk_size: 10) { |_, position, velocity| position.x += velocity.dx }
    world.query(P) do |entity, position|
      slot = entity.handle.slot
      position.x.should eq(slot % 7 == 0 ? slot.to_f : slot + 1.0)
    end
  end
end

describe "Schedule access declarations" do
  it "records declarations in schedule.systems" do
    world = Garnet::World.new
    world.schedule.add(:update, name: "move", reads: {V}, writes: {P}) { }
    world.schedule.add(:update, name: "free") { }
    move = world.schedule.systems.find! { |info| info.name == "move" }
    move.access.declared?.should be_true
    move.access.reads.should eq([V.name])
    move.access.writes.should eq([P.name])
    world.schedule.systems.find! { |info| info.name == "free" }.access.declared?.should be_false
  end

  it "raises when a declaring system touches undeclared components" do
    world = ParQuerySpec.world(10)
    world.schedule.add(:update, name: "sneaky", reads: {V}) do |w, _|
      w.query(Garnet::Mut(P), V) { }
    end
    error = expect_raises(Garnet::World::Error) { world.frame(0.0_f32) }
    error.message.not_nil!.should contain(%(System "sneaky" writes ParQuerySpec::Position))
    error.message.not_nil!.should contain("Add ParQuerySpec::Position to writes:")
  end

  it "checks reads, filters and par_query" do
    world = ParQuerySpec.world(10)
    entity = world.first?(P, V).not_nil![0]
    registration = world.schedule.add(:update, name: "reader", writes: {P}) do |w, _|
      w.par_query(Garnet::Mut(P)) { }
      entity[P]
      w.query(P, without: {ParQuerySpec::Frozen}) { }
    end
    expect_raises(Garnet::World::Error, /reads ParQuerySpec::Frozen/) { world.frame(0.0_f32) }
    registration.close
    world.schedule.add(:update, name: "ok", reads: {V, ParQuerySpec::Frozen}, writes: {P}) do |w, _|
      w.par_query(Garnet::Mut(P), V, without: {ParQuerySpec::Frozen}) { |_, position, velocity| position.x += velocity.dx }
      entity.mut(P).x = 1
    end
    world.frame(0.0_f32)
    world.access.should be_nil
  end

  it "doesn't check undeclared systems" do
    world = ParQuerySpec.world(10)
    world.schedule.add(:update) { |w, _| w.query(Garnet::Mut(P), V) { } }
    world.frame(0.0_f32)
  end

  it "groups non-conflicting declared systems into batches" do
    world = Garnet::World.new
    schedule = world.schedule
    schedule.add(:post_update, name: "a", reads: {V}, writes: {P}) { }
    schedule.add(:post_update, name: "b", reads: {V}) { }
    schedule.add(:post_update, name: "c", reads: {P}) { }
    schedule.add(:post_update, name: "d") { }
    schedule.add(:post_update, name: "e", writes: {ParQuerySpec::Frozen}) { }
    schedule.batches(:post_update).map(&.map(&.name)).should eq([["a", "b"], ["c"], ["d"], ["e"]])
    a, b, c = schedule.systems.select(&.phase.post_update?).first(3).map(&.access)
    a.conflicts_with?(b).should be_false
    a.conflicts_with?(c).should be_true
    c.conflicts_with?(b).should be_false
    Garnet::Schedule::Access.undeclared.conflicts_with?(b).should be_true
  end
end
