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

  it "hands out unique tween and script ids across threads" do
    jobs = Garnet::Jobs.new(4)
    begin
      tween_ids = Array(UInt64).new(400, 0_u64)
      script_ids = Array(UInt64).new(400, 0_u64)
      jobs.parallel_for(400, chunk_size: 10) do |range, _|
        range.each do |index|
          tween = Garnet::BlockTween.new(->(_amount : Float64) { nil }, nil, 1.second, Time::Span.zero, 0, false,
            Garnet::Animation::Ease::Linear, Garnet::Clock::Frame, nil)
          tween_ids[index] = tween.id
          script = Garnet::Script.new(Garnet::Script::Sequence.new([] of Garnet::Script::Step), Garnet::Clock::Frame, nil, nil)
          script_ids[index] = script.id
        end
      end
      tween_ids.uniq.size.should eq(400)
      script_ids.uniq.size.should eq(400)
    ensure
      jobs.close
    end
  end
end
