require "spec"
require "../src/garnet-ecs"

private struct EntityIdTag < Garnet::Component
end

describe "Garnet::Entity#id" do
  it "assigns increasing ids from 1 as entities join a world" do
    world = Garnet::World.new
    first = world.spawn(EntityIdTag.new)
    second = world.spawn
    first.id.should eq(1_u64)
    second.id.should eq(2_u64)
  end

  it "assigns ids to a whole adopted builder tree, parents first" do
    world = Garnet::World.new
    root = Garnet::Entity.new
    child = Garnet::Entity.new
    root << child
    root.id?.should be_nil
    expect_raises(Garnet::World::Error, "Entity has no World") { root.id }
    world.adopt(root)
    root.id.should eq(1_u64)
    child.id.should eq(2_u64)
  end

  it "never reuses an id, even when the world reuses the storage slot" do
    world = Garnet::World.new
    first = world.spawn
    world.destroy(first)
    replacement = world.spawn
    replacement.handle.slot.should eq(first.handle.slot)
    replacement.id.should_not eq(first.id)
    first.id.should eq(1_u64)
    replacement.id.should eq(2_u64)
  end

  it "keys hashes stably across many short-lived entities" do
    world = Garnet::World.new
    seen = {} of UInt64 => Int32
    200.times do |index|
      entity = world.spawn(EntityIdTag.new)
      seen[entity.id]?.should be_nil
      seen[entity.id] = index
      world.destroy(entity)
    end
    seen.size.should eq(200)
  end

  it "numbers each world independently" do
    one = Garnet::World.new
    two = Garnet::World.new
    one.spawn.id.should eq(1_u64)
    two.spawn.id.should eq(1_u64)
  end

  it "keeps the id of a destroyed entity for removal hooks and logs" do
    world = Garnet::World.new
    removed = [] of UInt64
    world.on_remove(EntityIdTag) { |entity, _| removed << entity.id }
    entity = world.spawn(EntityIdTag.new)
    world.destroy(entity)
    removed.should eq([entity.id])
    entity.dead?.should be_true
    entity.id.should eq(1_u64)
  end

  it "prints the id" do
    world = Garnet::World.new
    world.spawn.to_s.should eq("Entity#1")
    world.spawn.inspect.should eq("Entity#2")
    Garnet::Entity.new.to_s.should eq("Entity(detached)")
  end
end
