require "spec"
require "../src/garnet-ecs"

module ParallelEcsSpec
  struct Pos < Garnet::Component
    getter x : Float32, y : Float32

    def initialize(@x = 0_f32, @y = 0_f32)
    end
  end

  struct Vel < Garnet::Component
    getter dx : Float32, dy : Float32

    def initialize(@dx = 0_f32, @dy = 0_f32)
    end
  end

  struct Shield < Garnet::Component
    getter amount : Int32

    def initialize(@amount = 10)
    end
  end

  struct PlayerTag < Garnet::Component
  end

  struct EnemyTag < Garnet::Component
  end

  struct AudioTag < Garnet::Component
    getter volume : Float32

    def initialize(@volume = 1_f32)
    end
  end

  struct EquippedBy
  end

  struct Targets
  end

  record SpawnedEvent, value : Int32

  class SharedConfig
    property gravity : Float32

    def initialize(@gravity = 9.8_f32)
    end
  end
end

private alias PE = ParallelEcsSpec

describe "Lock-free EntityCommandBuffer" do
  it "queues structural mutations concurrently inside par_query and auto-flushes" do
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(4)
    world.jobs.sequential_threshold = 1
    world.jobs.min_chunk_size = 8

    entities = Array(Garnet::Entity).new(64) { |i| world.spawn(PE::Pos.new(i.to_f32, 0_f32)) }

    world.par_query(PE::Pos, chunk_size: 8) do |entity, pos|
      if pos.x >= 32_f32
        world.commands.set(entity, PE::Shield.new(pos.x.to_i))
      else
        world.commands.destroy(entity)
      end
      world.commands.emit(PE::SpawnedEvent.new(pos.x.to_i)) if pos.x == 0_f32
    end

    world.count(PE::Pos).should eq(32)
    world.count(PE::Shield).should eq(32)
    entities[0].dead?.should be_true
    entities[40][PE::Shield].amount.should eq(40)
    world.events(PE::SpawnedEvent).map(&.value).should eq([0])
  end
end

describe "Fiber-aware parallel read-only ECS" do
  it "runs multiple read-only subsystem fibers concurrently and flushes commands" do
    world = Garnet::World.new
    100.times { |i| world.spawn(PE::Pos.new(i.to_f32, 1_f32), PE::Vel.new(1_f32, 0_f32)) }

    render_sum = Atomic(Int64).new(0_i64)
    physics_count = Atomic(Int32).new(0)
    audio_count = Atomic(Int32).new(0)

    world.parallel_read do |group|
      # Simulated graphics extraction fiber
      group.spawn do
        world.query(PE::Pos) { |_, pos| render_sum.add(pos.x.to_i64, :relaxed) }
      end

      # Simulated physics query fiber
      group.spawn do
        world.query(PE::Pos, PE::Vel) do |entity, pos, _|
          physics_count.add(1, :relaxed)
          world.commands.set(entity, PE::Shield.new(1)) if pos.x == 50_f32
        end
      end

      # Simulated audio / net snapshot reader fiber
      group.spawn do
        world.query(PE::Pos) { |_, _| audio_count.add(1, :relaxed) }
      end
    end

    render_sum.get.should eq(4950_i64)
    physics_count.get.should eq(100)
    audio_count.get.should eq(100)
    world.count(PE::Shield).should eq(1)
  end

  it "forbids direct mutations inside read_only blocks" do
    world = Garnet::World.new
    entity = world.spawn(PE::Pos.new)
    world.add_resource(PE::SharedConfig.new)

    world.read_only do
      expect_raises(Garnet::World::Error, /read-only/) do
        world.query(Garnet::Mut(PE::Pos)) { |_, _| }
      end
      expect_raises(Garnet::World::Error, /read-only/) do
        world.spawn(PE::Pos.new)
      end
      expect_raises(Garnet::World::Error, /read-only/) do
        world.set(entity, PE::Pos.new(1_f32, 2_f32))
      end
      expect_raises(Garnet::World::Error, /read-only/) do
        world.resource_mut(PE::SharedConfig)
      end
    end
  end
