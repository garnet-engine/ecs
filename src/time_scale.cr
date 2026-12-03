module Garnet
  # The world's time scale: slow motion, freezes and hit-stop for every
  # system. It is a World resource: `World#time_scale` adds one on first use,
  # and each World has its own, so headless Worlds in one process never share
  # a scale. Without the resource the schedule runs unscaled.
  #
  # The effective scale is `#scale` times the strongest active hit-stop. The
  # schedule applies it to each whole frame:
  #
  # - `Update` and `PostUpdate` systems receive the scaled delta (animation,
  #   sprite flipbooks, character movement and other gameplay).
  # - `FixedUpdate` runs fewer ticks under slow motion and none while frozen,
  #   but each tick is still exactly `Schedule#fixed_seconds`, so physics stays
  #   deterministic.
  # - `Input`, `Audio`, `PrepareRender` and `Render` systems receive the
  #   unscaled delta, so input, UI and rendering keep running.
  #
  # `Schedule#add`'s `delta:` overrides the phase default for one system.
  # Changes take effect from the next frame.
  #
  # ```
  # world.time_scale.scale = 0.5                            # half speed
  # world.time_scale.hit_stop(70.milliseconds)              # freeze for 70 ms of real time
  # world.time_scale.hit_stop(200.milliseconds, scale: 0.3) # slow to 30 %
  # ```
  #
  # `GameTime#scale` and `GameTime#pause` (from `garnet-ecs/gameplay`) are a
  # separate layer that only scales gameplay timers, tweens and scripts, on
  # top of this one.
  class TimeScale
    # One hit-stop request: *remaining* unscaled seconds at *scale*.
    private record Stop, remaining : Float64, scale : Float64

    @stops = [] of Stop

    # Base multiplier for the whole schedule, before hit-stops.
    getter scale : Float64 = 1.0

    # Sets the base scale. Raises `ArgumentError` unless finite and nonnegative.
    def scale=(value : Number) : Float64
      value = value.to_f64
      raise ArgumentError.new("Time scale must be finite and nonnegative") unless value.finite? && value >= 0
      @scale = value
    end

    # Freezes (*scale* 0, the default) or slows time to *scale* for
    # *duration* of unscaled time, starting next frame. Overlapping requests
    # don't add up: while several are active, the strongest (lowest scale)
    # wins, and each expires on its own. A frame that a request ends partway
    # through is scaled in proportion, so the freeze lasts *duration* rather
    # than a whole number of frames.
    def hit_stop(duration : Time::Span, scale : Number = 0) : Nil
      seconds = duration.total_seconds
      raise ArgumentError.new("Hit-stop duration must be nonnegative") if seconds < 0
      value = scale.to_f64
      raise ArgumentError.new("Hit-stop scale must be between 0 and 1") unless value.finite? && 0 <= value <= 1
      @stops << Stop.new(seconds, value) if seconds > 0
    end

    # Reports whether a hit-stop is active.
    def hit_stopped? : Bool
      !@stops.empty?
    end

    # Scale of the strongest active hit-stop, or 1.0 without one.
    def hit_stop_scale : Float64
      @stops.min_of?(&.scale) || 1.0
    end

    # Unscaled time until the last active hit-stop ends.
    def hit_stop_remaining : Time::Span
      (@stops.max_of?(&.remaining) || 0.0).seconds
    end

    # Ends every hit-stop now.
    def clear_hit_stops : Nil
      @stops.clear
    end

    # `#scale` times `#hit_stop_scale`: the scale the next frame starts at.
    def effective_scale : Float64
      @scale * hit_stop_scale
    end

    # :nodoc:
    # Returns the scaled duration of a frame lasting *seconds*: the integral
    # of the effective scale over the frame, so a hit-stop that ends partway
    # through only scales part of it. Counts hit-stops down by *seconds*.
    def advance(seconds : Float64) : Float64
      return seconds * @scale if @stops.empty?
      total = 0.0
      start = 0.0
      ends = @stops.compact_map { |stop| stop.remaining if stop.remaining < seconds }.sort! << seconds
      ends.each do |finish|
        factor = @stops.min_of { |stop| stop.remaining > start ? stop.scale : 1.0 }
        total += (finish - start) * factor
        start = finish
      end
      @stops.reject! { |stop| stop.remaining <= seconds }
      @stops.map! { |stop| stop.copy_with(remaining: stop.remaining - seconds) }
      total * @scale
    end
  end
end
