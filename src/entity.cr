# Represents a detached builder node or an attached entity in a `World`.
#
# Indexing by component type reads a component. Indexing by an integer reads
# a direct child. Adopt a detached tree before scheduling it in a world.
class Garnet::Entity
  include Indexable(Entity)

  # Entities are compared and hashed by identity, not by their children.
  # (`Indexable` would otherwise compare child lists, making `Set(Entity)` and
  # `Hash(Entity, _)` cost proportional to subtree size.)
  def ==(other : Entity) : Bool
    same?(other)
  end

  # :ditto:
  def ==(other) : Bool
    false
  end

  # :ditto:
  def hash(hasher)
    hasher.reference(self)
  end

  # Returns the world associated with this node, or `nil` for a detached builder.
  getter world : World?
  @id = 0_u64
  # Returns the parent recorded by the owning world, when present.
  getter parent : Entity?
  @handle : EntityHandle?
  @components : Array({Int32, Component})?
  @children = [] of Entity
  @actions = [] of Action
  @systems = PriorityQueue(System).new
  # Reports whether this entity has been marked dead or destroyed.
  getter? dead = false

  # Returns the entity's id, unique within its `World` and never reused there.
  #
  # The world assigns ids in increasing order as entities join it, starting
  # at 1. The id stays the same for the entity's whole life (and afterwards,
  # for logs written from removal hooks), so use it as a hash key or in log
  # lines instead of `object_id`, which the garbage collector can reuse for a
  # later object. Raises for a detached builder; see `#id?`.
  def id : UInt64
    id? || raise World::Error.new("Entity has no World")
  end

  # Returns the entity's id within its world, or `nil` for a detached builder.
  def id? : UInt64?
    @id unless @id == 0
  end

  # Writes `Entity#<id>`, or `Entity(detached)` for a builder.
  def to_s(io : IO) : Nil
    if id = id?
      io << "Entity#" << id
    else
      io << "Entity(detached)"
    end
  end

  # :ditto:
  def inspect(io : IO) : Nil
    to_s(io)
  end

  # Returns the assigned world handle, raising for a detached builder.
  def handle : EntityHandle
    @handle || raise World::Error.new("Entity has no World")
  end

  # Installs or replaces *component*, following the owning world's mutation rules.
  def <<(component : Component)
    if owner = @world
      component.install(owner, self)
    else
      tid = component.class.crystal_type_id
      list = @components ||= Array({Int32, Component}).new(4)
      list.each_with_index do |(id, _), idx|
        if id == tid
          list[idx] = {tid, component}
          return component
        end
      end
      list << {tid, component}
      component
    end
  end

  # Returns the component of *type*, or raises `KeyError` when absent.
  def [](type : T.class) : T forall T
    self[type]? || raise KeyError.new("Entity has no #{type} component")
  end

  # Returns the component of *type*, or `nil` when absent.
  def []?(type : T.class) : T? forall T
    if owner = @world
      owner.get?(self, type)
    elsif list = @components
      tid = type.crystal_type_id
      list.each do |(id, comp)|
        return comp.as?(T) if id == tid
      end
      nil
    end
  end

  # Returns a writable view of the component of *type*, raising `KeyError` when absent.
  #
  # ```
  # entity.mut(Health).points -= 10
  # ```
  def mut(type : T.class) : Mut(T) forall T
    mut?(type) || raise KeyError.new("Entity has no #{type} component")
  end

  # Returns a writable view of the component of *type*, or `nil` when absent.
  def mut?(type : T.class) : Mut(T)? forall T
    if owner = @world
      owner.mut?(self, type)
    elsif has_detached_component?(type)
      Mut(T).new(nil, -1, nil, self)
    end
  end

  private def has_detached_component?(type : T.class) : Bool forall T
    if list = @components
      tid = type.crystal_type_id
      list.each { |(id, _)| return true if id == tid }
    end
    false
  end

  # Returns a handle to store in other components; see `EntityHandle#resolve?`.
  def ref : EntityHandle
    handle
  end

  # Yields the listed components of this entity; see `World#with`.
  #
  # Works on detached builders too, reading and writing their own components.
  def with(*types : *T, &) forall T
    with?(*types) { |*values| return yield *values }
    raise KeyError.new("Entity is missing a component of #{types.map(&.name).join(", ")}")
  end

  # Yields the listed components when all are present; see `World#with?`.
  def with?(*types : *T, &) : Bool forall T
    if owner = @world
      return owner.with?(self, *types) { |*values| yield *values }
    end
    {% begin %}
      {% for type in T %}
        {% component = type.instance < ::Garnet::Mut ? type.instance.type_vars[0] : type.instance %}
        return false unless has_detached_component?({{component}})
      {% end %}
      yield {% for type, index in T %}{% if index > 0 %}, {% end %}{% if type.instance < ::Garnet::Mut %}{{type.instance}}.new(nil, -1, nil, self){% else %}self[{{type.instance}}]{% end %}{% end %}
    {% end %}
    true
  end

  # Installs or replaces each of *components* and returns `self`.
  def add(*components : Component) : self
    components.each { |component| self << component }
    self
  end

  # Returns the entity's `Name`, if it has one.
  def name? : String?
    self[Name]?.try(&.value)
  end

  # Removes the slot for *component*'s concrete type.
  def delete(component : Component)
    delete(component.class)
  end

  # Removes the component of *type*, deferring through the world when attached.
  def delete(type : T.class) forall T
    if owner = @world
      owner.remove(self, type)
    elsif list = @components
      tid = type.crystal_type_id
      if idx = list.index { |(id, _)| id == tid }
        removed = list.delete_at(idx)[1]
        @components = nil if list.empty?
        removed
      end
    end
  end

  # Returns direct children that have a component of *type*.
  def all_with_component(type : T.class) : Array(Entity) forall T
    @children.select { |child| child.has_component?(type) }
  end

  # Reports whether a component of *type* is currently readable on this node.
  def has_component?(type : T.class) : Bool forall T
    !self[type]?.nil?
  end

  # Adds *action* to the node's update hooks.
  def <<(action : Action)
    if @world
      change_updates { @actions << action }
      return
    end
    @actions << action
  end

  # Removes *action* from the node's update hooks.
  def delete(action : Action)
    if @world
      change_updates { @actions.delete(action) }
      return
    end
    @actions.delete(action)
  end

  # Adds the node-local system *sys* to this entity's update hooks.
  def <<(sys : System)
    if @world
      change_updates { @systems << sys }
      return
    end
    @systems << sys
  end

  # Removes the node-local system *sys* from this entity's update hooks.
  def delete(sys : System)
    if @world
      change_updates { @systems.delete(sys) }
      return
    end
    @systems.delete(sys)
  end

  # Returns the action list, copied when the node belongs to a world.
  def actions : Array(Action)
    @world ? @actions.dup : @actions
  end

  # Returns node-local systems in a priority queue, copied when attached.
  def systems : PriorityQueue(System)
    return @systems unless @world
    snapshot = PriorityQueue(System).new
    snapshot.concat(@systems)
    snapshot
  end

  # Returns an indexable view of this node's direct children.
  def children : Indexable(Entity)
    self
  end

  # Adds *entity* as a direct child, adopting a builder subtree when attached.
  def <<(entity : Entity)
    if owner = @world
      owner.adopt(entity, self)
    else
      raise World::Error.new("A World entity requires a parent in the same World") if entity.world
      @children << entity
    end
  end

  # Removes *entity* from this node's children without destroying it.
  def delete(entity : Entity)
    if owner = @world
      owner.reparent(entity, nil) if entity.parent.same?(self)
    else
      @children.delete(entity)
    end
  end

  # Returns the direct child at *index* for `Indexable`.
  def unsafe_fetch(index : Int)
    @children[index]
  end

  # Returns the number of direct children.
  def size
    @children.size
  end

  # Updates the builder's death flag or requests destruction of an attached entity.
  #
  # An attached entity cannot be revived by setting *value* to `false`.
  def dead=(value : Bool)
    if @world
      raise World::Error.new("A World entity cannot be revived") unless value
      kill!
    else
      @dead = value
    end
  end

  # Marks a builder dead or requests destruction through its owning world.
  def kill!
    if owner = @world
      owner.destroy(self) unless dead?
    else
      @dead = true
    end
  end

  # Advances a detached tree by *delta_time* seconds, processing children first.
  #
  # Advances attached entities through `World#schedule` instead.
  def update(delta_time : Float32)
    raise World::Error.new("World entities are updated by their World") if @world
    @children.each &.update(delta_time)
    @children.reject! &.dead?
    advance_updates(delta_time)
  end

  protected def advance_updates(delta_time : Float32)
    @actions.each &.update_wrapped(delta_time)
    @actions.reject! &.done?

    @systems.each &.update(self, delta_time)
  end

  protected def has_updates? : Bool
    !@actions.empty? || !@systems.empty?
  end

  private def change_updates(&change : ->) : Nil
    owner = @world.not_nil!
    raise World::Error.new("Entity has been destroyed") if dead?
    owner.defer do
      unless dead?
        change.call
        owner.track_updates(self)
      end
    end
  end

  # :nodoc:
  protected def attach_to_world(@world : World, @handle : EntityHandle, @parent : Entity?, @id : UInt64)
    if list = @components
      @components = nil
      owner = @world.not_nil!
      list.each { |(_, component)| component.install(owner, self) }
    end
  end

  # :nodoc:
  protected def change_parent(parent : Entity?)
    @parent.try &.unlink_child(self)
    @parent = parent
    parent.try &.link_child(self)
  end

  # :nodoc:
  protected def link_child(entity : Entity)
    @children << entity
  end

  # :nodoc:
  protected def unlink_child(entity : Entity)
    @children.delete(entity)
  end

  # :nodoc:
  protected def retire_from_world
    change_parent(nil)
    @children.clear
    @actions.clear
    @systems.clear
    @dead = true
  end
end
