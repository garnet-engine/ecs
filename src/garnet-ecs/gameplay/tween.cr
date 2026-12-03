module Garnet
  # Emitted when a tween started with `World#tween`, `Entity#tween` or a tween
  # group completes naturally. Cancelled tweens do not emit it.
  record TweenFinished, id : UInt64, entity : Entity?, tag : String?

  # A running (or finished) tween. Returned by `Entity#tween`, `World#tween`
  # and the tween group builders; close it to cancel.
  #
  # A tween waits *delay*, then plays *duration* once plus *repeat* more times
  # (`Tween::FOREVER` repeats until closed). With *yoyo*, every other cycle
  # plays backwards. Eased progress comes from an `Animation::Ease` or any
  # `Animation::Easing` such as `Animation::CubicBezier`.
  #
  # Component tweens read their start values when the delay ends, so tweens
  # queued with delays (or in a sequence) chain from wherever the previous one
  # left the component. When several tweens write the same field, the one
  # started last wins.
  abstract class Tween
    # Pass as *repeat* to repeat until closed.
    FOREVER = -1

    # :nodoc:
    enum Status
      Waiting
      Running
      Done
      Dead
    end

    # Tween id, matching `TweenFinished#id`. The world's `Tweens` assigns it
    # when the tween first starts (for a group's children, when the group
    # starts), so ids are unique and increasing within one world and the same
    # simulation numbers its tweens the same way in every world. `0` until
    # then.
    getter id = 0_u64
    # Label copied into `TweenFinished#tag`.
    getter tag : String?
    # Clock that advances the tween when started on a world.
    getter clock : Clock
    # A paused tween keeps its place and resumes when unpaused.
    property? paused = false

    @delay : Float64
    @duration : Float64
    @repeat : Int32
    @yoyo : Bool
    @ease : Animation::Ease
    @curve : Animation::Easing?
    @elapsed = 0.0
    @started = false
    @finished = false
    @closed = false
    @on_finish : Proc(Nil)? = nil
    # :nodoc:
    property? queued = false

    # :nodoc:
    def initialize(duration : Time::Span, delay : Time::Span, @repeat : Int32, @yoyo : Bool, ease : Animation::Ease | Animation::Easing, @clock : Clock, @tag : String?)
      @duration = Durations.seconds(duration, "Tween duration")
      @delay = Durations.seconds(delay, "Tween delay")
      raise ArgumentError.new("Tween repeat must be nonnegative or Tween::FOREVER") if @repeat < FOREVER
      if ease.is_a?(Animation::Ease)
        @ease = ease
      else
        @ease = Animation::Ease::Linear
        @curve = ease
      end
    end

    # :nodoc:
    def id=(@id : UInt64) : UInt64
    end

    # Stops the tween where it is, without emitting `TweenFinished`.
    def close : Nil
      @closed = true
    end

    # Reports whether the tween was closed or its target disappeared.
    def closed? : Bool
      @closed
    end

    # Reports whether the tween completed naturally.
    def finished? : Bool
      @finished
    end

    # Reports whether the tween will not run again.
    def done? : Bool
      @finished || @closed
    end

    # Time since the tween started, including the delay.
    def elapsed : Time::Span
      @elapsed.seconds
    end

    # Delay plus all cycles, or `nil` when repeating forever.
    def total : Time::Span?
      total_seconds.try &.seconds
    end

    # Runs *block* once when the tween completes naturally. Returns `self`.
    def on_finish(&block : ->) : self
      if previous = @on_finish
        @on_finish = -> { previous.call; block.call }
      else
        @on_finish = block
      end
      self
    end

    # Returns the entity this tween writes to, if any.
    def target : Entity?
      nil
    end

    # :nodoc:
    def total_seconds : Float64?
      @repeat == FOREVER ? nil : @delay + @duration * (@repeat + 1)
    end

    # :nodoc:
    # Restarts from the beginning, re-reading start values when the delay ends.
    def rewind : Nil
      @elapsed = 0.0
      @started = false
      @finished = false
      @closed = false
    end

    # :nodoc:
    # Advances by *seconds*. Returns the unused part of *seconds* once the
    # tween is done, or `nil` while it is still running.
    def advance(world : World, seconds : Float64) : Float64?
      return 0.0 if @closed
      return seconds if @finished
      return nil if @paused
      @elapsed += seconds
      case seek(world, @elapsed)
      in .done?
        complete
        total = total_seconds || @elapsed
        (@elapsed - total).clamp(0.0, seconds)
      in .dead?
        @closed = true
        0.0
      in .waiting?, .running?
        nil
      end
    end

    # :nodoc:
    def complete : Nil
      @finished = true
      @on_finish.try &.call
    end

    # :nodoc:
    # Samples the tween at *time* seconds since it started.
    def seek(world : World, time : Float64, previous : Float64 = time) : Status
      if time < @delay
        apply(world, eased(0.0)) if @started
        return Status::Waiting
      end
      unless @started
        return Status::Dead unless capture(world)
        @started = true
      end
      local = time - @delay
      if @duration <= 0
        return apply(world, eased(final_progress)) ? Status::Done : Status::Dead
      end
      cycle = (local / @duration).floor
      if @repeat != FOREVER && cycle > @repeat
        return apply(world, eased(final_progress)) ? Status::Done : Status::Dead
      end
      progress = (local - cycle * @duration) / @duration
      progress = 1.0 - progress if @yoyo && cycle.to_i64.odd?
      apply(world, eased(progress)) ? Status::Running : Status::Dead
    end

    private def final_progress : Float64
      @yoyo && @repeat.odd? ? 0.0 : 1.0
    end

    @[AlwaysInline]
    private def eased(progress : Float64) : Float64
      if curve = @curve
        curve.transform(progress)
      else
        @ease.apply(progress)
      end
    end

    # :nodoc:
    # Reads start values. Returns false when the target is gone.
    def capture(world : World) : Bool
      true
    end

    # :nodoc:
    # Writes the eased *amount*. Returns false when the target is gone.
    abstract def apply(world : World, amount : Float64) : Bool
  end

  # :nodoc:
  module Tweening
    def self.convert(value : Number, type : Float32.class) : Float32
      value.to_f32
    end

    def self.convert(value : Number, type : Float64.class) : Float64
      value.to_f64
    end

    def self.convert(value : Number, type : Int.class)
      type.new(value)
    end

    def self.convert(value : T, type : T.class) : T forall T
      value
    end

    def self.add(a : Number, b : Number)
      a + b
    end

    def self.add(a : T, b : T) : T forall T
      if a.responds_to?(:+)
        a + b
      else
        unsupported_relative(T)
        b
      end
    end

    # Kept out of line so `add` keeps type T instead of NoReturn.
    def self.unsupported_relative(type) : Nil
      raise Garnet::Error.new("#{type} values cannot be tweened relatively (by:); use to:") unless type.nil?
    end

    # Converts the user's named tuple to one typed by *component*'s fields.
    def self.fields(component : C.class, values : N) forall C, N
      {% begin %}
        {
          {% for key in N.keys %}
            {% ivar = C.instance_vars.find { |var| var.name.stringify == key.stringify } %}
            {% raise "#{C} has no field named #{key}" unless ivar %}
            {{key.id}}: convert(values[{{key.symbolize}}], {{ivar.type}}),
          {% end %}
        }
      {% end %}
    end

    def self.read(component : C, keys : V) : V forall C, V
      {% begin %}
        { {% for key in V.keys %} {{key.id}}: component.@{{key.id}}, {% end %} }
      {% end %}
    end

    def self.sum(base : V, delta : V) : V forall V
      {% begin %}
        { {% for key in V.keys %} {{key.id}}: add(base[{{key.symbolize}}], delta[{{key.symbolize}}]), {% end %} }
      {% end %}
    end

    def self.lerp(from : V, to : V, amount : Float64) : V forall V
      {% begin %}
        { {% for key in V.keys %} {{key.id}}: Animation.lerp(from[{{key.symbolize}}], to[{{key.symbolize}}], amount), {% end %} }
      {% end %}
    end
  end

  # :nodoc:
  # Tweens named fields of component *C*; *V* is a named tuple of field types.
  class ComponentTween(C, V) < Tween
    @from : V
    @to : V

    def initialize(@entity : Entity, @target : V, @explicit_from : V?, @relative : Bool,
                   duration, delay, repeat, yoyo, ease, clock, tag)
      super(duration, delay, repeat, yoyo, ease, clock, tag)
      @from = @to = @target
    end

    def target : Entity?
      @entity
    end

    def capture(world : World) : Bool
      return false if @entity.dead?
      cell = world.mut?(@entity, C) || return false
      @from = @explicit_from || Tweening.read(cell.value, @target)
      @to = @relative ? Tweening.sum(@from, @target) : @target
      true
    end

    def apply(world : World, amount : Float64) : Bool
      return false if @entity.dead?
      cell = world.mut?(@entity, C) || return false
      value = cell.value
      value.__garnet_assign(**Tweening.lerp(@from, @to, amount))
      cell.value = value
      true
    end
  end

  # :nodoc:
  class BlockTween < Tween
    def initialize(@block : Proc(Float64, Nil), @owner : Entity?, duration, delay, repeat, yoyo, ease, clock, tag)
      super(duration, delay, repeat, yoyo, ease, clock, tag)
    end

    def target : Entity?
      @owner
    end

    def capture(world : World) : Bool
      !@owner.try(&.dead?)
    end

    def apply(world : World, amount : Float64) : Bool
      return false if @owner.try(&.dead?)
      @block.call(amount)
      true
    end
  end

  # :nodoc:
  class ValueTween(T) < Tween
    def initialize(@from : T, @to : T, @block : Proc(T, Nil), @owner : Entity?, duration, delay, repeat, yoyo, ease, clock, tag)
      super(duration, delay, repeat, yoyo, ease, clock, tag)
    end

    def target : Entity?
      @owner
    end

    def capture(world : World) : Bool
      !@owner.try(&.dead?)
    end

    def apply(world : World, amount : Float64) : Bool
      return false if @owner.try(&.dead?)
      @block.call(Animation.lerp(@from, @to, amount))
      true
    end
  end

  # :nodoc:
  # Fires a callback each time a group's playhead passes it moving forward.
  class CallTween < Tween
    def initialize(@block : Proc(World, Nil))
      super(Time::Span.zero, Time::Span.zero, 0, false, Animation::Ease::Linear, Clock::Frame, nil)
    end

    def seek(world : World, time : Float64, previous : Float64 = time) : Status
      @block.call(world) if previous < 0.0 <= time
      Status::Done
    end

    def apply(world : World, amount : Float64) : Bool
      true
    end
  end

  # A sequence or parallel group of tweens with its own timing.
  #
  # Children keep their own delays, easing and finite repeats; the group's
  # *repeat*, *yoyo* and *ease* act on the group playhead. Build one with
  # `World#tween_sequence` or `World#tween_parallel`.
  class TweenGroup < Tween
    # :nodoc:
    getter children : Array(Tween)
    @offsets : Array(Float64)
    @last = -1.0

    # :nodoc:
    def initialize(@children : Array(Tween), @parallel : Bool, delay, repeat, yoyo, ease, clock, tag)
      @offsets = [] of Float64
      length = 0.0
      @children.each do |child|
        span = child.total_seconds || raise Garnet::Error.new("Tweens inside a group cannot repeat forever")
        if @parallel
          @offsets << 0.0
          length = {length, span}.max
        else
          @offsets << length
          length += span
        end
      end
      super(length.seconds, delay, repeat, yoyo, ease, clock, tag)
    end

    # Number of direct children.
    def size : Int32
      @children.size
    end

    def rewind : Nil
      super
      @last = -1.0
      @children.each &.rewind
    end

    def apply(world : World, amount : Float64) : Bool
      time = amount * @duration
      # Moving backwards without yoyo means the group wrapped into a new cycle.
      @last = -1.0 if time < @last && !@yoyo
      previous = @last
      if @parallel
        @children.each { |child| child.seek(world, time, previous) }
      else
        active = @children.size - 1
        @offsets.each_with_index do |offset, index|
          if time < offset
            active = index - 1
            break
          end
        end
        # Rewind children ahead of the playhead last-first, then settle those
        # behind it, then sample the active one so it writes last.
        (@children.size - 1).downto(active + 1) do |index|
          @children.unsafe_fetch(index).seek(world, time - @offsets.unsafe_fetch(index), previous - @offsets.unsafe_fetch(index))
        end
        0.upto(active) do |index|
          child = @children.unsafe_fetch(index)
          offset = @offsets.unsafe_fetch(index)
          child_time = index == active ? time - offset : child.total_seconds.not_nil!
          child.seek(world, child_time, previous - offset)
        end
      end
      @last = time
      true
    end

    # Collects the children of a `TweenGroup`. Each call adds one child; in a
    # sequence they play one after another, in a parallel group together.
    class Builder
      # :nodoc:
      getter children = [] of Tween

      # :nodoc:
      def initialize(@world : World)
      end

      # Adds a component tween. See `World#tween`.
      def tween(entity : Entity, type : C.class, *, to : T = nil, by : B = nil, from : F = nil, over : Time::Span,
                ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear, delay : Time::Span = Time::Span.zero,
                repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil) : Tween forall C, T, B, F
        add Tweens.component(entity, C, to, by, from, over, ease, delay, repeat, yoyo, Clock::Frame, tag)
      end

      # Adds a block tween receiving eased progress. See `World#tween`.
      def tween(over : Time::Span, *, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil,
                &block : Float64 ->) : Tween
        add BlockTween.new(block, nil, over, delay, repeat, yoyo, ease, Clock::Frame, tag)
      end

      # Adds a value tween. See `World#tween`.
      def tween(*, from : V, to : V, over : Time::Span, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil,
                &block : V ->) : Tween forall V
        add ValueTween(V).new(from, to, block, nil, over, delay, repeat, yoyo, ease, Clock::Frame, tag)
      end

      # Adds a pause.
      def wait(duration : Time::Span) : Tween
        add BlockTween.new(->(_amount : Float64) { }, nil, duration, Time::Span.zero, 0, false, Animation::Ease::Linear, Clock::Frame, nil)
      end

      # Adds a callback that runs whenever the playhead passes it moving forward.
      def call(&block : World ->) : Tween
        add CallTween.new(block)
      end

      # Adds a nested sequence.
      def sequence(&) : Tween
        builder = Builder.new(@world)
        yield builder
        add TweenGroup.new(builder.children, false, Time::Span.zero, 0, false, Animation::Ease::Linear, Clock::Frame, nil)
      end

      # Adds a nested parallel group.
      def parallel(&) : Tween
        builder = Builder.new(@world)
        yield builder
        add TweenGroup.new(builder.children, true, Time::Span.zero, 0, false, Animation::Ease::Linear, Clock::Frame, nil)
      end

      private def add(tween : Tween) : Tween
        @children << tween
        tween
      end
    end
  end

  # World resource that advances started tweens. Installed by `Gameplay`.
  class Tweens
    @lists = {[] of Tween, [] of Tween, [] of Tween}
    @next_id = 0_u64

    # Number of tweens that are still running.
    def size : Int32
      @lists.sum { |list| list.count { |tween| !tween.done? } }
    end

    # Starts *tween* on its clock and returns it. Starting a done tween
    # restarts it; starting a running one has no effect.
    def start(tween : Tween) : Tween
      tween.clock.check_automatic("Tweens")
      assign_id(tween)
      tween.rewind if tween.done?
      unless tween.queued?
        tween.queued = true
        @lists[tween.clock.value] << tween
      end
      tween
    end

    # :nodoc:
    # Gives *tween*, and a group's children before the group itself, the next
    # ids of this world, unless it already has one.
    def assign_id(tween : Tween) : Nil
      return unless tween.id == 0
      tween.as?(TweenGroup).try &.children.each { |child| assign_id(child) }
      tween.id = @next_id += 1
    end

    # Closes every running tween targeting *entity*, or only those of *tag*.
    def cancel(entity : Entity, tag : String? = nil) : Int32
      cancelled = 0
      each_running do |tween|
        if tween.target.same?(entity) && (tag.nil? || tween.tag == tag)
          tween.close
          cancelled += 1
        end
      end
      cancelled
    end

    # Closes every running tween labelled *tag*.
    def cancel(tag : String) : Int32
      cancelled = 0
      each_running do |tween|
        if tween.tag == tag
          tween.close
          cancelled += 1
        end
      end
      cancelled
    end

    # Yields each running tween.
    def each_running(& : Tween ->) : Nil
      @lists.each { |list| list.each { |tween| yield tween unless tween.done? } }
    end

    # :nodoc:
    def advance(world : World, clock : Clock, seconds : Float64) : Nil
      list = @lists[clock.value]
      return if list.empty?
      count = list.size
      write = 0
      count.times do |index|
        tween = list.unsafe_fetch(index)
        unless tween.done?
          tween.advance(world, seconds)
          if tween.finished?
            world.emit(TweenFinished.new(tween.id, tween.target, tween.tag))
          end
        end
        if tween.done?
          tween.queued = false
        else
          list[write] = tween
          write += 1
        end
      end
      (count...list.size).each do |index|
        list[write] = list.unsafe_fetch(index)
        write += 1
      end
      list.truncate(0, write)
    end

    # :nodoc:
    def self.component(entity : Entity, type : C.class, to : T, by : B, from : F, over, ease, delay, repeat, yoyo, clock, tag) : Tween forall C, T, B, F
      {% begin %}
        {% if T == Nil && B == Nil %}
          {% raise "Component tweens need `to:` or `by:` field values" %}
        {% elsif T != Nil && B != Nil %}
          {% raise "Pass either `to:` or `by:`, not both" %}
        {% end %}
        values = Tweening.fields(C, {{(T == Nil ? "by" : "to").id}})
        {% if T == Nil %}
          Tweening.sum(values, values) # fails early for types without `+`
        {% end %}
        {% if F == Nil %}
          explicit = nil
        {% else %}
          explicit = Tweening.fields(C, from).as(typeof(values))
        {% end %}
        ComponentTween(C, typeof(values)).new(entity, values, explicit, {{T == Nil}}, over, delay, repeat, yoyo, ease, clock, tag)
      {% end %}
    end
  end

  class World
    # Returns the `Tweens` resource, installing `Gameplay` if needed.
    def tweens : Tweens
      Gameplay.install(self)
      resource(Tweens)
    end

    # Tweens fields of *entity*'s *type* component and returns the running tween.
    #
    # Give target values with `to:` or offsets from the start values with
    # `by:`. Numbers convert to each field's type. Start values are read when
    # the delay ends unless `from:` names them. Supported field types are those
    # of `Animation.lerp`: floats, integers, `Garnet::Color`, math vectors and
    # quaternions, and any type with `lerp(other, Float32)`.
    #
    # ```
    # world.tween(ship, Transform, to: {x: 100, scale_x: 2}, over: 300.milliseconds, ease: :out_cubic)
    # world.tween(door, Door, by: {angle: 90}, over: 1.second, delay: 200.milliseconds)
    # world.tween(light, Light, to: {intensity: 0}, over: 2.seconds, repeat: Garnet::Tween::FOREVER, yoyo: true)
    # ```
    #
    # The tween closes itself if the entity is destroyed or loses the component.
    def tween(entity : Entity, type : C.class, *, to : T = nil, by : B = nil, from : F = nil, over : Time::Span,
              ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear, delay : Time::Span = Time::Span.zero,
              repeat : Int32 = 0, yoyo : Bool = false, clock : Clock = Clock::Frame, tag : String? = nil) : Tween forall C, T, B, F
      tweens.start(Tweens.component(entity, C, to, by, from, over, ease, delay, repeat, yoyo, clock, tag))
    end

    # Calls *block* with eased progress (0 to 1, overshooting for back and
    # elastic curves) over *over*, for resources, materials and anything else.
    #
    # ```
    # world.tween(1.second, ease: :in_out_sine) { |t| w.resource(Fade).alpha = t.to_f32 }
    # ```
    #
    # Pass *owner* to stop the tween when that entity is destroyed.
    def tween(over : Time::Span, *, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
              delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false,
              clock : Clock = Clock::Frame, owner : Entity? = nil, tag : String? = nil, &block : Float64 ->) : Tween
      tweens.start(BlockTween.new(block, owner, over, delay, repeat, yoyo, ease, clock, tag))
    end

    # Interpolates from *from* to *to* with `Animation.lerp` and calls *block*
    # with each value.
    #
    # ```
    # world.tween(from: Garnet::Color::BLACK, to: Garnet::Color::WHITE, over: 500.milliseconds) do |color|
    #   world.resource(ClearColor).value = color
    # end
    # ```
    def tween(*, from : V, to : V, over : Time::Span, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
              delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false,
              clock : Clock = Clock::Frame, owner : Entity? = nil, tag : String? = nil, &block : V ->) : Tween forall V
      tweens.start(ValueTween(V).new(from, to, block, owner, over, delay, repeat, yoyo, ease, clock, tag))
    end

    # Starts a group whose children play one after another.
    #
    # ```
    # world.tween_sequence(repeat: Garnet::Tween::FOREVER) do |s|
    #   s.tween(coin, Transform, by: {y: -8}, over: 200.milliseconds, ease: :out_quad)
    #   s.tween(coin, Transform, by: {y: 8}, over: 200.milliseconds, ease: :in_quad)
    #   s.call { |w| w.emit(Bounced.new) }
    #   s.wait 100.milliseconds
    # end
    # ```
    def tween_sequence(*, delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false,
                       ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                       clock : Clock = Clock::Frame, tag : String? = nil, & : TweenGroup::Builder ->) : TweenGroup
      builder = TweenGroup::Builder.new(self)
      yield builder
      group = TweenGroup.new(builder.children, false, delay, repeat, yoyo, ease, clock, tag)
      tweens.start(group)
      group
    end

    # Starts a group whose children play together. See `#tween_sequence`.
    def tween_parallel(*, delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false,
                       ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                       clock : Clock = Clock::Frame, tag : String? = nil, & : TweenGroup::Builder ->) : TweenGroup
      builder = TweenGroup::Builder.new(self)
      yield builder
      group = TweenGroup.new(builder.children, true, delay, repeat, yoyo, ease, clock, tag)
      tweens.start(group)
      group
    end
  end

  class Entity
    # Tweens fields of this entity's *type* component. See `World#tween`.
    #
    # ```
    # entity.tween(Transform, to: {x: 100, scale_x: 2}, over: 300.milliseconds, ease: :out_cubic)
    # ```
    def tween(type : C.class, *, to : T = nil, by : B = nil, from : F = nil, over : Time::Span,
              ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear, delay : Time::Span = Time::Span.zero,
              repeat : Int32 = 0, yoyo : Bool = false, clock : Clock = Clock::Frame, tag : String? = nil) : Tween forall C, T, B, F
      owner = world || raise World::Error.new("Entity#tween needs an entity in a World")
      owner.tween(self, C, to: to, by: by, from: from, over: over, ease: ease, delay: delay, repeat: repeat, yoyo: yoyo, clock: clock, tag: tag)
    end

    # Closes running tweens on this entity, optionally only those labelled *tag*.
    def cancel_tweens(tag : String? = nil) : Int32
      world.try(&.resource?(Tweens)).try(&.cancel(self, tag)) || 0
    end
  end
end