end

describe "Conflict-aware DAG parallel scheduler" do
  it "runs non-adjacent independent systems concurrently and preserves changed: across DAG edges" do
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(4)
    world.schedule.parallel = true
    world.spawn(PE::Pos.new(0_f32, 0_f32), PE::Vel.new(1_f32, 0_f32), PE::AudioTag.new(0.5_f32))

    # A writes Pos, C reads Pos (conflicts with A), D writes AudioTag (independent of A and C).
    # In an adjacent-only batcher, C would create a barrier blocking D; in a true DAG, D runs
    # freely without waiting for A or C.
    order = [] of String
    order_lock = Thread::Mutex.new
    changed_seen = [] of Float32

    world.schedule.add(:update, name: "a_move", writes: {PE::Pos}, reads: {PE::Vel}) do |sched_world, _|
      sched_world.query(Garnet::Mut(PE::Pos), PE::Vel) { |_, pos, vel| pos.x += vel.dx }
      order_lock.synchronize { order << "a" }
    end
    world.schedule.add(:update, name: "c_read_pos", reads: {PE::Pos}) do |sched_world, _|
      sched_world.query(PE::Pos, changed: {PE::Pos}) { |_, pos| changed_seen << pos.x }
      order_lock.synchronize { order << "c" }
    end
    world.schedule.add(:update, name: "d_audio", writes: {PE::AudioTag}) do |sched_world, _|
      sched_world.query(Garnet::Mut(PE::AudioTag)) { |_, audio| audio.volume += 0.5_f32 }
      order_lock.synchronize { order << "d" }
    end

    world.frame(0.016_f32)
    world.frame(0.016_f32)

    # c must always run after a on both frames, and see a's changed Pos on both frames!
    changed_seen.should eq([1_f32, 2_f32])
    audio_match = world.first?(PE::AudioTag)
    audio_match.should_not be_nil
    audio_match.try(&.[1].volume).should eq(1.5_f32)
  end

  it "enforces resource access checks when reads:/writes: are declared" do
    world = Garnet::World.new
    world.add_resource(PE::SharedConfig.new)

    world.schedule.add(:update, name: "bad_read", reads: {PE::Pos}) do |sched_world, _|
      sched_world.resource(PE::SharedConfig)
    end
    expect_raises(Garnet::World::Error, /SharedConfig/) { world.frame(0.016_f32) }

    world2 = Garnet::World.new
    world2.add_resource(PE::SharedConfig.new)
    world2.schedule.add(:update, name: "bad_write", reads: {PE::SharedConfig}) do |sched_world, _|
      sched_world.resource_mut(PE::SharedConfig)
    end
    expect_raises(Garnet::World::Error, /SharedConfig/) { world2.frame(0.016_f32) }

    world3 = Garnet::World.new
    world3.add_resource(PE::SharedConfig.new)
    world3.schedule.add(:update, name: "good_write", writes: {PE::SharedConfig}) do |sched_world, _|
      sched_world.resource_mut(PE::SharedConfig).gravity = 20_f32
    end
    world3.frame(0.016_f32)
    world3.resource(PE::SharedConfig).gravity.should eq(20_f32)
  end
end

