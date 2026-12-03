module Garnet
  # Emitted when a script started with `World#script` runs to completion.
  record ScriptFinished, id : UInt64, tag : String?

  # A scripted sequence of waits, tweens and callbacks, for cutscenes, intros,
  # tutorials and boss patterns. Created by `World#script` or `Entity#script`
  # and advanced each frame on its `Clock`.
  #
  # ```
  # world.script(tag: "intro") do |s|
  #   s.wait 1.second
  #   s.tween(logo, Sprite, to: {alpha: 1}, over: 500.milliseconds, ease: :out_quad)
  #   s.parallel do |p|
  #     p.tween(camera, Camera, to: {zoom: 2}, over: 2.seconds)
  #     p.sequence do |q|
  #       q.wait 1.5.seconds
  #       q.call { |w| w.emit(PlayStinger.new) }
  #     end
  #   end
  #   s.wait_until { |w| w.resource(Input).any_key? }
  #   s.call { |w| w.state(Screen).set(Screen::Title) }
  # end
  # ```
  #
  # The block runs once, immediately, to build a list of steps; the steps run
  # later. Put side effects in `Builder#call`. Time left over when a step ends
  # mid-frame carries into the next step, so long scripts don't drift.
  #
  # Scripts are step lists rather than fibers: they cost no stack, run
  # deterministically on the world's thread inside the scripts system, raise
  # into the frame like any system, and can be closed at any step.
  class Script
    # :nodoc:
    abstract class Step
      # Resets per-run state before the step starts.
      def start(world : World) : Nil
      end

      # Advances by *seconds*. Returns the unused seconds once done, or `nil`.
      abstract def update(world : World, seconds : Float64) : Float64?
    end

    # :nodoc:
    class Wait < Step
      @left = 0.0

      def initialize(@seconds : Float64)
      end

      def start(world : World) : Nil
        @left = @seconds
      end

      def update(world : World, seconds : Float64) : Float64?
        @left -= seconds
        @left <= 0 ? -@left : nil
      end
    end

    # :nodoc:
    class WaitFrames < Step
      @left = 0

      def initialize(@frames : Int32)
      end

      def start(world : World) : Nil
        @left = @frames
      end

      def update(world : World, seconds : Float64) : Float64?
        return seconds if @left <= 0
        @left -= 1
        @left <= 0 ? 0.0 : nil
      end
    end

    # :nodoc:
    class WaitUntil < Step
      def initialize(@condition : Proc(World, Bool))
      end

      def update(world : World, seconds : Float64) : Float64?
        @condition.call(world) ? seconds : nil
      end
    end

    # :nodoc:
    class WaitEvent(T) < Step
      def initialize(@filter : Proc(T, Bool)?)
      end

      def update(world : World, seconds : Float64) : Float64?
        found = false
        world.events(T) do |event|
          found = true if @filter.nil? || @filter.not_nil!.call(event)
        end
        found ? seconds : nil
      end
    end

    # :nodoc:
    class Call < Step
      def initialize(@block : Proc(World, Nil))
      end

      def update(world : World, seconds : Float64) : Float64?
        @block.call(world)
        seconds
      end
    end

    # :nodoc:
    class TweenStep < Step
      def initialize(@tween : Tween)
      end

      def start(world : World) : Nil
        world.resource?(Tweens).try &.assign_id(@tween)
        @tween.rewind
      end

      def update(world : World, seconds : Float64) : Float64?
        left = @tween.advance(world, seconds)
        if left && @tween.finished?
          world.emit(TweenFinished.new(@tween.id, @tween.target, @tween.tag))
        end
        left
      end
    end

    # :nodoc:
    class Sequence < Step
      @index = 0
      @running = false

      def initialize(@steps : Array(Step))
      end

      def start(world : World) : Nil
        @index = 0
        @running = false
      end

      def update(world : World, seconds : Float64) : Float64?
        while @index < @steps.size
          step = @steps.unsafe_fetch(@index)
          unless @running
            step.start(world)
            @running = true
          end
          left = step.update(world, seconds)
          return nil unless left
          seconds = left
          @index += 1
          @running = false
        end
        seconds
      end
    end

    # :nodoc:
    # Runs branches together. Waits for all, or (as a race) for the first.
    class Parallel < Step
      @done : Array(Bool)
      @finished = 0
      @least = 0.0

      def initialize(@steps : Array(Step), @race : Bool)
        @done = Array(Bool).new(@steps.size, false)
      end

      def start(world : World) : Nil
        @done.fill(false)
        @finished = 0
        @least = Float64::INFINITY
        @steps.each &.start(world)
      end

      def update(world : World, seconds : Float64) : Float64?
        return seconds if @steps.empty?
        @steps.each_with_index do |step, index|
          next if @done.unsafe_fetch(index)
          if left = step.update(world, seconds)
            return left if @race
            @done[index] = true
            @finished += 1
            @least = {@least, left}.min
          end
        end
        @finished == @steps.size ? @least.clamp(0.0, seconds) : nil
      end
    end

    # :nodoc:
    class Repeat < Step
      @count = 0

      def initialize(@body : Sequence, @times : Int32?)
      end

      def start(world : World) : Nil
        @count = 0
        @body.start(world)
      end

      def update(world : World, seconds : Float64) : Float64?
        loop do
          return seconds if (times = @times) && @count >= times
          left = @body.update(world, seconds) || return nil
          @count += 1
          @body.start(world)
          return left if (times = @times) && @count >= times
          # An endless loop whose iteration consumed no time yields until the
          # next frame, so `repeat { wait_until { ... } }` cannot spin forever.
          return nil if @times.nil? && left >= seconds
          seconds = left
        end
      end
    end

    # Script id, matching `ScriptFinished#id`. The world's `Scripts` assigns
    # it when the script starts, so ids are unique and increasing within one
    # world. `0` until then.
    getter id = 0_u64
    # Label copied into `ScriptFinished#tag`.
    getter tag : String?
    # Clock that advances the script.
    getter clock : Clock
    # Entity whose destruction closes the script, if any.
    getter owner : Entity?
    # A paused script keeps its place.
    property? paused = false
    @closed = false
    @finished = false
    @started = false

    # :nodoc:
    def initialize(@root : Sequence, @clock : Clock, @owner : Entity?, @tag : String?)
    end

    # :nodoc:
    def id=(@id : UInt64) : UInt64
    end

    # Stops the script at its current step, without `ScriptFinished`.
    def close : Nil
      @closed = true
    end

    # Reports whether the script was closed or its owner destroyed.
    def closed? : Bool
      @closed
    end

    # Reports whether the script ran every step.
    def finished? : Bool
      @finished
    end

    # Reports whether the script will not run again.
    def done? : Bool
      @closed || @finished
    end

    # :nodoc:
    # Returns true when the script finished during this call.
    def advance(world : World, seconds : Float64) : Bool
      return false if done? || @paused
      if (owner = @owner) && owner.dead?
        close
        return false
      end
      unless @started
        @started = true
        @root.start(world)
      end
      begin
        return false unless @root.update(world, seconds)
      rescue ex
        close
        raise ex
      end
      @finished = true
    end

    # Collects script steps. Inside `parallel` and `race`, each call adds one
    # concurrent branch; use `sequence` for a multi-step branch.
    class Builder
      # :nodoc:
      getter steps = [] of Step

      # :nodoc:
      def initialize(@world : World)
      end

      # Waits for *duration* on the script's clock.
      def wait(duration : Time::Span) : Nil
        @steps << Wait.new(Durations.seconds(duration, "Wait"))
      end

      # Waits for *count* frames (or fixed ticks on `Clock::Fixed`).
      def wait_frames(count : Int32) : Nil
        raise ArgumentError.new("Frame count must be nonnegative") if count < 0
        @steps << WaitFrames.new(count)
      end

      # Waits until the block returns true, checking once per frame.
      def wait_until(&condition : World -> Bool) : Nil
        @steps << WaitUntil.new(condition)
      end

      # Waits until an event of *type* is emitted (and matches the block, if given).
      #
      # The script sees events emitted since the scripts system last ran.
      def wait_for(type : T.class) : Nil forall T
        @steps << WaitEvent(T).new(nil)
      end

      # :ditto:
      def wait_for(type : T.class, &filter : T -> Bool) : Nil forall T
        @steps << WaitEvent(T).new(filter)
      end

      # Runs the block once when the script reaches this step.
      def call(&block : World ->) : Nil
        @steps << Call.new(block)
      end

      # Emits *event* when the script reaches this step.
      def emit(event : T) : Nil forall T
        @steps << Call.new(->(world : World) { world.emit(event); nil })
      end

      # Tweens a component and waits for it. See `World#tween`.
      def tween(entity : Entity, type : C.class, *, to : T = nil, by : B = nil, from : F = nil, over : Time::Span,
                ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear, delay : Time::Span = Time::Span.zero,
                repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil) : Nil forall C, T, B, F
        @steps << TweenStep.new(Tweens.component(entity, C, to, by, from, over, ease, delay, repeat, yoyo, Clock::Frame, tag))
      end

      # Runs a block tween and waits for it. See `World#tween`.
      def tween(over : Time::Span, *, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil,
                &block : Float64 ->) : Nil
        @steps << TweenStep.new(BlockTween.new(block, nil, over, delay, repeat, yoyo, ease, Clock::Frame, tag))
      end

      # Runs a value tween and waits for it. See `World#tween`.
      def tween(*, from : V, to : V, over : Time::Span, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear,
                delay : Time::Span = Time::Span.zero, repeat : Int32 = 0, yoyo : Bool = false, tag : String? = nil,
                &block : V ->) : Nil forall V
        @steps << TweenStep.new(ValueTween(V).new(from, to, block, nil, over, delay, repeat, yoyo, ease, Clock::Frame, tag))
      end

      # Plays a tween group built like `World#tween_sequence` and waits for it.
      def tween_sequence(*, repeat : Int32 = 0, yoyo : Bool = false, ease : Animation::Ease | Animation::Easing = Animation::Ease::Linear, & : TweenGroup::Builder ->) : Nil
        builder = TweenGroup::Builder.new(@world)
        yield builder
        @steps << TweenStep.new(TweenGroup.new(builder.children, false, Time::Span.zero, repeat, yoyo, ease, Clock::Frame, nil))
      end

      # Runs each step added in the block one after another, as one step.
      def sequence(&) : Nil
        @steps << Sequence.new(collect { |builder| yield builder })
      end

      # Runs each step added in the block at the same time and waits for all.
      def parallel(&) : Nil
        @steps << Parallel.new(collect { |builder| yield builder }, race: false)
      end

      # Runs each step added in the block at the same time and continues when
      # the first finishes; the others stop where they are.
      def race(&) : Nil
        @steps << Parallel.new(collect { |builder| yield builder }, race: true)
      end

      # Repeats the steps added in the block *times* times, or forever when nil.
      # When repeating forever, an iteration that takes no time waits for the
      # next frame.
      def repeat(times : Int32? = nil, &) : Nil
        raise ArgumentError.new("Repeat count must be nonnegative") if times && times < 0
        @steps << Repeat.new(Sequence.new(collect { |builder| yield builder }), times)
      end

      private def collect(&) : Array(Step)
        builder = Builder.new(@world)
        yield builder
        builder.steps
      end
    end
  end

  # World resource that advances running scripts. Installed by `Gameplay`.
  class Scripts
    @lists = {[] of Script, [] of Script, [] of Script}
    @next_id = 0_u64

    # Number of scripts still running.
    def size : Int32
      @lists.sum { |list| list.count { |script| !script.done? } }
    end

    # Starts *script* on its clock and returns it.
    def start(script : Script) : Script
      script.clock.check_automatic("Scripts")
      script.id = @next_id += 1 if script.id == 0
      @lists[script.clock.value] << script
      script
    end

    # Closes running scripts labelled *tag*.
    def cancel(tag : String) : Int32
      cancelled = 0
      @lists.each do |list|
        list.each do |script|
          next if script.done? || script.tag != tag
          script.close
          cancelled += 1
        end
      end
      cancelled
    end

    # :nodoc:
    def advance(world : World, clock : Clock, seconds : Float64) : Nil
      list = @lists[clock.value]
      return if list.empty?
      count = list.size
      write = 0
      count.times do |index|
        script = list.unsafe_fetch(index)
        if script.advance(world, seconds)
          world.emit(ScriptFinished.new(script.id, script.tag))
        end
        unless script.done?
          list[write] = script
          write += 1
        end
      end
      (count...list.size).each do |index|
        list[write] = list.unsafe_fetch(index)
        write += 1
      end
      list.truncate(0, write)
    end
  end

  class World
    # Returns the `Scripts` resource, installing `Gameplay` if needed.
    def scripts : Scripts
      Gameplay.install(self)
      resource(Scripts)
    end

    # Builds a `Script` from the block and starts it. It begins on the next
    # scripts tick (this frame's when called before the `Update` phase).
    #
    # Pass *owner* to close the script when that entity is destroyed.
    def script(*, clock : Clock = Clock::Frame, owner : Entity? = nil, tag : String? = nil, & : Script::Builder ->) : Script
      builder = Script::Builder.new(self)
      yield builder
      scripts.start(Script.new(Script::Sequence.new(builder.steps), clock, owner, tag))
    end
  end

  class Entity
    # Starts a script owned by this entity; destroying the entity closes it.
    # See `World#script`.
    def script(*, clock : Clock = Clock::Frame, tag : String? = nil, & : Script::Builder ->) : Script
      owner = world || raise World::Error.new("Entity#script needs an entity in a World")
      owner.script(clock: clock, owner: self, tag: tag) { |builder| yield builder }
    end
  end
end
