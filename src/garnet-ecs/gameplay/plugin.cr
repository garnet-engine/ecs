module Garnet
  # Installs the gameplay clock, timers, tweens and scripts.
  #
  # `World#after`, `World#every`, `World#tween`, `World#script`, the `Timer`, `Timers`,
  # `Cooldown` and `Lifetime` components and `World#game_time` install it on
  # first use; add it explicitly to control ordering or to run component
  # timers before anything has been scheduled.
  #
  # Systems, all in registration order within their phase:
  #
  # | Name                      | Phase         | Order | Work                                   |
  # |---------------------------|---------------|-------|----------------------------------------|
  # | `gameplay.time`           | `Input`       | -1000 | Updates `GameTime` for the frame       |
  # | `gameplay.fixed`          | `FixedUpdate` | -1000 | Fixed-clock timers, scripts and tweens |
  # | `gameplay.timers`         | `Update`      | -1000 | `after`/`every`, `Timer`, `Timers`, `Cooldown`, `Lifetime`, `Expiry` |
  # | `gameplay.scripts`        | `Update`      | -900  | Scripts                                |
  # | `gameplay.tweens`         | `Update`      | -800  | Tweens                                 |
  #
  # Gameplay systems at the default order 0 therefore see this frame's timer,
  # script and tween results and events.
  class Gameplay
    include Plugin

    # Order of the gameplay systems within their phases.
    ORDER = -1000

    # Installs the plugin into *world* unless it is already present.
    def self.install(world : World) : Nil
      world.require_plugin(Gameplay) unless world.resource?(Tweens)
    end

    def build(world : World) : Nil
      time = world.add_resource(GameTime.new)
      timers = world.add_resource(Callbacks.new)
      scripts = world.add_resource(Scripts.new)
      tweens = world.add_resource(Tweens.new)
      schedule = world.schedule

      schedule.add(:input, ORDER, name: "gameplay.time") do |w, _|
        time.begin_frame(w.schedule.frame_seconds, w.schedule.scaled_frame_seconds)
      end
      schedule.add(:fixed_update, ORDER, name: "gameplay.fixed") do |w, _|
        time.begin_fixed(w.schedule.fixed_seconds.to_f64)
        delta = time.delta_seconds(Clock::Fixed)
        timers.advance(w, Clock::Fixed, delta)
        TimerSystems.run(w, Clock::Fixed, delta)
        scripts.advance(w, Clock::Fixed, delta)
        tweens.advance(w, Clock::Fixed, delta)
      end
      schedule.add(:update, ORDER, name: "gameplay.timers") do |w, _|
        frame, real = time.delta_seconds(Clock::Frame), time.delta_seconds(Clock::Real)
        timers.advance(w, Clock::Real, real)
        timers.advance(w, Clock::Frame, frame)
        TimerSystems.run(w, Clock::Real, real)
        TimerSystems.run(w, Clock::Frame, frame)
      end
      schedule.add(:update, ORDER + 100, name: "gameplay.scripts") do |w, _|
        scripts.advance(w, Clock::Real, time.delta_seconds(Clock::Real))
        scripts.advance(w, Clock::Frame, time.delta_seconds(Clock::Frame))
      end
      schedule.add(:update, ORDER + 200, name: "gameplay.tweens") do |w, _|
        tweens.advance(w, Clock::Real, time.delta_seconds(Clock::Real))
        tweens.advance(w, Clock::Frame, time.delta_seconds(Clock::Frame))
      end
    end

    def close(world : World) : Nil
      world.remove_resource(GameTime)
      world.remove_resource(Callbacks)
      world.remove_resource(Scripts)
      world.remove_resource(Tweens)
    end
  end

  class World
    # Returns the `GameTime` resource, installing `Gameplay` if needed.
    def game_time : GameTime
      Gameplay.install(self)
      resource(GameTime)
    end

    # Calls *block* once after *delay* on *clock* and returns a registration.
    #
    # Close the registration to cancel; disable it (`enabled = false`) to
    # pause. Pass *owner* to cancel when that entity is destroyed. Called
    # inside `Plugin#build`, the timer belongs to that plugin.
    #
    # ```
    # world.after(2.seconds) { |w| w.emit(SpawnBoss.new) }
    # ```
    def after(delay : Time::Span, *, clock : Clock = Clock::Frame, owner : Entity? = nil, name : String? = nil, &block : World ->) : Schedule::Registration
      Gameplay.install(self)
      resource(Callbacks).add(self, Durations.seconds(delay, "Delay"), nil, nil, clock, owner, name, block)
    end

    # Calls *block* every *interval* on *clock* and returns a registration.
    #
    # The first call happens after one interval, or at the next tick with
    # `immediately: true`. *times* limits the number of calls. A long frame
    # fires once per elapsed interval. See `#after` for closing and pausing.
    #
    # ```
    # spawner = world.every(500.milliseconds, times: 10) { |w| spawn_enemy(w) }
    # spawner.enabled = false # pause
    # ```
    def every(interval : Time::Span, *, immediately : Bool = false, times : Int32? = nil, clock : Clock = Clock::Frame,
              owner : Entity? = nil, name : String? = nil, &block : World ->) : Schedule::Registration
      Gameplay.install(self)
      seconds = Durations.seconds(interval, "Interval", allow_zero: false)
      raise ArgumentError.new("times must be positive") if times && times <= 0
      resource(Callbacks).add(self, immediately ? 0.0 : seconds, seconds, times, clock, owner, name, block)
    end
  end
end
