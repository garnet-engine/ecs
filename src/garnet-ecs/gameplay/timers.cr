module Garnet
  # World resource holding callbacks scheduled with `World#after` and
  # `World#every`. Installed by `Gameplay`.
  class Callbacks
    # :nodoc:
    class Entry
      getter registration : Schedule::Registration
      getter clock : Clock
      getter owner : Entity?
      property remaining : Float64
      getter interval : Float64?
      property times_left : Int32?
      getter block : Proc(World, Nil)

      def initialize(@registration, @clock, @owner, @remaining, @interval, @times_left, @block)
      end
    end

    @lists = {[] of Entry, [] of Entry, [] of Entry}

    # Returns the number of pending callbacks.
    def size : Int32
      @lists.sum { |list| list.count { |entry| !entry.registration.closed? } }
    end

    # :nodoc:
    def add(world : World, delay : Float64, interval : Float64?, times : Int32?, clock : Clock, owner : Entity?, name : String?, block : Proc(World, Nil)) : Schedule::Registration
      clock.check_automatic("Scheduled callbacks")
      registration = Schedule::Registration.new(name) { }
      list(clock) << Entry.new(registration, clock, owner, delay, interval, times, block)
      world.track_registration(registration)
    end

    # :nodoc:
    # Fires callbacks due on *clock* after *seconds* elapse. Disabled
    # registrations are paused; callbacks whose owner died are closed.
    def advance(world : World, clock : Clock, seconds : Float64) : Nil
      entries = list(clock)
      return if entries.empty?
      count = entries.size
      write = 0
      count.times do |index|
        entry = entries.unsafe_fetch(index)
        keep = step(world, entry, seconds)
        if keep
          entries[write] = entry
          write += 1
        end
      end
      # Callbacks scheduled while firing start counting next tick.
      (count...entries.size).each do |index|
        entries[write] = entries.unsafe_fetch(index)
        write += 1
      end
      entries.truncate(0, write)
    end

    private def step(world : World, entry : Entry, seconds : Float64) : Bool
      registration = entry.registration
      return false if registration.closed?
      if (owner = entry.owner) && owner.dead?
        registration.close
        return false
      end
      return true unless registration.enabled?
      entry.remaining -= seconds
      while entry.remaining <= 0
        entry.block.call(world)
        return false if registration.closed?
        interval = entry.interval
        if interval.nil? || ((left = entry.times_left) && (entry.times_left = left - 1) <= 0)
          registration.close
          return false
        end
        entry.remaining += interval
      end
      true
    end

    private def list(clock : Clock) : Array(Entry)
      @lists[clock.value]
    end
  end

  # Emitted when a `Timer` component completes a cycle.
  record TimerFinished, entity : Entity, tag : String?

  # Emitted when a `Cooldown` component becomes ready again.
  record CooldownReady, entity : Entity, tag : String?

  # Emitted just before a `Lifetime` component destroys its entity.
  record LifetimeExpired, entity : Entity

  # Counts toward a duration and emits `TimerFinished` each time it completes.
  #
  # One-shot timers stay finished until `#reset`; repeating timers restart and
  # carry the overshoot into the next cycle.
  #
  # ```
  # spawner = world.spawn(Garnet::Timer.new(3.seconds, repeat: true, tag: "wave"))
  # world.events(Garnet::TimerFinished) { |event| spawn_wave if event.tag == "wave" }
  # spawner.mut(Garnet::Timer).pause
  # ```
  struct Timer < Component
    # :nodoc:
    def install(world : World, entity : Entity)
      Gameplay.install(world)
      world.set(entity, self)
    end

    @duration : Float64
    @elapsed = 0.0
    @finished = false
    @just_finished = false
    @paused = false
    getter? repeat : Bool
    getter clock : Clock
    getter tag : String?

    # Creates a timer for *duration*. *clock* selects the world clock that
    # advances it (see `Clock`); with `Clock::Manual` the owning system calls
    # `#tick`.
    def initialize(duration : Time::Span, *, @repeat = false, @clock : Clock = Clock::Frame, @tag : String? = nil)
      @duration = Durations.seconds(duration, "Timer duration", allow_zero: !@repeat)
    end

    # Length of one cycle.
    def duration : Time::Span
      @duration.seconds
    end

    # Time accumulated in the current cycle.
    def elapsed : Time::Span
      @elapsed.seconds
    end

    # Time left in the current cycle.
    def remaining : Time::Span
      (@duration - @elapsed).clamp(0.0, @duration).seconds
    end

    # Fraction of the current cycle completed, from 0 to 1.
    def progress : Float64
      @duration <= 0 ? 1.0 : (@elapsed / @duration).clamp(0.0, 1.0)
    end

    # Reports whether a one-shot timer has completed.
    def finished? : Bool
      @finished
    end

    # Reports whether the timer completed during its most recent tick.
    def just_finished? : Bool
      @just_finished
    end

    def paused? : Bool
      @paused
    end

    # Stops the timer from advancing.
    def pause : Nil
      @paused = true
    end

    # Lets a paused timer advance again.
    def resume : Nil
      @paused = false
    end

    # Restarts the current cycle.
    def reset : Nil
      @elapsed = 0.0
      @finished = false
      @just_finished = false
    end

    # Advances by *seconds* and returns how many cycles completed. Systems
    # call this for `Clock::Manual` timers (`entity.mut(Timer).tick(dt)`);
    # manual ticks emit no events.
    def tick(seconds : Number | Time::Span) : Int32
      seconds = seconds.is_a?(Time::Span) ? seconds.total_seconds : seconds.to_f64
      @just_finished = false
      return 0 if @paused || @finished
      @elapsed += seconds
      return 0 if @elapsed < @duration
      @just_finished = true
      if @repeat
        cycles = (@elapsed / @duration).floor
        @elapsed -= cycles * @duration
        cycles.to_i32
      else
        @elapsed = @duration
        @finished = true
        1
      end
    end
  end

  # Gates an action to at most once per duration. Ready on creation unless
  # *ready* is false. Emits `CooldownReady` when it becomes ready again.
  #
  # ```
  # player << Garnet::Cooldown.new(250.milliseconds, tag: "fire")
  # if fire_pressed && player.mut(Garnet::Cooldown).trigger
  #   spawn_bullet
  # end
  # ```
  struct Cooldown < Component
    # :nodoc:
    def install(world : World, entity : Entity)
      Gameplay.install(world)
      world.set(entity, self)
    end

    @duration : Float64
    @remaining : Float64
    getter clock : Clock
    getter tag : String?

    def initialize(duration : Time::Span, *, ready : Bool = true, @clock : Clock = Clock::Frame, @tag : String? = nil)
      @duration = Durations.seconds(duration, "Cooldown duration")
      @remaining = ready ? 0.0 : @duration
    end

    # Length of the cooldown.
    def duration : Time::Span
      @duration.seconds
    end

    # Time until ready.
    def remaining : Time::Span
      @remaining.seconds
    end

    # Fraction recovered, from 0 (just triggered) to 1 (ready).
    def progress : Float64
      @duration <= 0 ? 1.0 : 1.0 - (@remaining / @duration).clamp(0.0, 1.0)
    end

    # Reports whether `#trigger` would succeed.
    def ready? : Bool
      @remaining <= 0
    end

    # Starts the cooldown if ready and returns whether it was ready.
    def trigger : Bool
      return false unless ready?
      @remaining = @duration
      true
    end

    # Makes the cooldown ready immediately, without an event.
    def reset : Nil
      @remaining = 0.0
    end

    # Advances by *seconds* and returns whether it became ready.
    def tick(seconds : Number | Time::Span) : Bool
      seconds = seconds.is_a?(Time::Span) ? seconds.total_seconds : seconds.to_f64
      return false if @remaining <= 0
      @remaining -= seconds
      if @remaining <= 0
        @remaining = 0.0
        true
      else
        false
      end
    end
  end

  # Destroys its entity (and descendants) after a duration, emitting
  # `LifetimeExpired` first.
  #
  # ```
  # world.spawn(Spark.new, Garnet::Lifetime.new(400.milliseconds))
  # ```
  struct Lifetime < Component
    # :nodoc:
    def install(world : World, entity : Entity)
      Gameplay.install(world)
      world.set(entity, self)
    end

    @duration : Float64
    @remaining : Float64
    getter clock : Clock

    def initialize(duration : Time::Span, *, @clock : Clock = Clock::Frame)
      @duration = Durations.seconds(duration, "Lifetime")
      @remaining = @duration
    end

    # Total lifetime.
    def duration : Time::Span
      @duration.seconds
    end

    # Time left before destruction.
    def remaining : Time::Span
      @remaining.seconds
    end

    # Fraction of the lifetime used, from 0 to 1. Handy for fading out.
    def progress : Float64
      @duration <= 0 ? 1.0 : 1.0 - (@remaining / @duration).clamp(0.0, 1.0)
    end

    # Advances by *seconds* and returns whether the lifetime ran out. A
    # `Clock::Manual` lifetime does not destroy its entity; the caller does.
    def tick(seconds : Number | Time::Span) : Bool
      seconds = seconds.is_a?(Time::Span) ? seconds.total_seconds : seconds.to_f64
      @remaining -= seconds
      @remaining <= 0
    end
  end

  # Emitted when an `Expiry` removes component *type* (its name) from *entity*.
  record ComponentExpired, entity : Entity, type : String

  # Removes components from its entity after a duration each: a timed
  # action for state that should only last a while, such as a `Stunned`
  # marker, an invulnerability window or a highlight. Each removal emits
  # `ComponentExpired`. Add entries with `Entity#expire`:
  #
  # ```
  # player << Stunned.new
  # player.expire(Stunned, after: 2.seconds)
  # player[Garnet::Expiry]?.try(&.progress(Stunned)) # 0.0 → 1.0, handy for fading
  # ```
  #
  # Expiring the same component again restarts its countdown. The entry
  # goes when the component is removed, by the expiry or otherwise, and the
  # `Expiry` component goes with its last entry.
  struct Expiry < Component
    # :nodoc:
    def install(world : World, entity : Entity)
      Gameplay.install(world)
      world.set(entity, self)
    end

    # :nodoc:
    record Entry, type : String, duration : Float64, remaining : Float64, clock : Clock,
      present : Proc(Entity, Bool), remove : Proc(Entity, Nil)

    getter entries : Array(Entry)

    def initialize(@entries = [] of Entry)
    end

    # Whether component *type* is set to expire.
    def expires?(type : T.class) : Bool forall T
      !entry(T.name).nil?
    end

    # Time left before component *type* is removed.
    def remaining(type : T.class) : Time::Span? forall T
      entry(T.name).try(&.remaining.seconds)
    end

    # Fraction of component *type*'s time used, from 0 to 1.
    def progress(type : T.class) : Float64? forall T
      progress(T.name)
    end

    # :ditto:
    def progress(type : String) : Float64?
      found = entry(type) || return
      found.duration <= 0 ? 1.0 : 1.0 - (found.remaining / found.duration).clamp(0.0, 1.0)
    end

    # A copy with component *type* set to expire after *duration*.
    def with(type : T.class, duration : Time::Span, clock : Clock) : self forall T
      clock.check_automatic("Expiry")
      seconds = Durations.seconds(duration, "Expiry")
      present = ->(entity : Entity) { !entity[T]?.nil? }
      remove = ->(entity : Entity) { entity.world.try(&.remove(entity, T)); nil }
      kept = @entries.reject { |item| item.type == T.name }
      Expiry.new(kept << Entry.new(T.name, seconds, seconds, clock, present, remove))
    end

    # Advances the entries on *clock* by *seconds*, removing what ran out.
    # Returns the expiry left, or nil when none is.
    protected def tick(world : World, entity : Entity, clock : Clock, seconds : Float64) : Expiry?
      left = @entries.compact_map do |item|
        next unless item.present.call(entity)
        next item unless item.clock == clock
        remaining = item.remaining - seconds
        if remaining <= 0
          item.remove.call(entity)
          world.emit(ComponentExpired.new(entity, item.type))
          nil
        else
          item.copy_with(remaining: remaining)
        end
      end
      Expiry.new(left) unless left.empty?
    end

    private def entry(type : String) : Entry?
      @entries.find { |item| item.type == type }
    end
  end

  class Entity
    # Removes this entity's *type* component after *after*, measured on
    # *clock* (see `Expiry`). Restarts the countdown if it is already set.
    def expire(type : T.class, *, after duration : Time::Span, clock : Clock = Clock::Frame) : Nil forall T
      self << (self[Expiry]? || Expiry.new).with(type, duration, clock)
    end
  end

  # :nodoc:
  module TimerSystems
    def self.run_expiry(world : World, clock : Clock, seconds : Float64) : Nil
      expiring = [] of Tuple(Entity, Expiry)
      world.query(Expiry) { |entity, expiry| expiring << {entity, expiry} }
      expiring.each do |(entity, expiry)|
        if left = expiry.tick(world, entity, clock, seconds)
          world.set(entity, left) unless left.entries == expiry.entries
        else
          world.remove(entity, Expiry)
        end
      end
    end

    def self.run(world : World, clock : Clock, seconds : Float64) : Nil
      world.query(Mut(Timer)) do |entity, cell|
        timer = cell.value
        next unless timer.clock == clock
        next if timer.paused? || (timer.finished? && !timer.just_finished?)
        completed = timer.tick(seconds)
        cell.value = timer
        completed.times { world.emit(TimerFinished.new(entity, timer.tag)) }
      end
      world.query(Mut(Timers)) do |entity, cell|
        timers = cell.value
        next unless timers.uses?(clock)
        timers.tick(seconds, clock) { |key| world.emit(TimersFinished.new(entity, key)) }
        cell.value = timers
      end
      world.query(Mut(Cooldown)) do |entity, cell|
        cooldown = cell.value
        next unless cooldown.clock == clock && !cooldown.ready?
        ready = cooldown.tick(seconds)
        cell.value = cooldown
        world.emit(CooldownReady.new(entity, cooldown.tag)) if ready
      end
      run_expiry(world, clock, seconds)
      world.query(Mut(Lifetime)) do |entity, cell|
        lifetime = cell.value
        next unless lifetime.clock == clock
        expired = lifetime.tick(seconds)
        cell.value = lifetime
        if expired
          world.emit(LifetimeExpired.new(entity))
          world.destroy(entity)
        end
      end
    end
  end
end
