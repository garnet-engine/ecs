module Garnet
  # A handle on one component of one entity for code that reads state when
  # it needs it (pull) rather than being told about changes. Tools, UI
  # controls and editors use it to show a component, write it back and tell
  # cheaply whether it changed since they last looked, by its revision.
  #
  # Every write to a component through the World (`Entity#<<`, `World#set`,
  # `Mut` fields and in-place calls, inside `World#par_query` too) stamps it
  # with a new World revision, so `#revision` changes exactly when the
  # component may have.
  #
  # ```
  # health = player.component_ref(Health)
  # seen = health.revision
  # world.schedule.advance(delta)
  # if health.changed_since?(seen)
  #   seen = health.revision
  #   label.text = "HP #{health.get?.try(&.points)}"
  # end
  # health.set(Health.new(10)) # write back
  # ```
  struct ComponentRef(T)
    getter entity : Entity

    def initialize(@entity : Entity)
    end

    # The revision of the component's last write, or nil while the entity
    # has none, is outside a World, or is gone.
    def revision : UInt64?
      return if @entity.dead?
      @entity.world.try(&.revision?(@entity, T))
    end

    # Whether the component was written, added or removed since *revision*
    # (a value `#revision` returned earlier).
    def changed_since?(revision : UInt64?) : Bool
      self.revision != revision
    end

    # The component, or nil while the entity has none or is gone.
    def get? : T?
      @entity.dead? ? nil : @entity[T]?
    end

    # The component; raises `KeyError` when absent.
    def get : T
      @entity[T]
    end

    # Writes *value* to the entity (see `World#set`).
    def set(value : T) : Nil
      @entity << value
    end

    # Whether the entity has the component.
    def present? : Bool
      !get?.nil?
    end
  end

  class Entity
    # A `ComponentRef` to this entity's *type* component.
    def component_ref(type : T.class) : ComponentRef(T) forall T
      ComponentRef(T).new(self)
    end
  end
end
