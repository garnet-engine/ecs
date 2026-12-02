module Garnet
  # Keeps track of which entities of a subtree match which of its rules (a
  # `Selector` each, with a value of your choosing) and reports when they
  # start and stop matching, the way a stylesheet tracks which rules apply
  # to which elements.
  #
  # ```
  # tracker = Garnet::SelectorTracker(String).new(world, arena, [
  #   {Garnet.selector(".Enemy:stunned"), "stars"},
  #   {Garnet.selector("#boss.Enemy"), "boss music"},
  # ])
  # # in a system, each tick:
  # tracker.update do |change|
  #   change.entered? ? start(change.rule.value, change.entity) : stop(change.rule.value, change.entity)
  # end
  # tracker.matches(entity) # its rules, least specific first
  # ```
  #
  # The work happens in `#update`. Between updates the tracker only notes
  # which entities may have changed: it registers `World#on_add` and
  # `World#on_remove` hooks for the component types its selectors use
  # (and `Name` if any selector has a name) and a `World#on_reparent`
  # hook, so it costs nothing for other components or for changes to
  # component values. Each update re-checks just those entities, and the
  # whole subtree of any that moved; the first checks the whole subtree.
  # A `Name` is matched by value when the entity is checked: set names once,
  # or re-add the `Name` to change one.
  #
  # Close the tracker to remove its hooks.
  class SelectorTracker(R)
    # One rule: its selector, its value and its position among the rules.
    record Rule(R), selector : Selector, value : R, order : Int32 do
      # Where it ranks: more specific, then later, rules come after.
      def precedence : Tuple(Int32, Int32)
        {selector.specificity, order}
      end
    end

    # An entity starting (`entered?`) or stopping matching a rule.
    record Change(R), entity : Entity, rule : Rule(R), entered : Bool do
      def entered? : Bool
        entered
      end

      def exited? : Bool
        !entered
      end
    end

    getter root : Entity
    getter rules : Array(Rule(R))
    getter? closed = false
    @matched = {} of Entity => Array(Rule(R))
    @dirty = Set(Entity).new
    @moved = Set(Entity).new
    @registrations = [] of Schedule::Registration
    @started = false

    def initialize(@world : World, @root : Entity, rules : Enumerable(Tuple(Selector, R)))
      @rules = rules.each_with_index.map { |(selector, value), index| Rule(R).new(selector, value, index) }.to_a
      mark = ->(entity : Entity) { @dirty << entity; nil }
      watched = Set(String).new
      @rules.each do |rule|
        rule.selector.requirements.each do |requirement|
          @registrations.concat(requirement.watch.call(@world, mark)) if watched.add?(requirement.type)
        end
      end
      if @rules.any?(&.selector.name) && watched.add?(Name.name)
        @registrations << @world.on_add(Name) { |entity, _| mark.call(entity) }
        @registrations << @world.on_remove(Name) { |entity, _| mark.call(entity) }
      end
      @registrations << @world.on_reparent { |entity| @moved << entity }
    end

    # The rules *entity* matched at the last update, least specific first.
    def matches(entity : Entity) : Array(Rule(R))
      @matched[entity]? || [] of Rule(R)
    end

    # Each entity that matched some rule at the last update.
    def each_matched(& : Entity, Array(Rule(R)) ->) : Nil
      @matched.each { |entity, rules| yield entity, rules }
    end

    # Re-checks the entities that may have changed since the last update
    # and yields each rule they started or stopped matching (exits first).
    # Returns the entities whose matches changed.
    def update(& : Change(R) ->) : Array(Entity)
      raise Error.new("This selector tracker is closed") if @closed
      candidates = if @started
                     moved = @moved.to_a
                     @moved.clear
                     pending = @dirty.to_a
                     @dirty.clear
                     moved.each { |entity| each_in(entity) { |member| pending << member } }
                     pending.uniq!
                   else
                     @started = true
                     @dirty.clear
                     @moved.clear
                     everything = [] of Entity
                     each_in(@root) { |member| everything << member }
                     everything
                   end
      changed = [] of Entity
      candidates.each do |entity|
        before = @matched[entity]? || [] of Rule(R)
        now = in_scope?(entity) ? @rules.select(&.selector.matches?(entity)).sort_by!(&.precedence) : [] of Rule(R)
        next if now == before
        changed << entity
        (before - now).each { |rule| yield Change(R).new(entity, rule, false) }
        (now - before).each { |rule| yield Change(R).new(entity, rule, true) }
        if now.empty?
          @matched.delete(entity)
        else
          @matched[entity] = now
        end
      end
      changed
    end

    # :ditto:
    def update : Array(Entity)
      update { }
    end

    # Removes the hooks. Repeated calls have no effect.
    def close : Nil
      return if @closed
      @closed = true
      @registrations.each(&.close)
      @registrations.clear
      @matched.clear
    end

    private def in_scope?(entity : Entity) : Bool
      return false if entity.dead? || !entity.world.same?(@world)
      node = entity
      while node
        return true if node.same?(@root)
        node = node.parent
      end
      false
    end

    private def each_in(entity : Entity, & : Entity ->) : Nil
      pending = [entity]
      until pending.empty?
        current = pending.pop
        yield current
        current.children.each { |child| pending << child } unless current.dead?
      end
    end
  end
end
