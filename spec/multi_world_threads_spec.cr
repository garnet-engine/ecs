require "spec"
require "../src/garnet-ecs"
require "../src/garnet-ecs/gameplay"

# Distinct component types that no other spec touches, so their dense ids
# are first assigned inside the parallel loop below.
module MultiWorldThreadsSpec
  {% for index in 0...48 %}
    struct Probe{{ index }} < Garnet::Component
      getter value : Int32

      def initialize(@value : Int32 = {{ index }})
      end
    end
  {% end %}

  struct Position < Garnet::Component
    getter x : Int64

    def initialize(@x : Int64 = 0_i64)
    end
  end

  def self.probe_ids : Array(Int32)
    ids = [] of Int32
    {% for index in 0...48 %}
      ids << Garnet::ComponentId(Probe{{ index }}).id
    {% end %}
    ids
  end

  # Builds a world that spawns every probe type and advances its entities
  # by *speed* each frame.
  def self.world(speed : Int64) : Garnet::World
    world = Garnet::World.new
    {% for index in 0...48 %}
      world.spawn(Probe{{ index }}.new, Position.new)
    {% end %}
    world.schedule.add(:update) do |current, _|
      current.query(Position) { |entity, position| current.set(entity, Position.new(position.x + speed)) }
    end
    world
  end
end

describe "Several worlds on several threads" do
  it "assigns one dense id per component type when types are first used concurrently" do
    jobs = Garnet::Jobs.new(4)
    begin
      seen = Array(Array(Int32)).new(16) { [] of Int32 }
      jobs.parallel_for(16, chunk_size: 1) do |range, _|
        range.each { |index| seen[index] = MultiWorldThreadsSpec.probe_ids }
      end
      first = seen[0]
      first.size.should eq(48)
      first.uniq.size.should eq(48)
      seen.each(&.should(eq(first)))
    ensure
      jobs.close
    end
  end

  it "steps independent worlds on job workers without sharing state" do
    worlds = Array(Garnet::World).new(6) { |index| MultiWorldThreadsSpec.world((index + 1).to_i64) }
    jobs = Garnet::Jobs.new(4)
    begin
      20.times do
        jobs.parallel_for(worlds.size, chunk_size: 1) do |range, _|
          range.each { |index| worlds[index].frame(1_f32 / 60_f32) }
        end
      end
    ensure
      jobs.close
    end
    worlds.each_with_index do |world, index|
      positions = [] of Int64
      world.query(MultiWorldThreadsSpec::Position) { |_, position| positions << position.x }
      positions.size.should eq(48)
      positions.uniq.should eq([20_i64 * (index + 1)])
    end
  end

  it "numbers tweens and scripts per world, identically on every thread" do
    jobs = Garnet::Jobs.new(4)
    begin
      tween_ids = Array(Array(UInt64)).new(8) { [] of UInt64 }
      script_ids = Array(Array(UInt64)).new(8) { [] of UInt64 }
      jobs.parallel_for(8, chunk_size: 1) do |range, _|
        range.each do |index|
          world = Garnet::World.new
          50.times do
            tween_ids[index] << world.tween(over: 1.second) { |_amount| }.id
            script_ids[index] << world.script { |s| s.wait 1.second }.id
          end
          world.frame(1_f32 / 60_f32)
        end
      end
      expected = (1_u64..50_u64).to_a
      tween_ids.each(&.should(eq(expected)))
      script_ids.each(&.should(eq(expected)))
    ensure
      jobs.close
    end
  end
end
