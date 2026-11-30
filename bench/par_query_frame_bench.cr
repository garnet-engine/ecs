# par_query against query at game sizes, called once per simulated frame.
#
#   export CRYSTAL_PATH="$(crystal env CRYSTAL_PATH):$PWD/jobs/src:$PWD/ecs/src:$PWD/math/src:$PWD/ecs/lib/bisect/src"
#   crystal run --release -Dpreview_mt -Dexecution_context ecs/bench/par_query_frame_bench.cr
#
# "sin" is the Vesper Hollow port's workload (one `Math.sin` and a `Mut`
# write per entity). "back-to-back" runs the calls in a tight loop, as
# `threading_bench.cr` does; "frame" sleeps 4 ms between calls, as a game
# does between one system's call and the next frame's, so worker threads
# have gone back to sleep. Results are recorded in docs/threading.md.
require "../src/garnet-ecs"

module ParQueryFrameBench
  struct Body < Garnet::Component
    getter x : Float64, y : Float64, z : Float64

    def initialize(@x : Float64, @y : Float64, @z : Float64 = 0.0)
    end
  end

  struct Phase < Garnet::Component
    getter value : Float64

    def initialize(@value : Float64)
    end
  end

  def self.world(count : Int32, jobs : Garnet::Jobs) : Garnet::World
    world = Garnet::World.new
    world.jobs = jobs
    count.times { |index| world.spawn(Body.new(index.to_f64, 0.0), Phase.new(index * 0.01)) }
    world
  end

  def self.fmt(microseconds : Float64) : String
    microseconds >= 1000 ? "#{(microseconds / 1000).round(2)} ms" : "#{microseconds.round(1)} µs"
  end

  # Runs the three variants in rotation, so machine noise hits them alike,
  # and returns their median microseconds per call. With *gap*, sleeps
  # before every call.
  def self.measure(world : Garnet::World, runs : Int32, gap : Time::Span?) : {Float64, Float64, Float64}
    samples = {[] of Float64, [] of Float64, [] of Float64}
    t = 0.0
    (runs + 3).times do |run|
      3.times do |variant|
        gap.try { |span| sleep span }
        started = Time.instant
        case variant
        when 0 then world.query(Garnet::Mut(Body), Phase) { |_, body, phase| body.y = Math.sin(body.x * 0.01 + phase.value + t) }
        when 1 then world.par_query(Garnet::Mut(Body), Phase) { |_, body, phase| body.y = Math.sin(body.x * 0.01 + phase.value + t) }
        else        world.par_query(Garnet::Mut(Body), Phase, chunk_size: 256) { |_, body, phase| body.y = Math.sin(body.x * 0.01 + phase.value + t) }
        end
        elapsed = (Time.instant - started).total_microseconds
        samples[variant] << elapsed if run >= 3
        t += 0.001
      end
    end
    {samples[0].sort![runs // 2], samples[1].sort![runs // 2], samples[2].sort![runs // 2]}
  end

  def self.run : Nil
    jobs = Garnet::Jobs.new
    puts "workers: #{jobs.worker_count}, threshold #{jobs.sequential_threshold}, min chunk #{jobs.min_chunk_size}"
    puts "| entities | calls | query | par_query (default) | par_query (chunk 256) |"
    puts "| ---: | --- | ---: | ---: | ---: |"
    (ENV["SIZES"]?.try(&.split(',').map(&.to_i)) || [1_000, 2_000, 5_000, 10_000, 20_000, 50_000]).each do |count|
      world = world(count, jobs)
      {nil, 4.milliseconds}.each do |gap|
        serial, default, forced = measure(world, gap ? 151 : 501, gap)
        puts "| #{count} | #{gap ? "frame" : "back-to-back"} | #{fmt(serial)} | #{fmt(default)} | #{fmt(forced)} |"
      end
    end
    jobs.close
  end
end

ParQueryFrameBench.run
