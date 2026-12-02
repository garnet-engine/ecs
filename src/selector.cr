module Garnet
  # Which entities to pick out of a subtree, by what they are: a `Name`,
  # component types they must have (markers such as `Enemy`) and states
  # (components such as `Stunned`), each optional. Build one from a
  # CSS-style string with `Garnet.selector("#boss.Enemy:stunned")`, or
  # directly:
  #
  # ```
  # Garnet::Selector.new(name: "boss", components: {Enemy, Stunned})
  # ```
  #
  # Use it with `Entity#select` to visit matching entities now, or with a
  # `SelectorTracker` to hear when entities start and stop matching.
  struct Selector
    # One component type an entity must have, how to test for it and how to
    # hear about it being added or removed.
    record Requirement, type : String, present : Proc(Entity, Bool),
      watch : Proc(World, Proc(Entity, Nil), Array(Schedule::Registration))

    getter name : String?
    getter requirements : Array(Requirement)

    def self.new(*, name : String? = nil, components : C = Tuple.new) : self forall C
      requirements = [] of Requirement
      {% for type in C.type_vars %}
        requirements << Requirement.new({{ type.instance }}.name,
          ->(entity : Entity) { !entity[{{ type.instance }}]?.nil? },
          ->(world : World, mark : Proc(Entity, Nil)) do
            [world.on_add({{ type.instance }}) { |entity, _| mark.call(entity) },
             world.on_remove({{ type.instance }}) { |entity, _| mark.call(entity) }]
          end)
      {% end %}
      new(name, requirements)
    end

    def initialize(@name : String?, @requirements : Array(Requirement))
      raise ArgumentError.new("A selector needs a name or a component") if @name.nil? && @requirements.empty?
    end

    # Names count most, then each component, as ids and classes do in CSS.
    def specificity : Int32
      (@name ? 100 : 0) + @requirements.size * 10
    end

    def matches?(entity : Entity) : Bool
      return false if entity.dead?
      if name = @name
        return false unless entity[Name]?.try(&.value) == name
      end
      @requirements.all?(&.present.call(entity))
    end

    def to_s(io : IO) : Nil
      @name.try { |value| io << '#' << value }
      @requirements.each { |requirement| io << '.' << requirement.type.split("::").last }
    end
  end

  # A `Selector` from a CSS-style string, built at compile time:
  #
  # * `#name` matches the entity's `Name`;
  # * `.Type` requires component `Type`, resolved where the macro is used
  #   (so a typo is a compile error; write `.Game::Enemy` for another
  #   namespace);
  # * `:state` is shorthand for a CamelCased component: `:stunned` is
  #   `.Stunned`. Pass *states* to look states up in a namespace instead,
  #   as `UI.selector` does for `:hovered` and the other UI states.
  #
  # ```
  # Garnet.selector("#boss.Enemy:stunned")
  # ```
  macro selector(text, states = nil)
    {% parts = text.gsub(/(?<!:)([#.]|:(?!:))/, " \\1").split(" ").reject(&.empty?) %}
    {% name = nil %}
    {% components = [] of String %}
    {% for part in parts %}
      {% if part.starts_with?("#") %}
        {% name = part[1..-1] %}
      {% elsif part.starts_with?(".") %}
        {% components << part[1..-1] %}
      {% elsif part.starts_with?(":") %}
        {% state = part[1..-1].camelcase %}
        {% components << (states ? "#{states}::#{state.id}" : state) %}
      {% else %}
        {% raise "Expected #name, .Component or :state in selector #{text}, got #{part}" %}
      {% end %}
    {% end %}
    ::Garnet::Selector.new(name: {{ name }},
      components: {% if components.empty? %}Tuple.new{% else %}{ {{ components.join(", ").id }}, }{% end %})
  end

  class Entity
    # Yields this entity and each descendant that *selector* matches,
    # parents before children. Like `World#query`, it reads state now.
    def select(selector : Selector, & : Entity ->) : Nil
      pending = [self]
      until pending.empty?
        entity = pending.pop
        next if entity.dead?
        yield entity if selector.matches?(entity)
        entity.children.reverse_each { |child| pending << child }
      end
    end
  end

  class World
    # Yields *root* and each of its descendants that *selector* matches.
    def select(root : Entity, selector : Selector, & : Entity ->) : Nil
      check_member(root)
      root.select(selector) { |entity| yield entity }
    end
  end
end
