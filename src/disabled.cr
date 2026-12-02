module Garnet
  # Turns an entity and its whole subtree off. Queries skip disabled
  # entities (pass `include_disabled: true` to see them), node-local updates
  # don't run on them, and the scene doesn't draw them. Removing it turns the
  # subtree back on, except parts still under another `Disabled` ancestor.
  #
  # ```
  # door.disable           # or door << Garnet::Disabled.new
  # world.enabled?(handle) # => false for the door and everything under it
  # door.enable
  # ```
  struct Disabled < Component
  end

  # On every entity that is off because it or an ancestor has `Disabled`.
  # The World keeps it current as `Disabled` comes and goes and entities
  # move; don't add it yourself. Observe it with `World#on_add` and
  # `World#on_remove` to react to entities turning off and on.
  struct DisabledInHierarchy < Component
  end

  class Entity
    # Turns this entity and its subtree off (see `Disabled`).
    def disable : Nil
      self << Disabled.new
    end

    # Removes this entity's `Disabled`.
    def enable : Nil
      delete(Disabled)
    end

    # Whether this entity is on: neither it nor any ancestor is disabled.
    # Outside a World, where builders don't link children to parents yet,
    # only the entity's own `Disabled` counts.
    def enabled? : Bool
      if owner = @world
        owner.enabled?(self)
      else
        self[Disabled]?.nil?
      end
    end
  end

  class World
    # Whether *entity* is on: neither it nor any ancestor has `Disabled`.
    def enabled?(entity : Entity) : Bool
      check_member(entity)
      get?(entity, DisabledInHierarchy).nil?
    end

    # Hooks that keep `DisabledInHierarchy` current. They do nothing until
    # something is disabled.
    private def track_disabled : Nil
      on_add(Disabled) { |entity, _| refresh_disabled(entity) }
      on_remove(Disabled) { |entity, _| refresh_disabled(entity) }
      on_reparent { |entity| refresh_disabled(entity) if count(Disabled) > 0 || count(DisabledInHierarchy) > 0 }
    end

    # Recomputes `DisabledInHierarchy` for *root* and its descendants.
    private def refresh_disabled(root : Entity) : Nil
      return if root.dead? || !root.world.same?(self)
      inherited = root.parent.try { |parent| !get?(parent, DisabledInHierarchy).nil? } || false
      pending = [{root, inherited}]
      until pending.empty?
        node, above = pending.pop
        next if node.dead?
        off = above || !get?(node, Disabled).nil?
        marked = !get?(node, DisabledInHierarchy).nil?
        if off && !marked
          set(node, DisabledInHierarchy.new)
        elsif !off && marked
          remove(node, DisabledInHierarchy)
        end
        node.children.each { |child| pending << {child, off} }
      end
    end
  end
end
