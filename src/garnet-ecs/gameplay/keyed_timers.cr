module Garnet
  # Emitted when a keyed timer in a `Timers` component completes a cycle.
  record TimersFinished, entity : Entity, key : Symbol

  # Several named countdowns on one entity, such as a hunter's ward, wound
  # and recoil timers.
  #
  # ```
  # hunter.timers[:ward].start(9.seconds)
  # hunter.timers[:ward].remaining # => 9 seconds
  # hunter.timers[:ward].running?  # => true
  # world.events(Garnet::TimersFinished) { |event| shield_off(event.entity) if event.key == :ward }
  # ```
  #
  # `entity.timers[key]` adds the component on first `start`. Each key has its
  # own clock: `:frame` (default), `:fixed` and `:real` advance with the world
  # and emit `TimersFinished(entity, key)`; `:manual` keys only advance when
  # the owning system calls `entity.timers.tick(seconds)`.
  #
  # The keys live inline (up to `CAPACITY`) so the component is a plain value:
  # copies never share state, `Mut` writes mark it changed, and ticking never
  # allocates. Inside a query use `Mut(Timers)` and the key-taking methods
  # (`start(:ward, 2.seconds)`, `remaining(:ward)`).
  struct Timers < Component
    # Most keys one component holds.
    CAPACITY = 8

    # :nodoc:
    def install(world : World, entity : Entity)
      Gameplay.install(world)
      world.set(entity, self)
    end

    # :nodoc:
    record Slot, key : Symbol = :"", clock : Clock = Clock::Frame, duration : Float64 = 0.0,
      remaining : Float64 = 0.0, repeat : Bool = false, paused : Bool = false, just_finished : Bool = false

    @slots = StaticArray(Slot, 8).new(Slot.new)
    @size = 0

    def initialize
    end

    # Keys with a timer, in start order.
    def keys : Array(Symbol)
      Array(Symbol).new(@size) { |index| @slots[index].key }
    end

    # Reports whether *key* has a timer, running or not.
    def includes?(key : Symbol) : Bool
      !index(key).nil?
    end

    # Starts (or restarts) the timer *key* counting down *duration*.
    #
    # A repeating timer restarts each cycle, carrying the overshoot. A zero
    # one-shot duration leaves the timer stopped. Negative durations count as
    # zero.
    def start(key : Symbol, duration : Time::Span, *, repeat : Bool = false, clock : Clock = Clock::Frame) : Nil
      start(key, duration.total_seconds, repeat: repeat, clock: clock)
    end

    # :ditto:
    def start(key : Symbol, seconds : Number, *, repeat : Bool = false, clock : Clock = Clock::Frame) : Nil
      seconds = seconds.to_f64
      raise ArgumentError.new("Timer duration must be finite") unless seconds.finite?
      seconds = 0.0 if seconds < 0
      raise ArgumentError.new("Repeating timer duration must be positive") if repeat && seconds == 0
      slot = Slot.new(key, clock, seconds, seconds, repeat)
      if found = index(key)
        @slots[found] = slot
      else
        raise ArgumentError.new("Timers holds at most #{CAPACITY} keys") if @size == CAPACITY
        @slots[@size] = slot
        @size += 1
      end
    end

    # Removes the timer *key*.
    def stop(key : Symbol) : Nil
      return unless found = index(key)
      (found...@size - 1).each { |position| @slots[position] = @slots[position + 1] }
      @size -= 1
      @slots[@size] = Slot.new
    end

    # Time left in the current cycle; zero when stopped or absent.
    def remaining(key : Symbol) : Time::Span
      remaining_seconds(key).seconds
    end

    # `#remaining` in seconds, without rounding to nanoseconds.
    def remaining_seconds(key : Symbol) : Float64
      (slot = slot?(key)) ? slot.remaining : 0.0
    end

    # Length of one cycle; zero when absent.
    def duration(key : Symbol) : Time::Span
      ((slot = slot?(key)) ? slot.duration : 0.0).seconds
    end

    # Time spent in the current cycle.
    def elapsed(key : Symbol) : Time::Span
      (slot = slot?(key)) ? (slot.duration - slot.remaining).seconds : Time::Span.zero
    end

    # Fraction of the current cycle completed, from 0 to 1. Absent and
    # finished timers report 1.
    def progress(key : Symbol) : Float64
      slot = slot?(key)
      return 1.0 unless slot && slot.duration > 0
      (1.0 - slot.remaining / slot.duration).clamp(0.0, 1.0)
    end

    # Reports whether *key* is counting down (time left and not paused).
    def running?(key : Symbol) : Bool
      (slot = slot?(key)) ? slot.remaining > 0 && !slot.paused : false
    end

    # Reports whether *key* exists and has no time left.
    def finished?(key : Symbol) : Bool
      (slot = slot?(key)) ? slot.remaining <= 0 : false
    end

    # Reports whether *key* completed during its clock's most recent tick.
    def just_finished?(key : Symbol) : Bool
      (slot = slot?(key)) ? slot.just_finished : false
    end

    def paused?(key : Symbol) : Bool
      (slot = slot?(key)) ? slot.paused : false
    end

    # Stops *key* from advancing.
    def pause(key : Symbol) : Nil
      update(key) { |slot| slot.copy_with(paused: true) }
    end

    # Lets a paused *key* advance again.
    def resume(key : Symbol) : Nil
      update(key) { |slot| slot.copy_with(paused: false) }
    end

    # Restarts the current cycle of *key*.
    def reset(key : Symbol) : Nil
      update(key) { |slot| slot.copy_with(remaining: slot.duration, just_finished: false) }
    end

    # Reports whether any key runs on *clock*.
    def uses?(clock : Clock) : Bool
      @size.times { |index| return true if @slots[index].clock == clock }
      false
    end

    # Advances every key on *clock* by *seconds*, yielding each key once per
    # completed cycle. `Clock::Manual` is the default: call it from the system
    # that owns manual timers.
    def tick(seconds : Number, clock : Clock = Clock::Manual, & : Symbol ->) : Nil
      seconds = seconds.to_f64
      @size.times do |index|
        slot = @slots[index]
        next unless slot.clock == clock
        slot = slot.copy_with(just_finished: false) if slot.just_finished
        if slot.paused || slot.remaining <= 0
          @slots[index] = slot
          next
        end
        remaining = slot.remaining - seconds
        cycles = 0
        if remaining <= 0
          if slot.repeat
            while remaining <= 0
              remaining += slot.duration
              cycles += 1
            end
          else
            remaining = 0.0
            cycles = 1
          end
        end
        @slots[index] = slot.copy_with(remaining: remaining, just_finished: cycles > 0)
        cycles.times { yield slot.key }
      end
    end

    # :ditto:
    def tick(seconds : Number, clock : Clock = Clock::Manual) : Nil
      tick(seconds, clock) { }
    end

    # :ditto:
    def tick(span : Time::Span, clock : Clock = Clock::Manual) : Nil
      tick(span.total_seconds, clock) { }
    end

    private def index(key : Symbol) : Int32?
      @size.times { |position| return position if @slots[position].key == key }
      nil
    end

    private def slot?(key : Symbol) : Slot?
      (found = index(key)) ? @slots[found] : nil
    end

    private def update(key : Symbol, & : Slot -> Slot) : Nil
      if found = index(key)
        @slots[found] = yield @slots[found]
      end
    end

    # The timers of one entity, from `Entity#timers`. Writes go through the
    # world so they mark the component changed.
    struct View
      def initialize(@entity : Entity)
      end

      # The timer *key* of this entity.
      def [](key : Symbol) : Handle
        Handle.new(@entity, key)
      end

      # The component, or an empty one when the entity has none.
      def value : Timers
        @entity[Timers]? || Timers.new
      end

      # Keys with a timer, in start order.
      def keys : Array(Symbol)
        value.keys
      end

      # Advances the entity's `Clock::Manual` keys by *seconds* and emits
      # `TimersFinished` for each completed cycle when the entity is attached.
      def tick(seconds : Number | Time::Span) : Nil
        seconds = seconds.total_seconds if seconds.is_a?(Time::Span)
        return unless (cell = @entity.mut?(Timers)) && cell.__peek(&.value.uses?(Clock::Manual))
        world = @entity.world
        finished = nil
        cell.__in_place { |timers| timers.value.tick(seconds) { |key| (finished ||= [] of Symbol) << key } }
        if world && finished
          finished.each { |key| world.emit(TimersFinished.new(@entity, key)) }
        end
      end

      # :nodoc:
      # Yields a pointer to the stored component, adding one if needed, and
      # marks it changed. The pointer is valid only inside the block.
      def modify(& : Pointer(Timers) ->) : Nil
        cell = @entity.mut?(Timers)
        unless cell
          @entity << Timers.new
          cell = @entity.mut(Timers)
        end
        cell.__in_place { |timers| yield timers }
      end

      # :nodoc:
      # Yields a pointer to the stored component for reading, or to an empty
      # one when the entity has none.
      def peek(& : Pointer(Timers) -> R) : R forall R
        if cell = @entity.mut?(Timers)
          cell.__peek { |timers| yield timers }
        else
          empty = Timers.new
          yield pointerof(empty)
        end
      end
    end

    # One keyed timer of one entity: `entity.timers[:ward]`.
    struct Handle
      getter key : Symbol

      def initialize(@entity : Entity, @key : Symbol)
      end

      # Starts or restarts this timer, adding `Timers` to the entity if
      # needed. See `Timers#start`.
      def start(duration : Time::Span | Number, *, repeat : Bool = false, clock : Clock = Clock::Frame) : Nil
        view.modify(&.value.start(@key, duration, repeat: repeat, clock: clock))
      end

      # Removes this timer.
      def stop : Nil
        view.modify(&.value.stop(@key)) if @entity.mut?(Timers)
      end

      {% for name in %w(pause resume reset) %}
        def {{name.id}} : Nil
          view.modify(&.value.{{name.id}}(@key)) if @entity.mut?(Timers)
        end
      {% end %}

      {% for name, type in {remaining: Time::Span, remaining_seconds: Float64, duration: Time::Span, elapsed: Time::Span, progress: Float64} %}
        def {{name.id}} : {{type}}
          view.peek(&.value.{{name.id}}(@key))
        end
      {% end %}

      {% for name in %w(running? finished? just_finished? paused?) %}
        def {{name.id}} : Bool
          view.peek(&.value.{{name.id}}(@key))
        end
      {% end %}

      private def view : View
        View.new(@entity)
      end
    end
  end

  class Entity
    # The entity's keyed timers; see `Timers`.
    #
    # ```
    # entity.timers[:ward].start(2.seconds)
    # entity.timers[:ward].running?
    # ```
    def timers : Timers::View
      Timers::View.new(self)
    end
  end
end
