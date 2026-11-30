module Garnet
  # Finds entities by a key computed from one of their components, such as a
  # grid cell, a team or a name. Create one with `World#index`.
  #
  # ```
  # pickups = world.index(Pickup) { |pickup| pickup.cell }
  # if supply = pickups.first?({x, y})
  #   collect(supply)
  # end
  # ```
  #
  # The index follows insertions, removals, destruction and value changes
  # (including writes through `Mut`). It catches up lazily on lookup by
  # scanning the store's change revisions, which costs about a nanosecond per
  # component of the indexed type when anything in the world changed, plus
  # the key block for each changed component.
  class Index(T, K)
    @by_key = {} of K => Array(Entity)
    @key_of = {} of Entity => K
    @seen = 0_u64
    @registrations = [] of Schedule::Registration

    # :nodoc:
    def initialize(@world : World, @key : Proc(T, K))
      @registrations << @world.on_remove(T) { |entity, _| forget(entity) }
    end

    # Returns the entities whose key is *key*, in insertion order.
    def [](key : K) : Array(Entity)
      refresh
      @by_key[key]?.try(&.dup) || [] of Entity
    end

    # Yields the entities whose key is *key* without allocating.
    def each(key : K, & : Entity ->) : Nil
      refresh
      @by_key[key]?.try &.each { |entity| yield entity }
    end

    # Returns one entity whose key is *key*, or `nil`.
    def first?(key : K) : Entity?
      refresh
      @by_key[key]?.try(&.first?)
    end

    # Returns how many entities have *key*.
    def count(key : K) : Int32
      refresh
      @by_key[key]?.try(&.size) || 0
    end

    # Reports whether any entity has *key*.
    def includes?(key : K) : Bool
      count(key) > 0
    end

    # Returns the current key of *entity*, or `nil` if it isn't indexed.
    def key?(entity : Entity) : K?
      refresh
      @key_of[entity]?
    end

    # Returns every key with at least one entity.
    def keys : Array(K)
      refresh
      @by_key.keys
    end

    # Stops following the world.
    def close : Nil
      @registrations.each(&.close)
      @registrations.clear
      @by_key.clear
      @key_of.clear
    end

    private def refresh : Nil
      revision = @world.revision
      return if revision == @seen
      if store = @world.store?(T)
        slots = store.slots
        offset = 0
        size = store.size
        while offset < size
          if store.revision_at(offset) > @seen
            if entity = @world.entity_at?(slots.unsafe_fetch(offset))
              place(entity, @key.call(store.value_at(offset)))
            end
          end
          offset += 1
        end
      end
      @seen = revision
    end

    private def place(entity : Entity, key : K) : Nil
      if @key_of.has_key?(entity)
        previous = @key_of[entity]
        return if previous == key
        remove_from(previous, entity)
      end
      @key_of[entity] = key
      (@by_key[key] ||= [] of Entity) << entity
    end

    private def forget(entity : Entity) : Nil
      if @key_of.has_key?(entity)
        remove_from(@key_of.delete(entity).not_nil!, entity)
      end
    end

    private def remove_from(key : K, entity : Entity) : Nil
      if list = @by_key[key]?
        list.delete(entity)
        @by_key.delete(key) if list.empty?
      end
    end
  end

  class World
    # Returns an `Index` of entities holding *type*, keyed by the block's result.
    #
    # Indexes created while a plugin builds are closed with that plugin.
    def index(type : T.class, &key : T -> K) : Index(T, K) forall T, K
      Index(T, K).new(self, key)
    end
  end
end
