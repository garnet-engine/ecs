module Garnet
  # Lock-free, multi-producer structural command buffer backed by
  # `Garnet::MpscQueue`.
  #
  # Systems running inside `World#par_query`, parallel schedule DAGs, or
  # concurrent `World#parallel_read` fibers can safely enqueue structural
  # mutations (`spawn`, `destroy`, `set`, `remove`, `reparent`, `emit`,
  # `relate`, `unrelate`, or custom deferred blocks) without blocking or
  # contending on locks.
  #
  # Commands are applied in FIFO order on the World thread via `#apply` (and
  # `World#commands` is automatically flushed at the end of `par_query`,
  # parallel schedule phases, and `World#flush_commands`).
  class EntityCommandBuffer
    @queue = MpscQueue(Proc(World, Nil)).new

    # Queues an entity spawn with *components* (optionally under *parent*) and
    # returns the detached `Entity` immediately so subsequent queued commands
    # can reference it.
    def spawn(*components, parent : Entity? = nil) : Entity
      entity = Entity.new
      components.each { |component| entity << component }
      @queue.push(->(world : World) do
        world.adopt(entity, parent)
        nil
      end)
      entity
    end

    # Queues destruction of *entity* and its descendants.
    def destroy(entity : Entity) : Nil
      @queue.push(->(world : World) do
        world.destroy(entity) unless entity.dead?
        nil
      end)
    end

    # Queues attaching or replacing *component* on *entity*.
    def set(entity : Entity, component : T) : Nil forall T
      @queue.push(->(world : World) do
        world.set(entity, component) unless entity.dead?
        nil
      end)
    end

    # Queues removing the component of *type* from *entity*.
    def remove(entity : Entity, type : T.class) : Nil forall T
      @queue.push(->(world : World) do
        world.remove(entity, type) unless entity.dead?
        nil
      end)
    end

    # Queues reparenting *entity* under *parent* (or making it a root).
    def reparent(entity : Entity, parent : Entity?) : Nil
      @queue.push(->(world : World) do
        world.reparent(entity, parent) unless entity.dead? || parent.try(&.dead?)
        nil
      end)
    end

    # Queues emitting *event* on the world.
    def emit(event : T) : Nil forall T
      @queue.push(->(world : World) do
        world.emit(event)
        nil
      end)
    end

    # Queues adding a typed relationship `(subject, relation, target)`.
    def relate(subject : Entity, relation : R.class, target : Entity) : Nil forall R
      @queue.push(->(world : World) do
        world.relate(subject, relation, target) unless subject.dead? || target.dead?
        nil
      end)
    end

    # Queues removing a typed relationship `(subject, relation, target)`.
    def unrelate(subject : Entity, relation : R.class, target : Entity) : Nil forall R
      @queue.push(->(world : World) do
        world.unrelate(subject, relation, target) unless subject.dead? || target.dead?
        nil
      end)
    end

    # Queues an arbitrary command to run on the World thread when flushed.
    def defer(&block : World -> Nil) : Nil
      @queue.push(block)
    end

    # Applies all queued commands to *world* inside a mutation boundary and
    # returns the number of commands executed. Must be called on the World
    # thread outside parallel execution.
    def apply(world : World) : Int32
      return 0 if @queue.empty?
      applied = 0
      world.boundary do
        applied = @queue.drain(&.call(world))
      end
      applied
    end

    # Reports whether no commands are queued.
    def empty? : Bool
      @queue.empty?
    end

    # Approximate number of queued commands.
    def size_approx : Int32
      @queue.size_approx
    end
  end
end
