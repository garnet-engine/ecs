require "spec"
require "../src/garnet-ecs"

module ParallelSystemsSpec
  struct Position < Garnet::Component
    getter x : Float64

    def initialize(@x = 0.0)
    end
  end

  struct Heat < Garnet::Component
    getter degrees : Float64

    def initialize(@degrees = 0.0)
    end
  end

  # Systems meeting up: each arrives, then waits until *count* have.
  class Meeting
    @arrived = Atomic(Int32).new(0)

    # Whether *count* systems arrived within a second.
    def arrive(count : Int32) : Bool
      @arrived.add(1)
      deadline = Time.instant + 1.second
      until @arrived.get >= count
        return false if Time.instant > deadline
        sleep 100.microseconds
      end
      true
    end
  end

  def self.world : Garnet::World
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(3)
    world.schedule.parallel = true
    3.times { world.spawn(Position.new, Heat.new) }
    world
  end
end

private alias P = ParallelSystemsSpec

describe "parallel schedule batches" do
  # Workers exist only in -Dpreview_mt builds; without them batches run one
  # system at a time, so these examples check that fallback instead.
  it "runs systems with disjoint access at once, and both writes land" do
    world = P.world
    concurrent = world.jobs.parallel?
    meeting = P::Meeting.new
    met = Atomic(Int32).new(0)
    world.schedule.add(:update, name: "move", writes: {P::Position}) do |scheduled, _|
      met.add(1) if concurrent && meeting.arrive(2)
      scheduled.query(Garnet::Mut(P::Position)) { |_, position| position.value = P::Position.new(position.x + 1) }
    end
    world.schedule.add(:update, name: "cool", writes: {P::Heat}) do |scheduled, _|
      met.add(1) if concurrent && meeting.arrive(2)
      scheduled.query(Garnet::Mut(P::Heat)) { |_, heat| heat.value = P::Heat.new(heat.degrees - 1) }
    end
    seen = [] of Float64
    world.schedule.add(:update, name: "report", reads: {P::Position}, after: {"move", "cool"}) do |scheduled, _|
      scheduled.query(P::Position, changed: {P::Position}) { |_, position| seen << position.x }
    end
    world.frame(0.016_f32)
    met.get.should eq(concurrent ? 2 : 0) # both were running at the same time
    seen.should eq([1.0, 1.0, 1.0])
    world.query(P::Heat) { |_, heat| heat.degrees.should eq(-1.0) }
  end

  it "keeps conflicting and undeclared systems in order, one at a time" do
    world = P.world
    log = [] of String
    world.schedule.add(:update, name: "write", writes: {P::Position}) { |_, _| log << "write" }
    world.schedule.add(:update, name: "read", reads: {P::Position}) { |_, _| log << "read" }
    world.schedule.add(:update, name: "spawner") do |scheduled, _|
      log << "spawn"
      scheduled.spawn(P::Position.new)
    end
    world.frame(0.016_f32)
    log.should eq(["write", "read", "spawn"])
    world.count(P::Position).should eq(4)
  end

  it "rejects structural changes and undeclared access inside a batch" do
    world = P.world
    world.schedule.add(:update, name: "a", writes: {P::Position}) { |scheduled, _| scheduled.spawn(P::Position.new) }
    world.schedule.add(:update, name: "b", writes: {P::Heat}) { |_, _| }
    if world.jobs.parallel?
      error = expect_raises(Garnet::World::Error) { world.frame(0.016_f32) }
      (error.message || "").should contain("parallel schedule batch")
    else
      world.frame(0.016_f32)
      world.count(P::Position).should eq(4)
    end

    other = P.world
    other.schedule.add(:update, name: "a", reads: {P::Position}) { |scheduled, _| scheduled.query(P::Heat) { |_, _| } }
    other.schedule.add(:update, name: "b", writes: {P::Heat}) { |_, _| }
    expect_raises(Garnet::World::Error) { other.frame(0.016_f32) }
  end

  it "runs one at a time without workers" do
    world = Garnet::World.new
    world.jobs = Garnet::Jobs.new(0)
    world.schedule.parallel = true
    world.spawn(P::Position.new)
    world.schedule.add(:update, name: "a", writes: {P::Position}) { |scheduled, _| scheduled.spawn(P::Position.new) }
    world.schedule.add(:update, name: "b", writes: {P::Heat}) { |_, _| }
    world.frame(0.016_f32)
    world.count(P::Position).should eq(2)
  end
end

describe "live write probes" do
  it "retains parallel execution and reports intermediate values and source locations" do
    world = P.world
    hero = world.spawn(P::Position.new)
    meeting = P::Meeting.new
    concurrent = world.jobs.parallel?
    writes = [] of Tuple(Float64, String?, String?, Int32?)
    probe = ->(value : Garnet::Component, site : Garnet::Schedule::Site?, file : String?, line : Int32?) {
      site.try(&.file).should eq(__FILE__)
      writes << {value.as(P::Position).x, site.try(&.name), file, line}
      nil
    }
    world.write_probe = Garnet::World::WriteProbe.new(hero, P::Position.name, probe)
    world.schedule.boundary_probe = ->(_site : Garnet::Schedule::Site?, _start : Bool) { nil }
    world.schedule.add(:update, name: "move", writes: {P::Position}) do |_, _|
      raise "worker serialized" if concurrent && !meeting.arrive(2)
      world.query(Garnet::Mut(P::Position)) do |_, position|
        position.set(x: 1.0)
        position.set(x: 0.0)
      end
    end
    world.schedule.add(:update, name: "heat", writes: {P::Heat}) do |_, _|
      raise "worker serialized" if concurrent && !meeting.arrive(2)
    end
    world.schedule.run(:update)
    writes.map(&.[0]).should eq([1.0, 0.0])
    writes.first[1].should eq("move")
    writes.first[2].should eq(__FILE__)
    writes.first[3].should_not eq(writes.last[3])
    world.write_probe = nil
    hero.mut(P::Position).x = 4.0
    writes.size.should eq(2)
  ensure
    world.try &.close
  end
end
