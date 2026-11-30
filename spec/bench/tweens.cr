# Benchmarks active tweens. Not a spec; run with:
#
#   crystal run --release ecs/spec/bench/tweens.cr
require "../../src/garnet-ecs/gameplay"

struct BenchTransform < Garnet::Component
  getter x : Float32, y : Float32, scale : Float32

  def initialize(@x = 0_f32, @y = 0_f32, @scale = 1_f32)
  end
end

struct BenchTint < Garnet::Component
  getter alpha : Float32

  def initialize(@alpha = 1_f32)
  end
end

COUNT  = 10_000
FRAMES = 600

def measure(label : String, world : Garnet::World) : Nil
  world.frame(1_f32 / 60_f32) # warm up and install systems
  bytes = GC.stats.total_bytes
  started = Time.instant
  FRAMES.times { world.frame(1_f32 / 60_f32) }
  elapsed = Time.instant - started
  allocated = (GC.stats.total_bytes - bytes) // FRAMES
  info = world.schedule.systems.find { |system| system.name == "gameplay.tweens" }
  per_frame = elapsed / FRAMES
  puts "#{label}: #{world.tweens.size} active, #{per_frame.total_microseconds.round(1)} µs/frame " \
       "(#{(per_frame.total_nanoseconds / COUNT).round(1)} ns/tween), last gameplay.tweens #{info.try(&.last_duration).try(&.total_microseconds.round(1))} µs, #{allocated} B/frame allocated"
end

world = Garnet::World.new
world.schedule.profiling = true
COUNT.times do |index|
  entity = world.spawn(BenchTransform.new(index.to_f32))
  entity.tween(BenchTransform, to: {x: 500, y: 300, scale: 2}, over: 10.seconds, ease: :in_out_cubic, repeat: Garnet::Tween::FOREVER, yoyo: true)
end
measure("component, 3 fields, one type", world)

mixed = Garnet::World.new
mixed.schedule.profiling = true
COUNT.times do |index|
  entity = mixed.spawn(BenchTransform.new, BenchTint.new)
  if index.even?
    entity.tween(BenchTransform, by: {x: 100}, over: 10.seconds, ease: :out_back, repeat: Garnet::Tween::FOREVER)
  else
    entity.tween(BenchTint, to: {alpha: 0}, over: 10.seconds, ease: Garnet::Animation::CubicBezier.new(0.25, 0.1, 0.25, 1.0), repeat: Garnet::Tween::FOREVER)
  end
end
measure("component, two types, bezier on half", mixed)

eased = Garnet::World.new
eased.schedule.profiling = true
COUNT.times do |index|
  entity = eased.spawn(BenchTransform.new, BenchTint.new)
  if index.even?
    entity.tween(BenchTransform, by: {x: 100}, over: 10.seconds, ease: :out_back, repeat: Garnet::Tween::FOREVER)
  else
    entity.tween(BenchTint, to: {alpha: 0}, over: 10.seconds, ease: :out_sine, repeat: Garnet::Tween::FOREVER)
  end
end
measure("component, two types, named easings", eased)

blocks = Garnet::World.new
blocks.schedule.profiling = true
sink = 0.0
COUNT.times do
  blocks.tween(10.seconds, ease: :out_quad, repeat: Garnet::Tween::FOREVER) { |t| sink += t }
end
measure("block tweens", blocks)
puts "(sink #{sink.round})"
