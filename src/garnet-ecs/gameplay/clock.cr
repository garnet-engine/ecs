module Garnet
  # Selects which world clock advances a timer, tween or script.
  #
  # - `Frame` advances in the `Update` phase by the frame delta scaled by
  #   `World#time_scale` and `GameTime#scale`. Use it for most gameplay and
  #   presentation.
  # - `Fixed` advances in the `FixedUpdate` phase by the fixed step scaled by
  #   `GameTime#scale`. `World#time_scale` changes how many fixed ticks run.
  #   Use it for simulation that must stay in lockstep with physics.
  # - `Real` advances in the `Update` phase by the unscaled frame delta,
  #   ignoring both scales. Use it for menus and UI that keep animating while
  #   the game is paused or hit-stopped.
  # - `Manual` never advances on its own. The system that owns the component
  #   calls `tick` with whatever time it chooses, for example only while an
  #   AI is hunting. Only `Timer`, `Timers`, `Cooldown` and `Lifetime` accept
  #   it; callbacks, tweens and scripts raise `ArgumentError`.
  enum Clock
    Frame
    Fixed
    Real
    Manual

    # :nodoc:
    def check_automatic(what : String) : Nil
      raise ArgumentError.new("#{what} cannot use Clock::Manual; tick a Timer or Timers component instead") if manual?
    end
  end

  # World resource describing gameplay time. Installed by `Gameplay`.
  #
  # Set `#scale` for slow motion or pausing; `Clock::Frame` and `Clock::Fixed`
  # timers, tweens and scripts advance by scaled time, `Clock::Real` ones do not.
  #
  # This scale only reaches gameplay clocks. `World#time_scale` (a
  # `TimeScale`) scales every system and owns hit-stop; `Clock::Frame` time
  # is scaled by both.
  #
  # ```
  # world.game_time.scale = 0.25 # bullet time
  # world.game_time.pause        # same as scale = 0, remembering the old scale
  # ```
  class GameTime
    @scale = 1.0
    @paused_scale : Float64? = nil
    @elapsed = 0.0
    @real_elapsed = 0.0
    @fixed_elapsed = 0.0
    @delta = 0.0
    @real_delta = 0.0
    @fixed_delta = 0.0

    # Multiplier applied to `Clock::Frame` and `Clock::Fixed` time.
    getter scale : Float64

    # Sets the time scale. Raises `ArgumentError` unless finite and nonnegative.
    def scale=(value : Number) : Float64
      value = value.to_f64
      raise ArgumentError.new("Time scale must be finite and nonnegative") unless value.finite? && value >= 0
      @paused_scale = nil
      @scale = value
    end

    # Stops scaled clocks, remembering the current scale for `#resume`.
    def pause : Nil
      return if paused?
      @paused_scale = @scale
      @scale = 0.0
    end

    # Restores the scale saved by `#pause`.
    def resume : Nil
      if saved = @paused_scale
        @scale = saved
        @paused_scale = nil
      end
    end

    # Reports whether scaled time is stopped.
    def paused? : Bool
      @scale == 0.0
    end

    # Scaled time accumulated by `Clock::Frame`.
    def elapsed : Time::Span
      @elapsed.seconds
    end

    # Unscaled time accumulated by `Clock::Real`.
    def real_elapsed : Time::Span
      @real_elapsed.seconds
    end

    # Scaled time accumulated by `Clock::Fixed`.
    def fixed_elapsed : Time::Span
      @fixed_elapsed.seconds
    end

    # Scaled duration of the current frame.
    def delta : Time::Span
      @delta.seconds
    end

    # Duration of the current frame, unscaled by either scale.
    def real_delta : Time::Span
      @real_delta.seconds
    end

    # Returns the last delta, in seconds, of *clock*.
    def delta_seconds(clock : Clock = Clock::Frame) : Float64
      case clock
      in .frame?  then @delta
      in .real?   then @real_delta
      in .fixed?  then @fixed_delta
      in .manual? then 0.0
      end
    end

    # :nodoc:
    # *seconds* is the unscaled frame delta and *scaled* the delta after
    # `World#time_scale`.
    def begin_frame(seconds : Float64, scaled : Float64 = seconds) : Nil
      @real_delta = seconds
      @delta = scaled * @scale
      @real_elapsed += @real_delta
      @elapsed += @delta
    end

    # :nodoc:
    def begin_fixed(seconds : Float64) : Nil
      @fixed_delta = seconds * @scale
      @fixed_elapsed += @fixed_delta
    end
  end

  # :nodoc:
  module Durations
    def self.seconds(span : Time::Span, what : String, *, allow_zero = true) : Float64
      value = span.total_seconds
      if value < 0 || (!allow_zero && value == 0)
        raise ArgumentError.new("#{what} must be #{allow_zero ? "nonnegative" : "positive"}")
      end
      value
    end
  end
end
