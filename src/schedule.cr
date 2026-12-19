module Garnet
  # Frame orchestration for the simulation owner.
  #
  # Each frame runs `Startup` once (first frame only), then `Input`, zero or
  # more `FixedUpdate` ticks, `Update`, `PostUpdate`, `Audio`, `PrepareRender`
  # and `Render`. Equal-order systems run in registration order. Systems may
  # create, destroy and reparent entities and add or remove components
  # directly; only changes made while a query is iterating wait until that
  # query finishes.
  class Schedule
    enum Phase
      Input
      FixedUpdate
      Update
      PrepareRender
      Audio
      # Runs once, before the first frame's `Input` phase.
      Startup
      # Runs after `Update`, for work that reacts to gameplay: transform
      # propagation, camera follow, animation sampling.
      PostUpdate
      # Runs last. Renderer plugins extract and submit the frame here.
      Render
    end

    # Order in which `#advance` dispatches phases (excluding fixed ticks and startup).
    FRAME_ORDER = [Phase::Update, Phase::PostUpdate, Phase::Audio, Phase::PrepareRender, Phase::Render]
    # Every phase in dispatch order, startup first.
    ALL_ORDER = [Phase::Startup, Phase::Input, Phase::FixedUpdate] + FRAME_ORDER

    # Which frame delta a system receives when the world's `TimeScale`
    # resource scales time.
    #
    # By default, `Update` and `PostUpdate` systems receive the scaled delta,
    # and `Input`, `Audio`, `PrepareRender` and `Render` systems receive the
    # unscaled one. Pass `delta:` to `#add` to choose otherwise, for example
    # `delta: :scaled` for a `PrepareRender` particle update or
    # `delta: :unscaled` for an `Update` menu. `FixedUpdate` systems always
    # receive the constant fixed step (see `#advance`), and `Startup` zero.
    enum Delta
      Scaled
      Unscaled
    end

    # Owner-thread handle for one scheduled system, observer or hook.
    class Registration
      # Returns the system's name, when one was given.
      getter name : String?
      # Disabled systems are skipped without being removed.
      property? enabled = true

      # :nodoc:
      def initialize(@name : String? = nil, &@on_close : Registration -> Nil)
      end

      # Detaches the system immediately, including during a running phase.
      # Repeated calls have no effect.
      def close : Nil
        callback, @on_close = @on_close, nil
        callback.try &.call(self)
      end

      # Reports whether this system has been detached.
      def closed? : Bool
        @on_close.nil?
      end
    end

    # The components and resources a system declared with `reads:` and
    # `writes:` on `Schedule#add`.
    #
    # Declarations are optional. While a declaring system runs, queries,
    # `World#par_query`, `World#get?`, `World#mut?` and `World#set` raise
    # `World::Error` when they touch a component type the declaration leaves
    # out, so declarations stay truthful. Resource types may be listed too;
    # they are recorded but not checked.
    #
    # The schedule still runs systems one at a time. `#conflicts_with?` and
    # `Schedule#batches` are the hook for a future executor that runs
    # non-conflicting systems concurrently; undeclared systems conflict with
    # everything, so they will always run alone.
    struct Access
      property site : Site?
      # Reports whether the system declared its access.
      getter? declared : Bool
      # Names of types the system only reads.
      getter reads : Array(String)
      # Names of types the system writes (and may read).
      getter writes : Array(String)

      @read_ids : Array(Int32)
      @write_ids : Array(Int32)
      @system : String?

      # Returns the access of a system that declared nothing.
      def self.undeclared : Access
        new(false, [] of String, [] of String, [] of Int32, [] of Int32, nil)
      end

      # :nodoc:
      def initialize(@declared, @reads, @writes, @read_ids, @write_ids, @system)
      end

      # Reports whether the system may read the type with dense id *id*.
      def reads?(id : Int32) : Bool
        !@declared || @read_ids.includes?(id) || @write_ids.includes?(id)
      end

      # Reports whether the system may write the type with dense id *id*.
      def writes?(id : Int32) : Bool
        !@declared || @write_ids.includes?(id)
      end

      # Reports whether two systems could interfere if run at the same time:
      # either is undeclared, or one writes a type the other reads or writes.
      def conflicts_with?(other : Access) : Bool
        return true unless declared? && other.declared?
        @write_ids.any? { |id| other.reads?(id) } || other.@write_ids.any? { |id| reads?(id) }
      end

      # :nodoc:
      def check(id : Int32, name : String, write : Bool) : Nil
        return unless @declared
        system = @system ? "System #{@system.inspect}" : "This system"
        if write
          return if @write_ids.includes?(id)
          raise World::Error.new("#{system} writes #{name} but its writes: declaration doesn't list it. Add #{name} to writes: on schedule.add")
        else
          return if @read_ids.includes?(id) || @write_ids.includes?(id)
          raise World::Error.new("#{system} reads #{name} but neither reads: nor writes: lists it. Add #{name} to reads: on schedule.add")
        end
      end
    end

    # Describes one registered system for tools and diagnostics.
    record SystemInfo, name : String?, phase : Phase, order : Int32, enabled : Bool, last_duration : Time::Span?,
      access : Access = Access.undeclared, sets : Array(String) = [] of String, before : Array(String) = [] of String,
      after : Array(String) = [] of String

    # One system's time in the latest frame, from `#each_frame_timing`.
    # *runs* counts how often it ran (several times for fixed updates that
    # caught up) and *duration* sums those runs.
    #
    # *started* is when its first run began, counted from `#frame_started`,
    # and *lane* is the thread it ran on: 0 for the thread that advanced the
    # schedule (the World thread), and `n` for `Jobs` worker `n - 1` when a
    # parallel batch ran it there. Together they place the system on a
    # timeline.
    record SystemTiming, name : String?, phase : Phase, duration : Time::Span, runs : Int32,
      started : Time::Span = Time::Span.zero, lane : Int32 = 0, allocated_bytes : Int64 = 0_i64

    private class Entry
      getter order : Int32
      getter phase : Phase
      getter delta : Delta?
      getter run : Proc(World, Float32, Nil)
      getter registration : Registration
      getter run_if : Proc(World, Bool)?
      getter access : Access
      getter sets : Array(String)
      getter before : Array(String)
      getter after : Array(String)
      getter serial : Int32
      property last_tick : UInt64? = nil
      property last_duration : Time::Span? = nil
      property frame_duration = Time::Span.zero
      property frame_runs = 0
      property frame_started = Time::Span.zero
      property frame_lane = 0
      property frame_allocated_bytes = 0_i64

      def initialize(@phase, @order, @run, @registration, @run_if, @access, @sets, @before, @after, @serial, @delta)
      end

      # Records one profiled run that began *started* into the frame, took
      # *duration* and ran on *lane*. The frame keeps its first run's start
      # and lane.
      def note_run(started : Time::Span, duration : Time::Span, lane : Int32, allocated_bytes : Int64 = 0_i64) : Nil
        if @frame_runs == 0
          @frame_started = started
          @frame_lane = lane
        end
        @last_duration = duration
        @frame_duration += duration
        @frame_runs += 1
        @frame_allocated_bytes += allocated_bytes
      end

      # Whether this system receives the scaled frame delta.
      def scaled? : Bool
        if choice = @delta
          choice.scaled?
        else
          @phase.update? || @phase.post_update?
        end
      end

      # Whether *label* names this system or one of its sets.
      def labelled?(label : String) : Bool
        @registration.name == label || @sets.includes?(label)
      end
    end

    # Duration in seconds supplied to each fixed update.
    getter fixed_seconds : Float32
    # Records each system's last duration when enabled. See `#systems`.
    property? profiling = false
    # Runs consecutive systems whose declared access doesn't conflict (see
    # `#batches`) at once on the world's `Jobs` workers. Off by default.
    #
    # Systems of a batch run on several threads: they may query and write
    # through `Mut` on what they declared, read resources and events, but
    # structural changes, `World#set` and `World#emit` raise there. A system
    # without `reads:`/`writes:` always runs alone, so put such work in one.
    # Their `run_if` conditions are checked when the batch is gathered, and
    # all their writes share one revision. Without worker threads
    # (`Jobs.new(0)`), systems run one at a time as usual.
    property? parallel = false

    # The registration site is available even without debug symbols.
    record Site, name : String, phase : Phase, file : String, line : Int32

    # Sample on the owner thread around a serial system or a complete DAG.
    # A nil site denotes a group, never a guess about which worker wrote.
    property boundary_probe : Proc(Site?, Bool, Nil)?
    getter current_site : Site?

    # Debug only. While attached, execute systems serially so observers can
    # safely compare live values outside access declarations. The last flag
    # is true before the system and false after it returns.
    property system_probe : Proc(String, Phase, Bool, Nil)?
    # Returns the number of completed `#advance` calls.
    getter frame_count = 0_u64
    # When the latest `#advance` began, while `#profiling?` is on.
    # `SystemTiming#started` counts from it.
    getter frame_started : Time::Instant? = nil
    # Fraction of a fixed step accumulated but not yet simulated, from 0 to 1.
    # Use it to interpolate rendered positions between fixed ticks.
    getter fixed_alpha = 0_f32
    # The current frame's delta with the full `Float64` precision passed to
    # `#advance`. Systems receive it rounded to `Float32`; clocks that
    # accumulate time over long runs should read this instead.
    getter frame_seconds = 0.0
    # The current frame's delta after the world's `TimeScale` resource scaled
    # it (equal to `#frame_seconds` without one, or at the default scale).
    # `Update` and `PostUpdate` systems receive it rounded to `Float32`.
    getter scaled_frame_seconds = 0.0

    @systems = Hash(Phase, Array(Entry)).new { |hash, phase| hash[phase] = [] of Entry }
    @custom_phases = {} of String => Array(Entry)
    @custom_phase_order = Hash(Phase, Array(String)).new { |hash, phase| hash[phase] = [] of String }
    @custom_resolved = {} of String => Array(Entry)
    @pending = [] of Entry
    # Each phase's systems in dispatch order, once resolved; dropped when
    # its systems change.
    @resolved = {} of Phase => Array(Entry)
    @serial = 0
    @elapsed = 0_f64
    @advancing = false
    @needs_pruning = false
    @started = false

    def initialize(@world : World, @fixed_seconds : Float32, @max_fixed_steps : Int32)
      if !@fixed_seconds.finite? || @fixed_seconds <= 0 || @max_fixed_steps < 1
        raise ArgumentError.new("Schedule requires a positive fixed step and catch-up limit")
      end
    end

    # Defines a custom named phase (sub-schedule) that runs automatically right
    # after *after* during `#advance`, or on demand via `#run_phase`.
    #
    # Systems registered into *name* via `schedule.add(name, ...)` support the
    # full ordering (`before:`, `after:`, `in_set:`) and parallel DAG access
    # (`reads:`, `writes:`) model.
    def define_phase(name : String, *, after : Phase = Phase::Update) : Nil
      return if @custom_phases.has_key?(name)
      @custom_phases[name] = [] of Entry
      @custom_phase_order[after] << name
    end

    # Reports whether a custom named phase *name* has been defined.
    def has_phase?(name : String) : Bool
      @custom_phases.has_key?(name)
    end

    # Registers a system into the custom named phase *phase_name* (defined via
    # `#define_phase`). Raises `World::Error` if the phase has not been defined.
    def add(phase_name : String, order : Int32 = 0, *, name : String? = nil, run_if : Proc(World, Bool)? = nil, in_state : S = nil,
            reads : R = nil, writes : W = nil, in_set : (String | Enumerable(String))? = nil,
            before : (String | Enumerable(String))? = nil, after : (String | Enumerable(String))? = nil,
            delta : Delta? = nil, file : String = __FILE__, line : Int32 = __LINE__, &block : World, Float32 ->) : Registration forall S, R, W
      entries = @custom_phases[phase_name]? || raise World::Error.new("Unknown custom phase #{phase_name.inspect}. Call schedule.define_phase(#{phase_name.inspect}) first")
      access = Schedule.access(name, reads, writes)
      condition = run_if
      {% unless S == Nil %}
        state = in_state
        states = @world.state(S)
        check = ->(_world : World) { states.current == state }
        condition = if previous = condition
                      ->(world : World) { check.call(world) && previous.call(world) }
                    else
                      check
                    end
      {% end %}
      registration = Registration.new(name) do |closed|
        entries.reject! { |entry| entry.registration.same?(closed) }
        @custom_resolved.delete(phase_name)
      end
      @serial += 1
      access.site = Site.new(name || "system #{@serial}", Phase::Update, file, line)
      entry = Entry.new(Phase::Update, order, block, registration, condition, access, Schedule.names(in_set),
        Schedule.names(before), Schedule.names(after), @serial, delta)
      index = entries.index { |existing| existing.order > entry.order } || entries.size
      entries.insert(index, entry)
      @custom_resolved.delete(phase_name)
      @world.track_registration(registration)
    end

    # Runs the custom named phase *phase_name* once immediately.
    def run_phase(phase_name : String, seconds : Float32 = 0_f32) : Nil
      raise World::Error.new("Unknown custom phase #{phase_name.inspect}") unless @custom_phases.has_key?(phase_name)
      dispatch_entries(resolved_custom(phase_name), seconds, seconds)
    end

    # Registers a system for *phase*. Lower *order* values run first.
    #
    # *name* identifies the system in `#systems`, `#enable` and `#disable`.
    # *in_set* adds it to named sets. *before* and *after* name systems or
    # sets it must run before or after within the same phase; they win
    # over *order*, which then only breaks ties, followed by registration
    # order. Names that match nothing are ignored, so a system can order
    # itself against an optional plugin's. A cycle raises `World::Error`
    # naming its systems when the phase is next resolved (when it runs, or
    # by `#systems`).
    # *run_if* skips the system when it returns false, and *in_state* runs it
    # only while that enum state is active (see `World#add_state`).
    #
    # *reads* and *writes* optionally declare the component and resource types
    # the system touches, as tuples: `reads: {Velocity}, writes: {Position}`.
    # Writing implies reading. See `Access` for how declarations are checked.
    #
    # *delta* chooses whether the system receives the scaled or unscaled
    # frame delta (see `Delta`); nil keeps the phase's default. It can't be
    # set for `Startup` or `FixedUpdate`.
    #
    # Registering while the schedule is advancing takes effect after the
    # current phase. Close the returned registration to stop future calls.
    def add(phase : Phase, order : Int32 = 0, *, name : String? = nil, run_if : Proc(World, Bool)? = nil, in_state : S = nil,
            reads : R = nil, writes : W = nil, in_set : (String | Enumerable(String))? = nil,
            before : (String | Enumerable(String))? = nil, after : (String | Enumerable(String))? = nil,
            delta : Delta? = nil, file : String = __FILE__, line : Int32 = __LINE__, &block : World, Float32 ->) : Registration forall S, R, W
      if delta && (phase.startup? || phase.fixed_update?)
        raise ArgumentError.new("delta: applies to frame phases, not #{phase}")
      end
      access = Schedule.access(name, reads, writes)
      condition = run_if
      {% unless S == Nil %}
        state = in_state
        states = @world.state(S)
        check = ->(_world : World) { states.current == state }
        condition = if previous = condition
                      ->(world : World) { check.call(world) && previous.call(world) }
                    else
                      check
                    end
      {% end %}
      registration = Registration.new(name) do |closed|
        if @advancing
          @needs_pruning = true
        else
          @systems.each_value { |entries| entries.reject! { |entry| entry.registration.same?(closed) } }
          @resolved.clear
        end
        @pending.reject! { |entry| entry.registration.same?(closed) }
      end
      @serial += 1
      access.site = Site.new(name || "system #{@serial}", phase, file, line)
      entry = Entry.new(phase, order, block, registration, condition, access, Schedule.names(in_set),
        Schedule.names(before), Schedule.names(after), @serial, delta)
      if @advancing
        @pending << entry
      else
        insert(entry)
      end
      @world.track_registration(registration)
    end

    # :nodoc:
    # Validates `reads:`/`writes:` at compile time and builds an `Access`.
    def self.access(name : String?, reads : R, writes : W) : Access forall R, W
      {% begin %}
        {% names = [] of String %}
        {% for pair in [{"reads", R}, {"writes", W}] %}
          {% label = pair[0]; list = pair[1] %}
          {% unless list == Nil || list < Tuple %}
            {% raise "schedule.add #{label.id}: takes a tuple of types, for example #{label.id}: {Position}, not #{list}" %}
          {% end %}
          {% unless list == Nil %}
            {% for type in list.type_vars %}
              {% unless type.stringify.ends_with?(".class") %}
                {% raise "schedule.add #{label.id}: lists types, but got a #{type} value. Write #{label.id}: {SomeComponent}" %}
              {% end %}
              {% if type.instance < ::Garnet::Mut %}
                {% raise "schedule.add #{label.id}: lists #{type.instance}. Declare the component itself: writes: {#{type.instance.type_vars[0]}}" %}
              {% end %}
              {% if names.includes?(type.instance.stringify) %}
                {% raise "schedule.add lists #{type.instance} more than once across reads: and writes:. writes: already allows reading, so list it only there" %}
              {% end %}
              {% names << type.instance.stringify %}
            {% end %}
          {% end %}
        {% end %}
        {% if R == Nil && W == Nil %}
          Access.undeclared
        {% else %}
          Access.new(true,
            [{% unless R == Nil %}{% for type in R.type_vars %}{{type.instance}}.name, {% end %}{% end %}] of String,
            [{% unless W == Nil %}{% for type in W.type_vars %}{{type.instance}}.name, {% end %}{% end %}] of String,
            [{% unless R == Nil %}{% for type in R.type_vars %}ComponentId({{type.instance}}).id, {% end %}{% end %}] of Int32,
            [{% unless W == Nil %}{% for type in W.type_vars %}ComponentId({{type.instance}}).id, {% end %}{% end %}] of Int32,
            name)
        {% end %}
      {% end %}
    end

    # :nodoc:
    def self.names(value : (String | Enumerable(String))?) : Array(String)
      case value
      in Nil                then [] of String
      in String             then [value]
      in Enumerable(String) then value.to_a
      end
    end

    # Groups *phase*'s enabled systems, in dispatch order, into runs of
    # consecutive systems whose declared access doesn't conflict.
    #
    # With `#parallel?` and worker threads, each group runs at once.
    # Undeclared systems always form a group of their own.
    def batches(phase : Phase) : Array(Array(SystemInfo))
      groups = [] of Array(SystemInfo)
      systems.each do |info|
        next unless info.phase == phase && info.enabled
        current = groups.last?
        if current && current.none? { |other| other.access.conflicts_with?(info.access) }
          current << info
        else
          groups << [info]
        end
      end
      groups
    end

    # Enables every system named *name*. Returns whether one was found.
    def enable(name : String) : Bool
      toggle(name, true)
    end

    # Disables every system named *name* without removing it. Returns whether one was found.
    def disable(name : String) : Bool
      toggle(name, false)
    end

    # Yields the time each system that ran in the latest frame took, in
    # dispatch order, while `#profiling?` is on. Systems that didn't run are
    # skipped. Doesn't allocate once the dispatch order is resolved, so
    # profilers can call it every frame.
    def each_frame_timing(& : SystemTiming ->) : Nil
      ALL_ORDER.each do |phase|
        next unless @systems.has_key?(phase)
        resolved(phase).each do |entry|
          next if entry.frame_runs == 0
          yield SystemTiming.new(entry.registration.name, phase, entry.frame_duration, entry.frame_runs,
            entry.frame_started, entry.frame_lane, entry.frame_allocated_bytes)
        end
      end
    end

    # Lists registered systems in dispatch order.
    def systems : Array(SystemInfo)
      result = [] of SystemInfo
      ALL_ORDER.each do |phase|
        resolved(phase).each do |entry|
          next if entry.registration.closed?
          result << SystemInfo.new(entry.registration.name, phase, entry.order, entry.registration.enabled?, entry.last_duration,
            entry.access, entry.sets.dup, entry.before.dup, entry.after.dup)
        end
      end
      result
    end

    # Runs one frame of *seconds* elapsed time: startup (first frame), state
    # transitions, input, fixed updates, update, post-update, audio, render
    # preparation and render.
    #
    # *seconds* must be finite and nonnegative. Fixed updates receive the
    # configured step. Once the catch-up limit is reached, excess whole steps
    # are dropped and the fractional remainder carries over.
    #
    # The world's `TimeScale` resource, when present, scales the frame. The
    # scaled duration feeds the fixed-step accumulator: slow motion runs
    # fewer fixed ticks per frame and a freeze runs none, while every tick
    # still simulates exactly `#fixed_seconds`, so physics stays
    # deterministic. `Update` and `PostUpdate` systems receive the scaled
    # delta; other phases the unscaled one (see `Delta`).
    def advance(seconds : Float32) : Nil
      advance(seconds.to_f64)
    end

    # :ditto:
    #
    # The fixed-step accumulator keeps the full `Float64` precision of
    # *seconds*; systems still receive `Float32` deltas.
    def advance(seconds : Float64) : Nil
      if !seconds.finite? || seconds < 0
        raise ArgumentError.new("Frame delta must be nonnegative and finite")
      end
      raise World::Error.new("Schedule is already advancing") if @advancing
      @advancing = true
      begin
        reset_frame_timings
        @world.begin_frame
        unless @started
          @started = true
          dispatch(Phase::Startup, 0_f32)
        end
        @frame_seconds = seconds
        scaled = @scaled_frame_seconds = scale_frame(seconds)
        delta = seconds.to_f32
        scaled_delta = scaled.to_f32
        dispatch(Phase::Input, delta, scaled_delta)
        @elapsed += scaled
        ticks = 0
        fixed = @systems[Phase::FixedUpdate]?.try { |entries| !entries.empty? } || false
        if fixed
          # Until the first fixed tick, keep every event for it.
          @world.fixed_mark ||= 0_u64
        else
          @world.fixed_mark = nil
        end
        while @elapsed >= @fixed_seconds && ticks < @max_fixed_steps
          # Events emitted after this point stay buffered until the next fixed tick.
          @world.fixed_mark = @world.revision if fixed
          dispatch(Phase::FixedUpdate, @fixed_seconds)
          @elapsed -= @fixed_seconds
          ticks += 1
        end
        # Drop excess whole ticks after hitting the cap, retaining the fraction
        # so frame cadence can still converge to the configured fixed timestep.
        @elapsed %= @fixed_seconds if ticks == @max_fixed_steps
        @fixed_alpha = (@elapsed / @fixed_seconds).to_f32.clamp(0_f32, 1_f32)
        FRAME_ORDER.each { |phase| dispatch(phase, delta, scaled_delta) }
        @frame_count += 1
      ensure
        @advancing = false
        if @needs_pruning
          @systems.each_value { |entries| entries.reject! { |entry| entry.registration.closed? } }
          @resolved.clear
          @needs_pruning = false
        end
        flush_pending
      end
    end

    private def reset_frame_timings : Nil
      return unless profiling?
      @frame_started = Time.instant
      @systems.each_value do |entries|
        entries.each do |entry|
          entry.frame_duration = Time::Span.zero
          entry.frame_runs = 0
          entry.frame_allocated_bytes = 0_i64
        end
      end
    end

    # *seconds* after the world's `TimeScale` resource, if any, scaled it.
    private def scale_frame(seconds : Float64) : Float64
      if time_scale = @world.raw_resource?(TimeScale)
        time_scale.advance(seconds)
      else
        seconds
      end
    end

    # Runs every system of *phase* once, outside a frame. Useful in tests.
    def run(phase : Phase, seconds : Float32 = 0_f32) : Nil
      raise World::Error.new("Schedule is already advancing") if @advancing
      @advancing = true
      begin
        dispatch(phase, seconds)
      ensure
        @advancing = false
        flush_pending
      end
    end

    # *scaled* is what systems that take the scaled delta receive; outside a
    # frame, and for startup and fixed ticks, it equals *seconds*.
    private def dispatch(phase : Phase, seconds : Float32, scaled : Float32 = seconds) : Nil
      if @systems.has_key?(phase)
        dispatch_entries(resolved(phase), seconds, scaled)
      end
      if custom_names = @custom_phase_order[phase]?
        custom_names.each do |phase_name|
          dispatch_entries(resolved_custom(phase_name), seconds, scaled)
        end
      end
      flush_pending
    end

    private def dispatch_entries(entries : Array(Entry), seconds : Float32, scaled : Float32) : Nil
      if !@system_probe && parallel? && @world.jobs.parallel?
        dispatch_dag(entries, seconds, scaled)
      else
        # Systems run outside any boundary: their structural changes apply
        # immediately, and only query iteration defers them to its end.
        entries.each { |entry| run_entry(entry, entry.scaled? ? scaled : seconds) if runnable?(entry) }
      end
      @world.flush_commands
    end

    # Whether *entry* is live, enabled and its `run_if` holds now.
    private def runnable?(entry : Entry) : Bool
      registration = entry.registration
      return false if registration.closed? || !registration.enabled?
      entry.run_if.try { |condition| return condition.call(@world) }
      true
    end

    # Partitions *entries* at undeclared (serial-barrier) systems and executes
    # each declared segment as a true conflict-aware dependency DAG using
    # lock-free atomic dependency counters (`World#run_dag_systems`).
    private def dispatch_dag(entries : Array(Entry), seconds : Float32, scaled : Float32) : Nil
      segment = [] of Entry
      entries.each do |entry|
        next unless runnable?(entry)
        if entry.access.declared?
          segment << entry
        else
          run_dag_segment(segment, seconds, scaled)
          segment = [] of Entry
          run_entry(entry, entry.scaled? ? scaled : seconds)
        end
      end
      run_dag_segment(segment, seconds, scaled)
    end

    private def run_dag_segment(segment : Array(Entry), seconds : Float32, scaled : Float32) : Nil
      return if segment.empty?
      return run_entry(segment.first, segment.first.scaled? ? scaled : seconds) if segment.size == 1

      successors, in_degrees, depths = build_segment_dag(segment)
      bodies = segment.map do |entry|
        delta = entry.scaled? ? scaled : seconds
        body = -> do
          started = Time.instant if profiling?
          entry.run.call(@world, delta)
          started.try { |time| note_run(entry, time, batch_lane) }
          nil
        end
        {entry.access, entry.last_tick || 0_u64, body}
      end
      @boundary_probe.try &.call(nil, true)
      revisions = @world.run_dag_systems(bodies, successors, in_degrees, depths)
      @boundary_probe.try &.call(nil, false)
      segment.each_with_index { |entry, index| entry.last_tick = revisions[index] }
    end

    private def build_segment_dag(segment : Array(Entry)) : {Array(Array(Int32)), Array(Int32), Array(Int32)}
      n = segment.size
      successors = Array.new(n) { [] of Int32 }
      in_degrees = Array.new(n, 0)
      depths = Array.new(n, 0)

      # Because `segment` is already in topological order, any edge only goes
      # from an earlier index `i` to a later index `j`. Add edge `i -> j`
      # whenever explicit ordering or access conflict requires `i` before `j`.
      n.times do |i|
        first = segment[i]
        ((i + 1)...n).each do |j|
          second = segment[j]
          if must_precede?(first, second)
            successors[i] << j
            in_degrees[j] += 1
            next_depth = depths[i] + 1
            depths[j] = next_depth if next_depth > depths[j]
          end
        end
      end
      {successors, in_degrees, depths}
    end

    private def must_precede?(first : Entry, second : Entry) : Bool
      return true if first.access.conflicts_with?(second.access)
      return true if first.before.any? { |label| second.labelled?(label) }
      second.after.any? { |label| first.labelled?(label) }
    end

    private def resolved_custom(phase_name : String) : Array(Entry)
      if cached = @custom_resolved[phase_name]?
        return cached
      end
      entries = @custom_phases[phase_name]?.try(&.reject(&.registration.closed?)) || [] of Entry
      @custom_resolved[phase_name] = resolve_entries(entries, phase_name)
    end

    # Runs one system on this thread, as the serial dispatch does.
    private def run_entry(entry : Entry, seconds : Float32) : Nil
      @current_site = entry.access.site
      @boundary_probe.try &.call(@current_site, true)
      probe = @system_probe
      name = probe ? (entry.registration.name || "system ##{entry.serial}") : ""
      probe.call(name, entry.phase, true) if probe
      @world.change_baseline = entry.last_tick || 0_u64
      @world.access = entry.access if entry.access.declared?
      begin
        if profiling?
          started = Time.instant
          alloc_before = GC.stats.total_bytes.to_i64
          entry.run.call(@world, seconds)
          alloc_delta = (GC.stats.total_bytes.to_i64 - alloc_before).clamp(0_i64, Int64::MAX)
          note_run(entry, started, 0, alloc_delta)
        else
          entry.run.call(@world, seconds)
        end
      ensure
        @world.access = nil
        @world.change_baseline = nil
        entry.last_tick = @world.revision
      end
      probe.call(name, entry.phase, false) if probe
      @boundary_probe.try &.call(@current_site, false)
    ensure
      @current_site = nil
    end

    private def note_run(entry : Entry, started : Time::Instant, lane : Int32, allocated_bytes : Int64 = 0_i64) : Nil
      origin = @frame_started || started
      entry.note_run(started - origin, Time.instant - started, lane, allocated_bytes)
    end

    # The timeline lane of the thread running a parallel batch's system: 0
    # on the thread that advances the schedule, else its worker number + 1.
    private def batch_lane : Int32
      jobs = @world.jobs
      index = jobs.worker_index
      index >= jobs.worker_count ? 0 : index + 1
    end

    private def flush_pending : Nil
      return if @pending.empty?
      pending, @pending = @pending, [] of Entry
      pending.each { |entry| insert(entry) unless entry.registration.closed? }
    end

    private def insert(entry : Entry) : Nil
      entries = @systems[entry.phase]
      index = entries.index { |existing| existing.order > entry.order } || entries.size
      entries.insert(index, entry)
      @resolved.delete(entry.phase)
    end

    # *phase*'s systems in dispatch order: a topological order of the
    # `before`/`after` constraints, ties broken by `order` then
    # registration. Raises `World::Error` naming the systems of a cycle.
    private def resolved(phase : Phase) : Array(Entry)
      if cached = @resolved[phase]?
        return cached
      end
      entries = @systems[phase]?.try(&.reject(&.registration.closed?)) || [] of Entry
      @resolved[phase] = resolve_entries(entries, phase.to_s)
    end

    private def resolve_entries(entries : Array(Entry), phase_label : String) : Array(Entry)
      return entries if entries.none? { |entry| !entry.before.empty? || !entry.after.empty? }
      successors = Array.new(entries.size) { Set(Int32).new }
      entries.each_with_index do |entry, from|
        entries.each_with_index do |other, target|
          next if from == target
          successors[from] << target if entry.before.any? { |label| other.labelled?(label) }
          successors[target] << from if entry.after.any? { |label| other.labelled?(label) }
        end
      end
      incoming = Array.new(entries.size, 0)
      successors.each { |targets| targets.each { |target| incoming[target] += 1 } }
      ready = (0...entries.size).select { |index| incoming[index] == 0 }
      order = [] of Entry
      until ready.empty?
        # Lowest `order`, then earliest registration, among the ready systems.
        index = ready.min_by { |candidate| {entries[candidate].order, entries[candidate].serial} }
        ready.delete(index)
        order << entries[index]
        successors[index].each do |target|
          incoming[target] -= 1
          ready << target if incoming[target] == 0
        end
      end
      if order.size < entries.size
        raise World::Error.new("Systems in #{phase_label} must run before and after each other: #{cycle(entries, successors, incoming)}. " \
                               "Remove one of their before:/after: constraints")
      end
      order
    end

    # One cycle among the systems left with incoming edges, as names.
    private def cycle(entries : Array(Entry), successors : Array(Set(Int32)), incoming : Array(Int32)) : String
      start = (0...entries.size).find! { |index| incoming[index] > 0 }
      path = [start]
      seen = {start => 0}
      loop do
        following = successors[path.last].find { |target| incoming[target] > 0 } || break
        if at = seen[following]?
          names = (path[at..] + [following]).map { |index| entries[index].registration.name || "unnamed system #{entries[index].serial}" }
          return names.join(" → ")
        end
        seen[following] = path.size
        path << following
      end
      entries[start].registration.name || "unnamed system"
    end

    private def toggle(name : String, enabled : Bool) : Bool
      found = false
      @systems.each_value do |entries|
        entries.each do |entry|
          if entry.registration.name == name
            entry.registration.enabled = enabled
            found = true
          end
        end
      end
      found
    end
  end

  # Shorthand for `Schedule::Registration`.
  alias Registration = Schedule::Registration
end
