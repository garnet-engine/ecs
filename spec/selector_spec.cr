require "spec"
require "../src/garnet-ecs"

module SelectorSpec
  struct Enemy < Garnet::Component
  end

  struct Stunned < Garnet::Component
  end

  struct Health < Garnet::Component
    getter points : Int32

    def initialize(@points = 10)
    end
  end

  def self.arena : {Garnet::World, Garnet::Entity, Garnet::Entity, Garnet::Entity}
    world = Garnet::World.new
    arena = world.spawn
    boss = world.spawn(Enemy.new, Garnet::Name.new("boss"), parent: arena)
    grunt = world.spawn(Enemy.new, parent: arena)
    {world, arena, boss, grunt}
  end
end

describe "Garnet.selector" do
  it "builds selectors from CSS-style strings with real types" do
    selector = Garnet.selector("#boss.SelectorSpec::Enemy:stunned", SelectorSpec)
    selector.name.should eq("boss")
    selector.requirements.map(&.type).should eq([SelectorSpec::Enemy.name, SelectorSpec::Stunned.name])
    selector.specificity.should eq(120)
    selector.to_s.should eq("#boss.Enemy.Stunned")
    expect_raises(ArgumentError) { Garnet::Selector.new }
  end

  it "picks matching entities out of a subtree" do
    world, arena, boss, grunt = SelectorSpec.arena
    outside = world.spawn(SelectorSpec::Enemy.new)
    found = [] of Garnet::Entity
    arena.select(Garnet::Selector.new(components: {SelectorSpec::Enemy})) { |entity| found << entity }
    found.should eq([boss, grunt])
    found.clear
    world.select(arena, Garnet.selector("#boss")) { |entity| found << entity }
    found.should eq([boss])
    outside.dead?.should be_false
  end
end

describe Garnet::SelectorTracker do
  it "reports entities starting and stopping matching, and orders their rules" do
    world, arena, boss, grunt = SelectorSpec.arena
    tracker = Garnet::SelectorTracker(String).new(world, arena, [
      {Garnet.selector(".SelectorSpec::Enemy"), "enemy"},
      {Garnet.selector(".SelectorSpec::Enemy:stunned", SelectorSpec), "stunned"},
      {Garnet.selector("#boss"), "boss"},
    ])
    log = [] of String
    record = ->(change : Garnet::SelectorTracker::Change(String)) do
      log << "#{change.entered? ? "+" : "-"}#{change.rule.value}:#{change.entity[Garnet::Name]?.try(&.value) || "grunt"}"
      nil
    end
    tracker.update { |change| record.call(change) }
    log.sort.should eq(["+boss:boss", "+enemy:boss", "+enemy:grunt"])
    tracker.matches(boss).map(&.value).should eq(["enemy", "boss"])

    log.clear
    tracker.update { |change| record.call(change) }.should be_empty # nothing changed

    grunt << SelectorSpec::Stunned.new
    boss << SelectorSpec::Health.new(5) # not something the rules mention
    tracker.update { |change| record.call(change) }.should eq([grunt])
    log.should eq(["+stunned:grunt"])
    tracker.matches(grunt).map(&.value).should eq(["enemy", "stunned"])

    log.clear
    grunt.delete(SelectorSpec::Stunned)
    world.reparent(boss, nil) # out of the arena
    tracker.update { |change| record.call(change) }
    log.sort.should eq(["-boss:boss", "-enemy:boss", "-stunned:grunt"])

    log.clear
    world.reparent(boss, arena)
    grunt.kill!
    world.query(Garnet::Entity) { |_| }
    tracker.update { |change| record.call(change) }
    log.sort.should eq(["+boss:boss", "+enemy:boss", "-enemy:grunt"])
    tracker.matches(grunt).should be_empty
  ensure
    tracker.try &.close
  end

  it "adds no work once closed" do
    world, arena, _, grunt = SelectorSpec.arena
    tracker = Garnet::SelectorTracker(Int32).new(world, arena, [{Garnet.selector(".SelectorSpec::Enemy"), 1}])
    tracker.update
    tracker.close
    grunt << SelectorSpec::Stunned.new
    world.reparent(grunt, nil)
    expect_raises(Garnet::Error) { tracker.update }
  end
end
