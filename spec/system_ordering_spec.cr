require "spec"
require "../src/garnet-ecs"

private def ran(world : Garnet::World) : Array(String)
  log = [] of String
  world.add_resource(log)
  world.frame(0.016_f32)
  log
end

private def system(world : Garnet::World, name : String, order = 0, *, before = nil, after = nil, in_set = nil) : Nil
  world.schedule.add(:update, order, name: name, before: before, after: after, in_set: in_set) { |scheduled, _| scheduled.resource(Array(String)) << name }
end

describe "system ordering" do
  it "runs systems before and after named systems and sets, over integer order" do
    world = Garnet::World.new
    system(world, "render_prep", -5, after: "physics")
    system(world, "move", in_set: "physics")
    system(world, "collide", in_set: "physics", after: "move")
    system(world, "input", 10, before: {"move", "collide"})
    system(world, "ai", 3)
    # ai (order 3) is ready at once; move and collide wait for input (order 10).
    ran(world).should eq(["ai", "input", "move", "collide", "render_prep"])
    world.schedule.systems.compact_map(&.name).select { |name| name.in?("input", "move", "collide", "render_prep", "ai") }.should eq(
      ["ai", "input", "move", "collide", "render_prep"])
    world.schedule.systems.find! { |info| info.name == "collide" }.sets.should eq(["physics"])
  end

  it "keeps order and registration as tie-breakers, and ignores names that match nothing" do
    world = Garnet::World.new
    system(world, "b", 1)
    system(world, "a", 0, before: "optional.plugin.system")
    system(world, "c", 1)
    ran(world).should eq(["a", "b", "c"])
  end

  it "reorders when systems are added and removed" do
    world = Garnet::World.new
    system(world, "late", after: "early")
    ran(world).should eq(["late"])
    world.schedule.add(:update, name: "early") { |scheduled, _| scheduled.resource(Array(String)) << "early" }
    ran(world).should eq(["early", "late"])
  end

  it "names the systems of a cycle" do
    world = Garnet::World.new
    system(world, "a", before: "b")
    system(world, "b", before: "c")
    system(world, "c", before: "a")
    system(world, "free")
    error = expect_raises(Garnet::World::Error) { world.schedule.systems }
    message = error.message || ""
    message.should contain("Update")
    message.should contain("a → b → c → a")
  end
end
