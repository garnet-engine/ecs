module Garnet
  # Writable view of one component on one entity.
  #
  # Field reads go straight to storage. Field assignments, including compound
  # forms such as `position.x += 1`, write back immediately and mark the
  # component changed. Other method calls run on a copy that is written back
  # and marked changed when it differs. Use `Mut(T)` as a `World#query`
  # parameter or obtain one with `Entity#mut`.
  #
  # A `Mut` is only valid until the next structural change of its world;
  # don't keep one beyond the query or system that produced it.
  struct Mut(T)
    # :nodoc:
    def initialize(@cell : World::ComponentStore(T)?, @offset : Int32, @world : World?, @entity : Entity)
    end

    # Returns a copy of the current component value.
    def value : T
      if cell = @cell
        cell.value_at(@offset)
      else
        @entity[T]
      end
    end

    # Replaces the component value and marks it changed.
    def value=(replacement : T) : T
      if cell = @cell
        world = @world.not_nil!
        cell.replace_at(@offset, replacement, world.mark_changed)
        notify_changed(cell, world)
      else
        @entity << replacement
      end
      replacement
    end

    # :nodoc:
    # Yields a pointer to the stored value for in-place method calls, then
    # marks the value changed. Detached builders work on a copy written back.
    def __in_place(& : Pointer(T) -> R) : R forall R
      if cell = @cell
        world = @world.not_nil!
        result = yield cell.pointer_at(@offset)
        cell.touch(@offset, world.mark_changed)
        notify_changed(cell, world)
        result
      else
        copy = value
        result = yield pointerof(copy)
        self.value = copy
        result
      end
    end

    # :nodoc:
    # Yields a pointer to the stored value for reading without a copy.
    def __peek(& : Pointer(T) -> R) : R forall R
      if cell = @cell
        yield cell.pointer_at(@offset)
      else
        copy = value
        yield pointerof(copy)
      end
    end

    # Returns the entity that owns this component.
    def entity : Entity
      @entity
    end

    # Replaces the named fields in place, like `Component#copy_with`, and
    # marks the value changed once.
    def set(*, __source_file : String = __FILE__, __source_line : Int32 = __LINE__, **fields) : Nil
      if cell = @cell
        world = @world.not_nil!
        cell.pointer_at(@offset).value.__garnet_assign(**fields)
        cell.touch(@offset, world.mark_changed)
        notify_changed(cell, world, __source_file, __source_line)
      else
        self.value = value.copy_with(**fields)
      end
    end

    private def notify_changed(cell : World::ComponentStore(T), world : World, file : String? = nil, line : Int32? = nil) : Nil
      world.trace_write(@entity, cell.value_at(@offset), file, line) if world.write_probe
      return unless cell.has_change_hooks?
      return if world.running_concurrently? || world.in_par_query?
      cell.changed(@entity, cell.value_at(@offset), world)
    end

    def ==(other : T) : Bool
      value == other
    end

    def to_s(io : IO) : Nil
      value.to_s(io)
    end

    def inspect(io : IO) : Nil
      io << "Mut("
      value.inspect(io)
      io << ')'
    end

    macro method_missing(call)
      {% if call.name.ends_with?("=") && call.args.size == 1 && !%w(== != === <= >= =~).includes?(call.name.stringify) %}
        %argument = {{call.args[0]}}
        if %cell = @cell
          %world = @world.not_nil!
          # Assign the one field in place: no copy of the whole component.
          %cell.pointer_at(@offset).value.__garnet_assign({{call.name[0..-2].id}}: %argument)
          %cell.touch(@offset, %world.mark_changed)
          notify_changed(%cell, %world)
        else
          %copy = value
          %copy.__garnet_assign({{call.name[0..-2].id}}: %argument)
          self.value = %copy
        end
        %argument
      {% elsif call.args.empty? && call.named_args.nil? && !call.block %}
        \{% if T.instance_vars.any? { |ivar| ivar.name.stringify == {{call.name.stringify}} } %}
          if %cell = @cell
            %cell.pointer_at(@offset).value.{{call.name.id}}
          else
            value.{{call.name.id}}
          end
        \{% else %}
          %before = value
          %copy = %before
          %result = %copy.{{call.name.id}}
          self.value = %copy unless %copy == %before
          %result
        \{% end %}
      {% else %}
        %before = value
        %copy = %before
        %result = %copy.{{call}}
        self.value = %copy unless %copy == %before
        %result
      {% end %}
    end
  end
end
