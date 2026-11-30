module Garnet
  # :nodoc:
  abstract class StateMachine
    def apply(world : World) : Nil
    end
  end

  # A stack of enum states such as title, playing and paused screens.
  #
  # ```
  # enum Mode
  #   Title
  #   Playing
  #   Paused
  # end
  #
  # world.add_state(Mode::Title)
  # world.state(Mode).on_enter(Mode::Playing) { |w| spawn_level(w) }
  # world.schedule.add(:update, in_state: Mode::Playing) { |w, dt| play(w, dt) }
  # world.state(Mode).push(Mode::Paused) # Playing systems stop; Playing is not exited
  # ```
  #
  # Requested changes apply at the start of the next frame, in request order.
  # `#set` exits the current state and enters the new one. `#push` pauses the
  # current state and enters the new one on top. `#pop` exits the top state
  # and resumes the one below.
  class States(T) < StateMachine
    private enum Op
      Set
      Push
      Pop
    end

    private record Hook(T), state : T, registration : Schedule::Registration, block : Proc(World, Nil)

    @stack : Array(T)
    @pending = [] of {Op, T?}
    @enter = [] of Hook(T)
    @exit = [] of Hook(T)
    @pause = [] of Hook(T)
    @resume = [] of Hook(T)
    @entered_initial = false

    # :nodoc:
    def initialize(initial : T, @world : World? = nil)
      @stack = [initial]
    end

    # Returns the active (top) state.
    def current : T
      @stack.last
    end

    # Returns the state stack from bottom to top.
    def stack : Array(T)
      @stack.dup
    end

    # Reports whether *state* is anywhere on the stack.
    def includes?(state : T) : Bool
      @stack.includes?(state)
    end

    # Reports whether *state* is the active state.
    def in?(state : T) : Bool
      current == state
    end

    # Replaces the active state at the next frame.
    def set(state : T) : Nil
      @pending << {Op::Set, state}
    end

    # Pauses the active state and makes *state* active at the next frame.
    def push(state : T) : Nil
      @pending << {Op::Push, state}
    end

    # Exits the active state and resumes the one below at the next frame.
    #
    # Popping the last state is ignored.
    def pop : Nil
      @pending << {Op::Pop, nil}
    end

    # Replaces the active state now, running exit and enter hooks before returning.
    #
    # Use this from menus that must draw and handle input on the new screen in
    # the same frame. Any queued changes apply first, in order.
    def set!(state : T) : Nil
      set(state)
      apply_now
    end

    # Pushes *state* now, running pause and enter hooks before returning.
    def push!(state : T) : Nil
      push(state)
      apply_now
    end

    # Pops the active state now, running exit and resume hooks before returning.
    def pop! : Nil
      pop
      apply_now
    end

    private def apply_now : Nil
      world = @world || raise Garnet::World::Error.new("Immediate state changes need a state machine created by World#add_state")
      apply(world)
    end

    # Reports whether changes are waiting for the next frame.
    def pending? : Bool
      !@pending.empty?
    end

    # Runs *block* when *state* becomes active through `set` or `push`, and for
    # the initial state on the first frame.
    def on_enter(state : T, &block : World ->) : Schedule::Registration
      hook(@enter, state, block)
    end

    # Runs *block* when *state* stops being active through `set` or `pop`.
    def on_exit(state : T, &block : World ->) : Schedule::Registration
      hook(@exit, state, block)
    end

    # Runs *block* when another state is pushed over *state*.
    def on_pause(state : T, &block : World ->) : Schedule::Registration
      hook(@pause, state, block)
    end

    # Runs *block* when *state* becomes active again after a pop.
    def on_resume(state : T, &block : World ->) : Schedule::Registration
      hook(@resume, state, block)
    end

    # :nodoc:
    def apply(world : World) : Nil
      unless @entered_initial
        @entered_initial = true
        run(@enter, current, world)
      end
      until @pending.empty?
        op, state = @pending.shift
        case op
        in .set?
          run(@exit, current, world)
          @stack[-1] = state.not_nil!
          run(@enter, current, world)
        in .push?
          run(@pause, current, world)
          @stack << state.not_nil!
          run(@enter, current, world)
        in .pop?
          next if @stack.size < 2
          run(@exit, current, world)
          @stack.pop
          run(@resume, current, world)
        end
      end
    end

    private def hook(list, state, block) : Schedule::Registration
      registration = Schedule::Registration.new { |closed| list.reject! { |entry| entry.registration.same?(closed) } }
      list << Hook(T).new(state, registration, block)
      @world.try &.track_registration(registration)
      registration
    end

    private def run(list, state, world) : Nil
      list.dup.each do |entry|
        if entry.state == state && !entry.registration.closed?
          world.boundary { entry.block.call(world) }
        end
      end
    end
  end
end
