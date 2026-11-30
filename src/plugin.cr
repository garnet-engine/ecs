module Garnet
  # A reusable unit of world setup: resources, systems, observers and states.
  #
  # ```
  # class Scoring
  #   include Garnet::Plugin
  #
  #   def build(world : Garnet::World) : Nil
  #     world.add_resource(Score.new)
  #     world.schedule.add(:update, name: "scoring") do |w, _|
  #       w.events(Goal) { w.resource(Score).points += 1 }
  #     end
  #   end
  # end
  #
  # world.add_plugin(Scoring.new)
  # ```
  #
  # Registrations created inside `#build` belong to the plugin and close when
  # it is removed or the world closes. Declare dependencies with
  # `World#require_plugin`.
  module Plugin
    # Installs the plugin's resources, systems and observers into *world*.
    abstract def build(world : World) : Nil

    # Releases resources the plugin owns. Its registrations are already closed.
    def close(world : World) : Nil
    end
  end

  # An ordered, customizable bundle of `Plugin`s (e.g. `Garnet::DefaultPlugins`).
  #
  # Callers can install a group as-is for zero-config defaults, or selectively
  # configure, disable, or swap individual plugins without opting out of the
  # rest of the bundle:
  #
  # ```
  # world.add_plugins(
  #   MyDefaults.new
  #     .set(Physics.new(gravity: -12.0))
  #     .disable(AmbientAI)
  #     .replace(DefaultController, CustomController.new)
  # )
  # ```
  class PluginGroup
    private class Entry
      property key : String
      property plugin : Plugin
      property? enabled : Bool
      property installer : Proc(World, Nil)

      def initialize(@key, @plugin, @installer, @enabled = true)
      end
    end

    @entries = [] of Entry

    # Appends *plugin* to the group. Raises `Error` if a plugin of the same
    # type is already in the group; use `#set` to replace its configuration.
    def add(plugin : P) : self forall P
      key = P.name
      if @entries.any? { |entry| entry.key == key }
        raise Error.new("#{P} is already in this PluginGroup; use #set to replace it")
      end
      @entries << make_entry(plugin)
      self
    end

    # Replaces an existing entry of type `P` in place (and enables it), or
    # appends *plugin* if not already present.
    def set(plugin : P) : self forall P
      key = P.name
      if index = @entries.index { |entry| entry.key == key }
        @entries[index] = make_entry(plugin)
      else
        @entries << make_entry(plugin)
      end
      self
    end

    # Replaces the entry of *target* type in place with *plugin*. Raises
    # `Error` if *target* is not present in the group.
    def replace(target : Old.class, plugin : New) : self forall Old, New
      target_key = Old.name
      index = @entries.index { |entry| entry.key == target_key }
      raise Error.new("#{Old} is not in this PluginGroup") unless index
      new_key = New.name
      if new_key != target_key && @entries.any? { |entry| entry.key == new_key }
        raise Error.new("#{New} is already in this PluginGroup")
      end
      @entries[index] = make_entry(plugin)
      self
    end

    # Inserts *plugin* immediately before *target*.
    def add_before(target : Target.class, plugin : P) : self forall Target, P
      key = P.name
      raise Error.new("#{P} is already in this PluginGroup") if @entries.any? { |entry| entry.key == key }
      index = @entries.index { |entry| entry.key == Target.name }
      raise Error.new("#{Target} is not in this PluginGroup") unless index
      @entries.insert(index, make_entry(plugin))
      self
    end

    # Inserts *plugin* immediately after *target*.
    def add_after(target : Target.class, plugin : P) : self forall Target, P
      key = P.name
      raise Error.new("#{P} is already in this PluginGroup") if @entries.any? { |entry| entry.key == key }
      index = @entries.index { |entry| entry.key == Target.name }
      raise Error.new("#{Target} is not in this PluginGroup") unless index
      @entries.insert(index + 1, make_entry(plugin))
      self
    end

    # Marks *type* disabled so it is skipped when installed into a `World`.
    def disable(type : P.class) : self forall P
      if entry = @entries.find { |e| e.key == P.name }
        entry.enabled = false
      end
      self
    end

    # Alias for `#disable`.
    def without(type : P.class) : self forall P
      disable(type)
    end

    # Re-enables a previously disabled plugin *type*.
    def enable(type : P.class) : self forall P
      if entry = @entries.find { |e| e.key == P.name }
        entry.enabled = true
      end
      self
    end

    # Returns true if *type* is present in this group and enabled.
    def enabled?(type : P.class) : Bool forall P
      @entries.any? { |entry| entry.key == P.name && entry.enabled? }
    end

    # Returns the enabled plugins in installation order.
    def plugins : Array(Plugin)
      @entries.compact_map { |entry| entry.plugin if entry.enabled? }
    end

    # Installs every enabled plugin in order into *world*.
    def finish(world : World) : Nil
      @entries.each do |entry|
        next unless entry.enabled?
        entry.installer.call(world)
      end
    end

    private def make_entry(plugin : P) : Entry forall P
      Entry.new(P.name, plugin, ->(world : World) { world.add_plugin(plugin); nil })
    end
  end

  # Owns the frame loop that `World#run` hands control to.
  #
  # Host plugins install a driver that polls the platform, advances the world
  # with `World#frame` and presents the result until `World#exiting?`. After
  # each frame a driver calls `World#frame_boundary`, where deferred native
  # releases run and an installed `GCPolicy` may collect.
  module Driver
    abstract def run(world : World) : Nil
  end

  # Advances a world with a fixed delta and no platform, for tests, servers
  # and offline tools.
  class HeadlessDriver
    include Driver

    getter frames_run = 0

    # Runs *frames* frames (or until `World#exit`) of *seconds* each.
    #
    # Without *seconds*, each frame lasts exactly one fixed step
    # (`Schedule#fixed_seconds`), so every frame runs one fixed tick.
    def initialize(@frames : Int32? = nil, @seconds : Float32? = nil)
    end

    def run(world : World) : Nil
      seconds = @seconds || world.schedule.fixed_seconds
      until world.exiting? || ((limit = @frames) && @frames_run >= limit)
        world.frame(seconds)
        world.frame_boundary
        @frames_run += 1
      end
    end
  end
end
