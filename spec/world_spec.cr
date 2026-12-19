require "spec"
require "../src/garnet-ecs"

module WorldSpec
  record Visits do
    struct Position < Garnet::Component
      getter x : Int32

      def initialize(@x)
      end
    end

    struct Velocity < Garnet::Component
      getter dx : Int32

      def initialize(@dx)
      end
    end
  end
end

describe Garnet::World do
  it "queries nested concrete value types through the same components that entities read" do
    world = Garnet::World.new
    moving = world.create
    resting = world.create
    moving << WorldSpec::Visits::Position.new(2)
    moving << WorldSpec::Visits::Velocity.new(3)
    resting << WorldSpec::Visits::Position.new(7)

    visits = [] of Garnet::EntityHandle
    world.query(WorldSpec::Visits::Position, WorldSpec::Visits::Velocity) do |entity, position, velocity|
      visits << entity.handle
      entity << WorldSpec::Visits::Position.new(position.x + velocity.dx)
    end

    visits.should eq([moving.handle])
    moving[WorldSpec::Visits::Position].x.should eq(5)
    resting[WorldSpec::Visits::Position].x.should eq(7)
  end

  it "invalidates subtree handles before reusing slots" do
    world = Garnet::World.new
    root = world.create
    branch = world.create(root)
    leaf = world.create(branch)
    leaf << WorldSpec::Visits::Position.new(2)
    old = leaf.handle

    branch.kill!
    root.children.empty?.should be_true
    leaf.dead?.should be_true
    world.resolve?(old).should be_nil
    replacement = world.create(root)
    replacement.handle.slot.should eq(old.slot)
    replacement.handle.generation.should_not eq(old.generation)
    replacement[WorldSpec::Visits::Position]?.should be_nil
    Garnet::World.new.resolve?(replacement.handle).should be_nil
    expect_raises(Garnet::World::Error) { leaf << WorldSpec::Visits::Position.new(10) }
  end

  it "defers structural changes until iteration completes" do
    world = Garnet::World.new
    first = world.create
    second = world.create
    first << WorldSpec::Visits::Position.new(1)
    second << WorldSpec::Visits::Position.new(2)

    seen = [] of Int32
    world.query(WorldSpec::Visits::Position) do |entity, position|
      seen << position.x
      entity.kill!
      entity.dead?.should be_false
      entity << WorldSpec::Visits::Velocity.new(3)
      entity[WorldSpec::Visits::Velocity]?.should be_nil
      world.defer { world.create << WorldSpec::Visits::Position.new(4) }
    end

    seen.should eq([1, 2])
    seen.clear
    world.query(WorldSpec::Visits::Position) { |_, position| seen << position.x }
    seen.should eq([4, 4])
  end

  it "adopts builder subtrees without duplicating their component state" do
    world = Garnet::World.new
    root = world.create
    branch = Garnet::Entity.new
    leaf = Garnet::Entity.new
    leaf << WorldSpec::Visits::Position.new(2)
    branch << leaf
    root << branch

    leaf.parent.should eq(branch)
    world.resolve?(leaf.handle).should eq(leaf)
    expect_raises(Garnet::World::Error) { leaf << root }
    expect_raises(Garnet::World::Error) { root << Garnet::World.new.create }
    expect_raises(Garnet::World::Error) { root << leaf }

    world.reparent(leaf, root)
    root.children.to_a.should eq([branch, leaf])
    branch.children.empty?.should be_true
    root.delete(leaf)
    leaf.parent.should be_nil
    leaf[WorldSpec::Visits::Position].x.should eq(2)
  end
end

