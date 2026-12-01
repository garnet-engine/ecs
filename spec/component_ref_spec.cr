require "spec"
require "../src/garnet-ecs"

module ComponentRefSpec
  struct Health < Garnet::Component
    getter points : Int32, armor : Int32

    def initialize(@points = 10, @armor = 0)
    end

    def heal! : Nil
      @points += 5
    end
  end

  struct Speed < Garnet::Component
    getter rate : Float64

    def initialize(@rate = 1.0)
    end
  end
end

private alias Health = ComponentRefSpec::Health

describe Garnet::ComponentRef do
  it "reads, writes and tells when a component changed by its revision" do
    world = Garnet::World.new
    player = world.spawn(Health.new)
    health = player.component_ref(Health)
    health.get.points.should eq(10)
    seen = health.revision
    seen.should_not be_nil
    health.changed_since?(seen).should be_false

    world.query(Garnet::Mut(Health)) { |_, mutable| mutable.armor += 1 }
    health.changed_since?(seen).should be_true
    seen = health.revision
    world.query(Garnet::Mut(Health)) { |_, mutable| mutable.heal! }
    health.changed_since?(seen).should be_true
    health.get.points.should eq(15)

    seen = health.revision
    health.set(Health.new(1))
    health.changed_since?(seen).should be_true
    player[Health].points.should eq(1)
    world.revision.should eq(health.revision)

    world.remove(player, Health)
    world.query(Garnet::Entity) { |_| }
    health.revision.should be_nil
    health.get?.should be_nil
    health.present?.should be_false
  end

  it "sees par_query writes" do
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(4)
    entities = Array.new(64) { world.spawn(ComponentRefSpec::Speed.new) }
    speed = entities[5].component_ref(ComponentRefSpec::Speed)
    seen = speed.revision
    world.par_query(Garnet::Mut(ComponentRefSpec::Speed)) { |_, mutable| mutable.rate *= 2 }
    speed.changed_since?(seen).should be_true
    speed.get.rate.should eq(2.0)
  end

  it "reports nothing for detached or destroyed entities" do
    loose = Garnet::Entity.new
    loose << Health.new
    loose.component_ref(Health).revision.should be_nil
    loose.component_ref(Health).get?.try(&.points).should eq(10)

    world = Garnet::World.new
    enemy = world.spawn(Health.new)
    ref = enemy.component_ref(Health)
    enemy.kill!
    world.query(Garnet::Entity) { |_| }
    ref.revision.should be_nil
    ref.get?.should be_nil
  end
end
