module Garnet
  class World
    # :nodoc:
    # Indexed storage for one typed entity relationship (`subject -> target`).
    # Keeps both forward and reverse lookup sets so queries in either direction
    # are O(degree) and entity destruction cleans up all incident edges.
    class RelationStore
      @forward = Hash(Int32, Set(EntityHandle)).new
      @reverse = Hash(Int32, Set(EntityHandle)).new

      def relate(subject : Entity, target : Entity) : Bool
        subject_slot = subject.handle.slot
        target_slot = target.handle.slot
        targets = (@forward[subject_slot] ||= Set(EntityHandle).new)
        return false unless targets.add?(target.handle)
        subjects = (@reverse[target_slot] ||= Set(EntityHandle).new)
        subjects.add(subject.handle)
        true
      end

      def unrelate(subject : Entity, target : Entity) : Bool
        subject_slot = subject.handle.slot
        target_slot = target.handle.slot
        targets = @forward[subject_slot]?
        return false unless targets && targets.delete(target.handle)
        @forward.delete(subject_slot) if targets.empty?
        if subjects = @reverse[target_slot]?
          subjects.delete(subject.handle)
          @reverse.delete(target_slot) if subjects.empty?
        end
        true
      end

      def related?(subject : Entity, target : Entity) : Bool
        if targets = @forward[subject.handle.slot]?
          targets.includes?(target.handle)
        else
          false
        end
      end

      def targets_of(subject_slot : Int32, world : World) : Array(Entity)
        result = [] of Entity
        if targets = @forward[subject_slot]?
          targets.each do |handle|
            if entity = world.resolve?(handle)
              result << entity
            end
          end
        end
        result
      end

      def subjects_of(target_slot : Int32, world : World) : Array(Entity)
        result = [] of Entity
        if subjects = @reverse[target_slot]?
          subjects.each do |handle|
            if entity = world.resolve?(handle)
              result << entity
            end
          end
        end
        result
      end

      def each_pair(world : World, & : Entity, Entity ->) : Nil
        @forward.each do |subject_slot, targets|
          subject = world.entity_at?(subject_slot)
          next if subject.nil? || subject.dead?
          targets.each do |handle|
            if target = world.resolve?(handle)
              yield subject, target
            end
          end
        end
      end

      def remove_entity(slot : Int32, handle : EntityHandle) : Nil
        if targets = @forward.delete(slot)
          targets.each do |target_handle|
            if subjects = @reverse[target_handle.slot]?
              subjects.delete(handle)
              @reverse.delete(target_handle.slot) if subjects.empty?
            end
          end
        end
        if subjects = @reverse.delete(slot)
          subjects.each do |subject_handle|
            if targets = @forward[subject_handle.slot]?
              targets.delete(handle)
              @forward.delete(subject_handle.slot) if targets.empty?
            end
          end
        end
      end
    end

    # Adds a typed relationship `(subject, relation, target)` between two live
    # entities in this world (for example `world.relate(sword, EquippedBy, hero)`).
    # Relationships are automatically cleaned up when either entity is destroyed.
    def relate(subject : Entity, relation : R.class, target : Entity) : Nil forall R
      check_serial("World#relate", "Use world.commands.relate(...) inside parallel queries or batches.")
      check_member(subject)
      check_member(target)
      defer do
        unless subject.dead? || target.dead?
          if relation_store!(R).relate(subject, target)
            @structure_revision = next_revision
          end
        end
      end
    end

    # Removes the typed relationship `(subject, relation, target)`, if present.
    def unrelate(subject : Entity, relation : R.class, target : Entity) : Nil forall R
      check_serial("World#unrelate", "Use world.commands.unrelate(...) inside parallel queries or batches.")
      check_member(subject)
      check_member(target)
      defer do
        if (store = relation_store?(R)) && store.unrelate(subject, target)
          @structure_revision = next_revision
        end
      end
    end

    # Reports whether `(subject, relation, target)` exists between live entities.
    def related?(subject : Entity, relation : R.class, target : Entity) : Bool forall R
      return false if subject.dead? || target.dead?
      check_member(subject)
      check_member(target)
      if store = relation_store?(R)
        store.related?(subject, target)
      else
        false
      end
    end

    # Returns all live target entities related from *subject* via *relation*.
    def relations(subject : Entity, relation : R.class) : Array(Entity) forall R
      return [] of Entity if subject.dead?
      check_member(subject)
      if store = relation_store?(R)
        store.targets_of(subject.handle.slot, self)
      else
        [] of Entity
      end
    end

    # Returns all live subject entities related to *target* via *relation*.
    def related_to(relation : R.class, target : Entity) : Array(Entity) forall R
      return [] of Entity if target.dead?
      check_member(target)
      if store = relation_store?(R)
        store.subjects_of(target.handle.slot, self)
      else
        [] of Entity
      end
    end

    # Yields every live `(subject, target)` pair registered for *relation*.
    def each_relation(relation : R.class, & : Entity, Entity ->) : Nil forall R
      if store = relation_store?(R)
        store.each_pair(self) { |subject, target| yield subject, target }
      end
    end

    private def relation_store?(type : R.class) : RelationStore? forall R
      @relations[ComponentId(R).id]?
    end

    private def relation_store!(type : R.class) : RelationStore forall R
      id = ComponentId(R).id
      while @relations.size <= id
        @relations << nil
      end
      @relations[id] ||= RelationStore.new
    end
  end
end
