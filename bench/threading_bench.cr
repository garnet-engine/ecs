# Benchmarks for World#par_query, Garnet::Jobs and Garnet::Pipeline.
#
#   export CRYSTAL_PATH="$(crystal env CRYSTAL_PATH):$PWD/jobs/src:$PWD/ecs/src:$PWD/ecs/lib/bisect/src"
#   crystal run --release ecs/bench/threading_bench.cr
#   crystal run --release -Dpreview_mt -Dexecution_context ecs/bench/threading_bench.cr
#
# Results are recorded in docs/threading.md.
require "../src/garnet-ecs"

module ThreadingBench
  struct Position < Garnet::Component
    getter x : Float32, y : Float32, z : Float32

    def initialize(@x = 0_f32, @y = 0_f32, @z = 0_f32)
    end
  end

  struct Velocity < Garnet::Component
    getter dx : Float32, dy : Float32, dz : Float32

    def initialize(@dx = 0_f32, @dy = 0_f32, @dz = 0_f32)
    end
  end

  DT = 1_f32 / 60_f32

  # About 200 floating-point operations: 20 rounds of 9-10 per round.
  @[AlwaysInline]
  def self.heavy(position : Position, velocity : Velocity) : {Float32, Float32, Float32}
    x, y, z = position.x, position.y, position.z
    20.times do
      x = x * 0.999_f32 + y * 0.001_f32 + velocity.dx * DT
      y = y * 0.999_f32 + z * 0.001_f32 + velocity.dy * DT
      z = z * 0.999_f32 + x * 0.001_f32 + velocity.dz * DT
    end
    {x, y, z}
  end

  def self.world(count : Int32, jobs : Garnet::Jobs) : Garnet::World
    world = Garnet::World.new
    world.jobs = jobs
    count.times do |index|
      world.spawn(Position.new(index.to_f32, 0_f32, 0_f32), Velocity.new(1_f32, 2_f32, 3_f32))
    end
    world
  end

  # Median microseconds per call over *runs* calls after *warmup*.
  def self.measure(runs : Int32, warmup : Int32 = 3, &) : Float64
    warmup.times { yield }
    samples = Array(Float64).new(runs) do
      started = Time.instant
      yield
      (Time.instant - started).total_microseconds
    end
    samples.sort![runs // 2]
  end

  def self.fmt(microseconds : Float64) : String
    if microseconds >= 1000
      "#{(microseconds / 1000).round(2)} ms"
    elsif microseconds < 1
      "#{(microseconds * 1000).round(0).to_i} ns"
    else
      "#{microseconds.round(1)} µs"
    end
  end

  def self.run_queries(jobs : Garnet::Jobs) : Nil
    puts "| entities | work | query | par_query (default) | par_query (forced parallel) | speedup (forced) |"
    puts "| ---: | --- | ---: | ---: | ---: | ---: |"
    [10_000, 100_000, 1_000_000].each do |count|
      world = world(count, jobs)
      runs = count >= 1_000_000 ? 15 : 51
      forced_chunk = Math.max(256, count // ((jobs.worker_count + 1) * 4))
      {"light", "heavy"}.each do |work|
        serial = measure(runs) do
          if work == "light"
            world.query(Garnet::Mut(Position), Velocity) do |_, position, velocity|
              position.set(x: position.x + velocity.dx * DT, y: position.y + velocity.dy * DT, z: position.z + velocity.dz * DT)
            end
          else
            world.query(Garnet::Mut(Position), Velocity) do |_, position, velocity|
              x, y, z = heavy(position.value, velocity)
              position.value = Position.new(x, y, z)
            end
          end
        end
        default = measure(runs) do
          if work == "light"
            world.par_query(Garnet::Mut(Position), Velocity) do |_, position, velocity|
              position.set(x: position.x + velocity.dx * DT, y: position.y + velocity.dy * DT, z: position.z + velocity.dz * DT)
            end
          else
            world.par_query(Garnet::Mut(Position), Velocity) do |_, position, velocity|
              x, y, z = heavy(position.value, velocity)
              position.value = Position.new(x, y, z)
            end
          end
        end
        forced = measure(runs) do
          if work == "light"
            world.par_query(Garnet::Mut(Position), Velocity, chunk_size: forced_chunk) do |_, position, velocity|
              position.set(x: position.x + velocity.dx * DT, y: position.y + velocity.dy * DT, z: position.z + velocity.dz * DT)
            end
          else
            world.par_query(Garnet::Mut(Position), Velocity, chunk_size: forced_chunk) do |_, position, velocity|
              x, y, z = heavy(position.value, velocity)
              position.value = Position.new(x, y, z)
            end
          end
        end
        puts "| #{count} | #{work} | #{fmt(serial)} | #{fmt(default)} | #{fmt(forced)} (chunk #{forced_chunk}) | #{(serial / forced).round(2)}x |"
      end
    end
  end

  # Smallest store at which forced parallel heavy/light work beats query.
  def self.run_thresholds(jobs : Garnet::Jobs) : Nil
    puts
    puts "| entities | light query | light parallel | heavy query | heavy parallel |"
    puts "| ---: | ---: | ---: | ---: | ---: |"
    [1_000, 2_000, 4_000, 8_000, 16_000, 32_000].each do |count|
      world = world(count, jobs)
      chunk = Math.max(64, count // ((jobs.worker_count + 1) * 2))
      light_serial = measure(101) { world.query(Garnet::Mut(Position), Velocity) { |_, p, v| p.set(x: p.x + v.dx * DT) } }
      light_parallel = measure(101) { world.par_query(Garnet::Mut(Position), Velocity, chunk_size: chunk) { |_, p, v| p.set(x: p.x + v.dx * DT) } }
      heavy_serial = measure(101) do
        world.query(Garnet::Mut(Position), Velocity) { |_, p, v| x, y, z = heavy(p.value, v); p.value = Position.new(x, y, z) }
      end
      heavy_parallel = measure(101) do
        world.par_query(Garnet::Mut(Position), Velocity, chunk_size: chunk) { |_, p, v| x, y, z = heavy(p.value, v); p.value = Position.new(x, y, z) }
      end
      puts "| #{count} | #{fmt(light_serial)} | #{fmt(light_parallel)} | #{fmt(heavy_serial)} | #{fmt(heavy_parallel)} |"
    end
  end

  def self.run_jobs(jobs : Garnet::Jobs) : Nil
    puts
    sink = Atomic(Int64).new(0)
    chunks = jobs.worker_count + 1
    per_call = measure(2001, 100) { jobs.parallel_for(chunks, chunk_size: 1) { |_, chunk| sink.add(chunk) } }
    dispatch = measure(2001, 100) { jobs.dispatch(1, chunk_size: 1) { |_, chunk| sink.add(chunk) }.wait }
    single = measure(2001, 100) { jobs.parallel_for(1, chunk_size: 1) { |_, chunk| sink.add(chunk) } }
    batch = 256
    futures = Array(Garnet::Jobs::Future(Int32)).new(batch)
    submit = measure(201, 10) do
      futures.clear
      batch.times { |index| futures << jobs.submit { index } }
      futures.each(&.wait)
    end
    puts "| measurement | time |"
    puts "| --- | ---: |"
    puts "| parallel_for, 1 chunk (inline fast path) | #{fmt(single)} per call |"
    puts "| parallel_for, #{chunks} trivial chunks (one per thread) | #{fmt(per_call)} per call |"
    puts "| dispatch + wait, 1 trivial chunk | #{fmt(dispatch)} per call |"
    puts "| submit + wait, batch of #{batch} trivial futures | #{fmt(submit / batch)} per task |"
  end

  def self.run_pipeline : Nil
    puts
    puts "| pipeline | per push |"
    puts "| --- | ---: |"
    [{1, true}, {2, true}, {1, false}].each do |(depth, threaded)|
      consumed = 0_i64
      pipeline = Garnet::Pipeline(Int64).new("bench", depth: depth, threaded: threaded) { |value| consumed &+= value }
      pushes = 20_000
      pipeline.push(0) # start the consumer
      pipeline.flush
      started = Time.instant
      pushes.times { |value| pipeline.push(value.to_i64) }
      pipeline.flush
      elapsed = (Time.instant - started).total_microseconds
      pipeline.close
      label = threaded ? "threaded, depth #{depth}" : "inline"
      puts "| #{label} | #{fmt(elapsed / pushes)} |"
    end
    queue = Garnet::CommandQueue(Int64).new(1024)
    count = 1_000_000
    started = Time.instant
    total = 0_i64
    count.times do |value|
      queue.push(value.to_i64)
      queue.drain { |command| total &+= command } if queue.size >= 512
    end
    queue.drain { |command| total &+= command }
    elapsed = (Time.instant - started).total_nanoseconds
    puts "| CommandQueue push+drain, same thread | #{(elapsed / count).round(1)} ns per command |"
  end
end

mode = {% if flag?(:execution_context) %}"-Dpreview_mt -Dexecution_context"{% elsif flag?(:preview_mt) %}"-Dpreview_mt"{% else %}"no MT flags"{% end %}
jobs = Garnet::Jobs.new
puts "## #{mode}: #{jobs.worker_count} workers, #{System.cpu_count} CPUs, Crystal #{Crystal::VERSION}"
puts
ThreadingBench.run_queries(jobs)
ThreadingBench.run_thresholds(jobs)
ThreadingBench.run_jobs(jobs)
ThreadingBench.run_pipeline
jobs.close
