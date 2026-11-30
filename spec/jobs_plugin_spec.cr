require "spec"
require "../src/garnet-ecs"

describe Garnet::JobsPlugin do
  it "installs its pool on the world and closes an owned pool with the world" do
    world = Garnet::World.new
    world.jobs.should be(Garnet::Jobs.shared)
    plugin = world.add_plugin(Garnet::JobsPlugin.new(workers: 2))
    world.jobs.should be(plugin.jobs)
    world.close
    plugin.jobs.closed?.should be_true
    world.resource?(Garnet::Jobs).should be_nil
  end

  it "leaves a shared pool open" do
    world = Garnet::World.new
    world.add_plugin(Garnet::JobsPlugin.new(Garnet::Jobs.shared))
    world.close
    Garnet::Jobs.shared.closed?.should be_false
  end
end
