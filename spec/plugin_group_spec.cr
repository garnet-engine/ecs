require "spec"
require "../src/garnet-ecs"

private class PGLog
  getter events = [] of String
end

private class PGPluginA
  include Garnet::Plugin
  getter value : Int32

  def initialize(@value = 1)
  end

  def build(world : Garnet::World) : Nil
    world.resource(PGLog) { PGLog.new }.events << "A:#{@value}"
  end
end

private class PGPluginB
  include Garnet::Plugin

  def build(world : Garnet::World) : Nil
    world.resource(PGLog) { PGLog.new }.events << "B"
  end
end

private class PGPluginC
  include Garnet::Plugin

  def build(world : Garnet::World) : Nil
    world.resource(PGLog) { PGLog.new }.events << "C"
  end
end

private class PGCustomB
  include Garnet::Plugin

  def build(world : Garnet::World) : Nil
    world.resource(PGLog) { PGLog.new }.events << "CustomB"
  end
end

private class PGDefaults < Garnet::PluginGroup
  def initialize
    add(PGPluginA.new)
    add(PGPluginB.new)
    add(PGPluginC.new)
  end
end

describe Garnet::PluginGroup do
  it "installs plugins in order with concrete types preserved" do
    world = Garnet::World.new
    world.add_plugins(PGDefaults.new)
    world.resource(PGLog).events.should eq(["A:1", "B", "C"])
    world.plugin?(PGPluginA).should_not be_nil
    world.plugin?(PGPluginB).should_not be_nil
    world.plugin?(PGPluginC).should_not be_nil
  ensure
    world.try &.close
  end

  it "supports set, disable, enable, replace, add_before, and add_after" do
    world = Garnet::World.new
    group = PGDefaults.new
      .set(PGPluginA.new(42))
      .replace(PGPluginB, PGCustomB.new)
      .disable(PGPluginC)

    group.enabled?(PGPluginA).should be_true
    group.enabled?(PGCustomB).should be_true
    group.enabled?(PGPluginC).should be_false

    world.add_plugins(group)
    world.resource(PGLog).events.should eq(["A:42", "CustomB"])
    world.plugin(PGPluginA).value.should eq(42)
    world.plugin?(PGCustomB).should_not be_nil
    world.plugin?(PGPluginB).should be_nil
    world.plugin?(PGPluginC).should be_nil
  ensure
    world.try &.close
  end

  it "inserts plugins relative to existing entries" do
    world = Garnet::World.new
    group = Garnet::PluginGroup.new
      .add(PGPluginA.new)
      .add(PGPluginC.new)
      .add_before(PGPluginC, PGPluginB.new)
      .add_after(PGPluginB, PGCustomB.new)
    world.add_plugins(group)
    world.resource(PGLog).events.should eq(["A:1", "B", "CustomB", "C"])
  ensure
    world.try &.close
  end
end
