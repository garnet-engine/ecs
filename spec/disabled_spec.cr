require "spec"
require "../src/garnet-ecs"

module DisabledSpec
  struct Health < Garnet::Component
    getter points : Int32

    def initialize(@points = 10)
    end
  end

  def self.names(world : Garnet::World, **options) : Array(String)
    found = [] of String
    world.query(Garnet::Name, **options) { |_, name| found << name.value }
    found.sort!
  end
end

describe Garnet::Disabled do
  it "turns a subtree off for queries until re-enabled" do
    world = Garnet::World.new
    camp = world.spawn(Garnet::Name.new("camp"))
    tent = world.spawn(Garnet::Name.new("tent"), parent: camp)
    lamp = world.spawn(Garnet::Name.new("lamp"), parent: tent)
    world.spawn(Garnet::Name.new("road"))
    DisabledSpec.names(world).should eq(["camp", "lamp", "road", "tent"])

    tent.disable
    DisabledSpec.names(world).should eq(["camp", "road"])
    DisabledSpec.names(world, include_disabled: true).should eq(["camp", "lamp", "road", "tent"])
    {tent.enabled?, lamp.enabled?, camp.enabled?}.should eq({false, false, true})
    world.first?(Garnet::Name, include_disabled: true).should_not be_nil

    # A disabled ancestor keeps a re-enabled child off.
    camp.disable
    tent.enable
    lamp.enabled?.should be_false
    camp.enable
    {tent.enabled?, lamp.enabled?}.should eq({true, true})
    DisabledSpec.names(world).should eq(["camp", "lamp", "road", "tent"])
  end

  it "follows entities as they move and are spawned" do
    world = Garnet::World.new
    shed = world.spawn
    shed.disable
    crate = world.spawn(DisabledSpec::Health.new, parent: shed)
    crate.enabled?.should be_false
    world.reparent(crate, nil)
    crate.enabled?.should be_true
    world.reparent(crate, shed)
    crate.enabled?.should be_false

    turned_on = [] of Garnet::Entity
    world.on_remove(Garnet::DisabledInHierarchy) { |entity, _| turned_on << entity }
    shed.enable
    turned_on.should contain(crate)
  end

  it "skips disabled entities in parallel queries and node updates" do
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(2)
    on = world.spawn(DisabledSpec::Health.new)
    off = world.spawn(DisabledSpec::Health.new)
    off.disable
    world.par_query(Garnet::Mut(DisabledSpec::Health)) { |_, health| health.value = DisabledSpec::Health.new(1) }
    {on[DisabledSpec::Health].points, off[DisabledSpec::Health].points}.should eq({1, 10})

    ticks = 0
    off << Garnet::Actions::Lambda.new { |_| ticks += 1 }
    world.frame(0.1_f32)
    ticks.should eq(0)
    off.enable
    world.frame(0.1_f32)
    ticks.should be > 0
  end

  it "applies to builder subtrees once they join a world" do
    builder = Garnet::Entity.new
    child = Garnet::Entity.new
    builder << child
    builder.disable
    builder.enabled?.should be_false
    world = Garnet::World.new
    world.adopt(builder)
    child.enabled?.should be_false
  end
end
