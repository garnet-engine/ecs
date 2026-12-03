require "garnet-jobs"
require "./plugin"

module Garnet
  # Schedules Boehm collections at the frame boundary instead of whenever an
  # allocation crosses bdwgc's threshold.
  #
  # ```
  # world.add_plugin(Garnet::GCPolicy.new) # or App::Desktop.new(gc_policy: Garnet::GCPolicy.new)
  # # later, after unloading a level:
  # world.request_collect(unmap: true)
  # ```
  #
  # Installing the policy (see `docs/gc.md`):
  #
  # - starts bdwgc's parallel markers now (`GCRuntime.start_markers`), so a
  #   build without other threads doesn't mark serially;
  # - in `Mode::FrameBoundary` (the default), turns automatic collection off
  #   with `GC_set_disable_automatic_collection`. Explicit collections still
  #   work; `GC.disable` is never used;
  # - installs the non-allocating pause probe (`GCRuntime::Pauses`).
  #
  # Drivers call `World#frame_boundary` once per frame, after the frame has
  # been handed to the presenter. The policy then collects when any of these
  # holds, and only once the `Jobs` pool is idle (or after
  # `max_deferred_frames` boundaries of waiting):
  #
  # - bytes allocated since the last collection, plus native bytes released
  #   or orphaned (`GCRuntime.note_native`), reach `#threshold`
  #   (`2 × heap in use / free_space_divisor`, at least `min_threshold`);
  # - native bytes alone reach `native_pressure_limit`;
  # - `World#request_collect` asked for one (with `unmap`, pages go back to
  #   the OS via `GC_gcollect_and_unmap`, which is what helps on iOS).
  #
  # **Safety valve.** A loading screen or a long frame can allocate far past
  # the budget before the next boundary. A watchdog thread (allocation-free,
  # polling every `valve_interval`) re-enables automatic collection when the
  # bytes since the last collection exceed `hard_limit_factor` × `#threshold`;
  # the next boundary turns it off again.
  #
  # Without this plugin bdwgc behaves exactly as before.
  #
  # Never add incremental mode, time limits, per-frame or per-removal
  # `GC.collect`, or `GC.disable` around frames: `docs/gc.md` measured all of
  # them as losses.
  class GCPolicy
    include Plugin

    # How collections are scheduled.
    enum Mode
      # bdwgc collects on its own (the default without the policy). The
      # policy still serves `World#request_collect` and records pauses.
      Automatic
      # Automatic collection off; collect only at the frame boundary.
      FrameBoundary
    end

    # Why the last collection ran.
    enum Reason
      None
      Threshold
      NativePressure
      Requested
    end

    # Collection scheduling mode. Takes effect at install and at the next
    # boundary.
    property mode : Mode
    # bdwgc free-space divisor to apply at install, or `nil` to keep the
    # collector's (3 by default). 2 trades a larger heap for fewer
    # collections on desktop.
    property free_space_divisor : Int32?
    # Smallest collection threshold in bytes.
    property min_threshold : Int64
    # Native bytes (released or orphaned) that force a collection on their own.
    property native_pressure_limit : Int64
    # Multiple of `#threshold` at which the watchdog re-enables automatic
    # collection between boundaries.
    property hard_limit_factor : Float64
    # Boundaries to wait for a busy `Jobs` pool before collecting anyway.
    property max_deferred_frames : Int32
    # Watchdog polling period, or `nil` for no watchdog (no safety valve).
    getter valve_interval : Time::Span?

    # Collections this policy has run.
    getter collections = 0_u64
    # Reason for the most recent collection.
    getter last_reason = Reason::None
    # Times a collection was postponed because the `Jobs` pool was busy.
    getter deferrals = 0_u64
    # Native bytes counted since the last collection.
    getter native_bytes = 0_i64
    # Marker threads in use after install.
    getter markers = 1

    @pending_request = false
    @pending_unmap = false
    @deferred = 0
    @valve_trips = Atomic(UInt64).new(0_u64)
    @valve_open = Atomic(Bool).new(false)
    @hard_limit = Atomic(Int64).new(Int64::MAX)
    @stop = Atomic(Bool).new(false)
    @watchdog : Thread? = nil
    @installed = false
    @live = 0_i64
    @live_collection = UInt64::MAX
    @previous_automatic = true
    @previous_divisor : Int32? = nil

    # Creates a policy. See the class documentation for each knob.
    def initialize(*, @mode : Mode = Mode::FrameBoundary, @free_space_divisor : Int32? = nil,
                   @min_threshold : Int64 = 8_i64 * 1024 * 1024,
                   @native_pressure_limit : Int64 = 64_i64 * 1024 * 1024,
                   @hard_limit_factor : Float64 = 4.0, @max_deferred_frames : Int32 = 4,
                   @valve_interval : Time::Span? = 2.milliseconds, @start_markers : Bool = true)
      raise ArgumentError.new("GCPolicy hard_limit_factor must be at least 1, got #{@hard_limit_factor}") if @hard_limit_factor < 1
      raise ArgumentError.new("GCPolicy max_deferred_frames must be nonnegative") if @max_deferred_frames < 0
      if (divisor = @free_space_divisor) && divisor < 1
        raise ArgumentError.new("GCPolicy free_space_divisor must be positive, got #{divisor}")
      end
    end

    def build(world : World) : Nil
      world.add_resource(self)
      install
    end

    def close(world : World) : Nil
      uninstall
      world.remove_resource(GCPolicy) if world.resource?(GCPolicy).same?(self)
    end

    # Applies the policy to the process. `#build` calls it; call it directly
    # only when using the policy without a World.
    def install : Nil
      return if @installed
      @installed = true
      @markers = @start_markers ? GCRuntime.start_markers : GCRuntime.markers
      GCRuntime::Pauses.install
      @previous_automatic = GCRuntime.automatic?
      if divisor = @free_space_divisor
        @previous_divisor = GCRuntime.free_space_divisor
        GCRuntime.free_space_divisor = divisor
      end
      GCRuntime.automatic = false if @mode.frame_boundary?
      update_hard_limit
      start_watchdog
    end

    # Restores automatic collection and the free-space divisor, and stops
    # the watchdog. Repeated calls have no effect.
    def uninstall : Nil
      return unless @installed
      @installed = false
      @stop.set(true, :release)
      @watchdog.try &.join
      @watchdog = nil
      GCRuntime.automatic = @previous_automatic
      @previous_divisor.try { |divisor| GCRuntime.free_space_divisor = divisor }
    end

    # Reports whether the policy is applied to the process.
    def installed? : Bool
      @installed
    end

    # Returns how often the watchdog re-enabled automatic collection.
    def valve_trips : UInt64
      @valve_trips.get(:relaxed)
    end

    # Returns the current collection threshold in bytes:
    # `2 × live / free_space_divisor`, at least `min_threshold`, where *live*
    # is the heap in use measured right after the most recent collection.
    # Like bdwgc's own trigger it scales with surviving data, not with the
    # heap's total size (with `heap / divisor` the policy collected 1.5–2×
    # more often than bdwgc) nor with uncollected garbage (which would let
    # the threshold run away).
    def threshold : Int64
      refresh_live
      divisor = ::Math.max(GCRuntime.free_space_divisor, 1)
      ::Math.max(@min_threshold, 2_i64 * @live // divisor)
    end

    # Re-measures the live heap when a collection (ours, the valve's or an
    # explicit `GC.collect`) happened since the last measurement.
    private def refresh_live : Nil
      number = GCRuntime.collections
      return if number == @live_collection
      @live_collection = number
      @live = ::Math.max(GCRuntime.heap_size - GCRuntime.free_bytes - GCRuntime.bytes_since_gc, 0_i64)
    end

    # Asks for a full collection at the next boundary. With *unmap*, empty
    # pages are returned to the OS. Use after a scene unload or level change,
    # never per frame or per removal.
    def request_collect(unmap : Bool = false) : Nil
      @pending_request = true
      @pending_unmap ||= unmap
    end

    # Reports whether a requested collection is waiting for the boundary.
    def collect_requested? : Bool
      @pending_request
    end

    # Counts *bytes* of native memory released or orphaned toward the next
    # collection. Equivalent to `GCRuntime.note_native`, which shards that
    # don't depend on the ECS call directly.
    def note_native_release(bytes : Int) : Nil
      GCRuntime.note_native(bytes)
    end

    # Returns cumulative pause statistics since the probe was installed.
    def pauses : GCRuntime::Pauses::Snapshot
      GCRuntime::Pauses.snapshot
    end

    # Runs at the frame boundary on the World thread. Collects if a trigger
    # fired and *jobs* (when given) is idle, and returns whether it did.
    def frame_boundary(jobs : Jobs? = nil) : Bool
      install unless @installed
      @native_bytes += GCRuntime.take_native_pressure
      reason = trigger
      unless reason.none?
        if jobs && !jobs.idle? && @deferred < @max_deferred_frames
          @deferred += 1
          @deferrals += 1
          return false
        end
        collect(reason)
        return true
      end
      close_valve
      false
    ensure
      update_hard_limit
    end

    private def trigger : Reason
      return Reason::Requested if @pending_request
      return Reason::None if @mode.automatic?
      return Reason::NativePressure if @native_bytes >= @native_pressure_limit
      return Reason::Threshold if GCRuntime.bytes_since_gc + @native_bytes >= threshold
      Reason::None
    end

    private def collect(reason : Reason) : Nil
      unmap = @pending_unmap
      @pending_request = false
      @pending_unmap = false
      @deferred = 0
      @native_bytes = 0_i64
      GCRuntime.collect(unmap: unmap)
      @collections += 1
      @last_reason = reason
      close_valve
    end

    private def close_valve : Nil
      if @mode.frame_boundary? && @valve_open.get(:acquire)
        @valve_open.set(false, :release)
        GCRuntime.automatic = false
      end
    end

    private def update_hard_limit : Nil
      @hard_limit.set((threshold * @hard_limit_factor).to_i64, :relaxed)
    end

    private def start_watchdog : Nil
      interval = @valve_interval
      return unless interval && @mode.frame_boundary?
      @stop.set(false, :release)
      nanos = interval.total_nanoseconds.to_i64.clamp(100_000_i64, 1_000_000_000_i64)
      @watchdog = Thread.new("garnet.gc-valve") { watch(nanos) }
    end

    # Sleeps the calling OS thread without touching the fiber scheduler
    # or allocating. Windows has no `nanosleep`, so it rounds up to whole
    # milliseconds through `Sleep`.
    protected def self.native_sleep(nanos : Int64) : Nil
      {% if flag?(:win32) %}
        LibC.Sleep(LibC::DWORD.new((nanos + 999_999) // 1_000_000))
      {% else %}
        request = LibC::Timespec.new
        request.tv_sec = typeof(request.tv_sec).new(nanos // 1_000_000_000)
        request.tv_nsec = typeof(request.tv_nsec).new(nanos % 1_000_000_000)
        LibC.nanosleep(pointerof(request), nil)
      {% end %}
    end

    # The watchdog loop. It never allocates, so it never triggers a
    # collection or runs finalizers itself.
    private def watch(nanos : Int64) : Nil
      until @stop.get(:acquire)
        GCPolicy.native_sleep(nanos)
        next if @valve_open.get(:acquire)
        if GCRuntime.bytes_since_gc > @hard_limit.get(:relaxed)
          @valve_open.set(true, :release)
          @valve_trips.add(1, :relaxed)
          GCRuntime.automatic = true
        end
      end
    end
  end
end