describe "Richer ECS queries, observers, relationships, and custom phases" do
  it "distinguishes added: from changed: and buffers removed(T)" do
    world = Garnet::World.new
    added_counts = [] of Int32
    changed_counts = [] of Int32
    removed_counts = [] of Int32

    world.schedule.add(:update, name: "track") do |sched_world, _|
      added = 0
      sched_world.query(PE::Pos, added: {PE::Pos}) { |_, _| added += 1 }
      added_counts << added

      changed = 0
      sched_world.query(PE::Pos, changed: {PE::Pos}) { |_, _| changed += 1 }
      changed_counts << changed

      removed_counts << sched_world.removed(PE::Pos).size
    end

    e1 = world.spawn(PE::Pos.new(1_f32, 0_f32))
    world.frame(0.016_f32)

    # Mutate existing component -> triggers changed:, NOT added:!
    world.set(e1, PE::Pos.new(2_f32, 0_f32))
    world.frame(0.016_f32)

    # Remove component -> captured in world.removed(PE::Pos)
    world.remove(e1, PE::Pos)
    world.frame(0.016_f32)

    # Next frame with no removals -> 0
    world.frame(0.016_f32)

    added_counts.should eq([1, 0, 0, 0])
    changed_counts.should eq([1, 1, 0, 0])
    removed_counts.should eq([0, 0, 1, 0])
  end

  it "supports optional:, any:, and on_change(T) observer" do
    world = Garnet::World.new
    changes = [] of Float32
    reg = world.on_change(PE::Pos) { |_, pos| changes << pos.x }

    e1 = world.spawn(PE::Pos.new(1_f32, 0_f32), PE::PlayerTag.new, PE::Shield.new(50))
    e2 = world.spawn(PE::Pos.new(2_f32, 0_f32), PE::EnemyTag.new)
    world.spawn(PE::Pos.new(3_f32, 0_f32))

    # Initial add does not fire on_change
    changes.should be_empty

    world.set(e1, PE::Pos.new(10_f32, 0_f32))
    e2.mut(PE::Pos).x = 20_f32
    changes.should eq([10_f32, 20_f32])

    reg.close
    world.set(e1, PE::Pos.new(30_f32, 0_f32))
    changes.should eq([10_f32, 20_f32])

    # optional: yields Shield? without dropping entities lacking Shield
    results = [] of {Float32, Int32?}
    world.query(PE::Pos, optional: {PE::Shield}) do |_, pos, shield|
      results << {pos.x, shield.try(&.amount)}
    end
    results.size.should eq(3)
    results.should contain({30_f32, 50})
    results.should contain({20_f32, nil})
    results.should contain({3_f32, nil})

    # any: matches entities with PlayerTag OR EnemyTag
    actors = [] of Float32
    world.query(PE::Pos, any: {PE::PlayerTag, PE::EnemyTag}) do |_, pos|
      actors << pos.x
    end
    actors.sort.should eq([20_f32, 30_f32])
  end

  it "manages typed entity relationships and cleans them up on destruction" do
    world = Garnet::World.new
    hero = world.spawn(PE::PlayerTag.new)
    sword = world.spawn(PE::Pos.new)
    shield = world.spawn(PE::Pos.new)
    boss = world.spawn(PE::EnemyTag.new)

    world.relate(sword, PE::EquippedBy, hero)
    world.relate(shield, PE::EquippedBy, hero)
    world.relate(hero, PE::Targets, boss)

    world.related?(sword, PE::EquippedBy, hero).should be_true
    world.related?(hero, PE::EquippedBy, sword).should be_false
    world.relations(sword, PE::EquippedBy).should eq([hero])
    world.related_to(PE::EquippedBy, hero).size.should eq(2)

    pairs = [] of {Garnet::Entity, Garnet::Entity}
    world.each_relation(PE::Targets) { |subject, target| pairs << {subject, target} }
    pairs.should eq([{hero, boss}])

    world.unrelate(shield, PE::EquippedBy, hero)
    world.related_to(PE::EquippedBy, hero).should eq([sword])

    # Destroying hero automatically removes all forward and reverse links
    world.destroy(hero)
    world.relations(sword, PE::EquippedBy).should be_empty
    world.related_to(PE::Targets, boss).should be_empty
  end

  it "runs custom named phases in frame order and on demand" do
    world = Garnet::World.new
    log = [] of String

    world.schedule.define_phase("ai", after: :update)
    world.schedule.has_phase?("ai").should be_true

    world.schedule.add(:update) { |_, _| log << "update" }
    world.schedule.add("ai") { |_, _| log << "ai" }
    world.schedule.add(:post_update) { |_, _| log << "post_update" }

    world.frame(0.016_f32)
    log.should eq(["update", "ai", "post_update"])

    world.schedule.run_phase("ai", 0.016_f32)
    log.should eq(["update", "ai", "post_update", "ai"])
  end
end