describe Garnet::Schedule do
  it "skips a closed system immediately and preserves equal-order survivors" do
    schedule = Garnet::World.new.schedule
    calls = [] of Symbol
    removed = schedule.add(:update, order: 1) { |_, _| calls << :removed }
    schedule.add(:update) do |_, _|
      calls << :first
      removed.close
      removed.close
    end
    schedule.add(:update, order: 1) { |_, _| calls << :second }
    schedule.add(:update, order: 1) { |_, _| calls << :third }

    2.times { schedule.advance(0_f32) }
    calls.should eq([:first, :second, :third] * 2)
  end

  it "keeps closures effective after a failed phase and accepts new registrations" do
    schedule = Garnet::World.new.schedule
    calls = [] of Symbol
    later = schedule.add(:audio) { |_, _| calls << :closed }
    failing = nil.as(Garnet::Schedule::Registration?)
    failing = schedule.add(:input) do |_, _|
      failing.not_nil!.close
      later.close
      raise "interrupted"
    end
    expect_raises(Exception, "interrupted") { schedule.advance(0_f32) }
    schedule.add(:audio) { |_, _| calls << :replacement }
    schedule.advance(0_f32)
    calls.should eq([:replacement])
  end

  it "reports the configured fixed tick duration" do
    Garnet::World.new(fixed_seconds: 0.125_f32).schedule.fixed_seconds.should eq(0.125_f32)
  end

  it "orders frame phases, applies phase commands, and bounds fixed-step catch-up" do
    world = Garnet::World.new(fixed_seconds: 0.125_f32, max_fixed_steps: 2)
    schedule = world.schedule
    order = [] of Symbol
    first_frame = true
    entity = world.create
    schedule.add(:update) do |_, _|
      order << :update
    end
    schedule.add(:prepare_render) do |_, _|
      order << :prepare_render
    end
    schedule.add(:audio) do |_, _|
      order << :audio
    end
    schedule.add(:input, order: 10) do |_, _|
      order << :late_input
      # Earlier systems' structural changes are visible immediately.
      entity[WorldSpec::Visits::Position]?.should_not be_nil
    end
    schedule.add(:input) do |_, _|
      order << :input
      entity << WorldSpec::Visits::Position.new(4)
    end
    schedule.add(:fixed_update) do |_, seconds|
      seconds.should eq(0.125_f32)
      entity[WorldSpec::Visits::Position].x.should eq(4)
      order << :fixed
    end

    schedule.advance(0.5625_f32)
    order.should eq([:input, :late_input, :fixed, :fixed, :update, :audio, :prepare_render])
    order.clear
    first_frame = false

    schedule.advance(0.0625_f32)
    order.should eq([:input, :late_input, :fixed, :update, :audio, :prepare_render])
  end

  it "discards structural commands queued by a query that fails" do
    world = Garnet::World.new
    root = world.create
    root << WorldSpec::Visits::Position.new(1)
    schedule = world.schedule
    schedule.add(:input) do |owner, _|
      owner.create(root) # systems change structure immediately
      owner.query(WorldSpec::Visits::Position) do |entity, _|
        owner.spawn(WorldSpec::Visits::Position.new(2), parent: entity)
        raise "Input failed"
      end
    end

    expect_raises(Exception, "Input failed") { schedule.advance(0_f32) }
    root.children.size.should eq(1)
  end
end

it "runs adopted and managed node updates through the World schedule" do
  world = Garnet::World.new
  root = Garnet::Entity.new
  child = Garnet::Entity.new
  root << child
  order = [] of Symbol
  root << Garnet::Systems::Lambda.new { |_, _| order << :parent }
  child << Garnet::Actions::Lambda.new { order << :child_action }
  world.adopt(root)
  child << Garnet::Systems::Lambda.new do |entity, _|
    order << :child_system
    entity.kill!
  end
  world.schedule.advance(0_f32)
  order.should eq([:child_action, :child_system, :parent])
  child.dead?.should be_true
  world.schedule.advance(0_f32)
  order.should eq([:child_action, :child_system, :parent, :parent])
end

describe Garnet::Schedule do
  it "brackets only executed systems and releases the debugger without changing parallel settings" do
    schedule = Garnet::World.new.schedule
    calls = [] of String
    schedule.parallel = true
    schedule.add(:update, name: "move") { |_, _| calls << "run" }
    schedule.add(:update, name: "skip", run_if: ->(_world : Garnet::World) { false }) { |_, _| calls << "skip" }
    schedule.system_probe = ->(name : String, phase : Garnet::Schedule::Phase, before : Bool) {
      calls << "#{name}/#{phase}/#{before}" unless name == "garnet.entity_updates"
      nil
    }
    schedule.run(:update)
    schedule.system_probe = nil
    schedule.run(:update)
    calls.should eq(["move/Update/true", "run", "move/Update/false", "run"])
    schedule.parallel?.should be_true
  end
end
