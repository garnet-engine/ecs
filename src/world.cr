require "garnet-jobs"
require "garnet-reflect"

module Garnet
  # Identifies a live entity within one world and one generation of its storage slot.
  #
  # Resolve it through `World#resolve?` before use. Once the entity is destroyed,
  # the handle stays invalid even if the world assigns its slot to another entity.
  record EntityHandle, world_id : UInt64, slot : Int32, generation : UInt64 do
    # Returns the live entity in *world*, or `nil` once it has been destroyed.
    #
    # Store handles (not `Entity` references) in components that point at
    # other entities, and resolve them when used.
    def resolve?(world : World) : Entity?
      world.resolve?(self)
    end

    # Reports whether the entity is still alive in *world*.
    def alive?(world : World) : Bool
      !world.resolve?(self).nil?
    end
  end

  # :nodoc:
  # Maps Crystal's sparse per-type ids to dense indices, so per-world component,
  # resource and event tables stay small arrays indexed in O(1).
  #
  # Several worlds may run on different threads (for example simulated
  # network peers stepped on `Jobs` workers), so the table is safe to use
  # from any thread: readers load a published, never-mutated array, and a
  # new type copies the table under a lock and publishes the copy.
  module ComponentTypes
    @@dense = Atomic(Array(Int32)).new([] of Int32)
    @@next = 0
    @@lock = Thread::Mutex.new

    @[AlwaysInline]
    def self.dense(type_id : Int32) : Int32
      table = @@dense.get(:acquire)
      if type_id < table.size
        id = table.unsafe_fetch(type_id)
        return id if id >= 0
      end
      assign(type_id)
    end

    private def self.assign(type_id : Int32) : Int32
      @@lock.synchronize do
        table = @@dense.get(:acquire)
        if type_id < table.size
          id = table.unsafe_fetch(type_id)
          return id if id >= 0
        end
        grown = Array(Int32).new(::Math.max(type_id + 1, table.size)) do |index|
          index < table.size ? table.unsafe_fetch(index) : -1
        end
        id = @@next
        @@next += 1
        grown[type_id] = id
        @@dense.set(grown, :release)
        id
      end
    end
  end

  # :nodoc:
  struct ComponentId(T)
    @[AlwaysInline]
    def self.id : Int32
      ComponentTypes.dense(T.crystal_type_id)
    end
  end

  # Owns entity lifetimes, hierarchy, typed component storage, resources,
  # events and plugins on the simulation owner thread.
  #
  # ```
  # world = Garnet::World.new
  # world.add_plugin(MyGame.new)
  # world.run # requires a host plugin that installs a `Driver`
  # ```
  #
  # Queries defer structural changes (creating, destroying, reparenting, adding
  # or removing component types) to the outer `#boundary`. Replacing an existing
  # component value, or writing through `Mut(T)`, is visible immediately.
  #
  # A World is not thread-safe: use it from one thread. `#par_query` is the
  # one sanctioned way to spread work over threads, under rules it enforces.
  class World
    # Reports an invalid entity, ownership transition, or mutation boundary.
    class Error < Garnet::Error
    end

    # :nodoc:
    # Methods are concrete so programs that never store a component still compile.
    abstract class Store
      def name : String
        raise NotImplementedError.new("Store#name")
      end

      def remove(slot : Int32, entity : Entity, world : World) : Nil
      end

      def has?(slot : Int32) : Bool
        false
      end

      def component_at?(slot : Int32) : Component?
        nil
      end

      def size : Int32
        0
      end

      def added(entity : Entity, world : World) : Nil
      end

      def prune_removed(through : UInt64) : Nil
      end

      def crystal_type_id : Int32
        -1
      end

      def reflect_type_info? : Garnet::Reflect::TypeInfo?
        nil
      end

      def reflect_read_scalar(slot : Int32, field_index : Int32, lane : Int32 = -1) : Garnet::Reflect::ScalarValue
        nil
      end

      def reflect_write_scalar(slot : Int32, field_index : Int32, value : Float64, revision : UInt64, lane : Int32 = -1) : Bool
        false
      end

      def reflect_write_json(slot : Int32, builder : JSON::Builder, *, include_nil : Bool = false, saved_only : Bool = false) : Bool
        false
      end

      def reflect_apply_json(slot : Int32, parser : JSON::PullParser, revision : UInt64) : Bool
        false
      end

      def reflect_write_binary(slot : Int32, writer : Garnet::Reflect::BinaryWriter, *, replicated_only : Bool = false, saved_only : Bool = false) : Bool
        false
      end

      def reflect_apply_binary(slot : Int32, reader : Garnet::Reflect::BinaryReader, revision : UInt64) : Bool
        false
      end
    end

    # :nodoc:
    # Sparse-set storage: dense value and revision arrays plus a slot index.
    class ComponentStore(T) < Store
      @indices = [] of Int32
      getter slots = [] of Int32
      @values = [] of T
      @revisions = [] of UInt64
      @added_revisions = [] of UInt64
      @added = [] of {Schedule::Registration, Proc(Entity, T, Nil)}
      @changed = [] of {Schedule::Registration, Proc(Entity, T, Nil)}
      @removed = [] of {Schedule::Registration, Proc(Entity, T, Nil)}
      @removed_entries = [] of {UInt64, EntityHandle}

      def name : String
        T.name
      end

      def crystal_type_id : Int32
        T.crystal_type_id
      end

      def reflect_type_info? : Garnet::Reflect::TypeInfo?
        {% if T < Garnet::Reflect::Object %}
          T.reflect_type_info
        {% else %}
          nil
        {% end %}
      end

      def reflect_read_scalar(slot : Int32, field_index : Int32, lane : Int32 = -1) : Garnet::Reflect::ScalarValue
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return if offset < 0
          @values.unsafe_fetch(offset).reflect_read_scalar(field_index, lane)
        {% else %}
          nil
        {% end %}
      end

      def reflect_write_scalar(slot : Int32, field_index : Int32, value : Float64, revision : UInt64, lane : Int32 = -1) : Bool
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return false if offset < 0
          if T.reflect_write_scalar_ptr(pointer_at(offset), field_index, value, lane)
            touch(offset, revision)
            true
          else
            false
          end
        {% else %}
          false
        {% end %}
      end

      def reflect_write_json(slot : Int32, builder : JSON::Builder, *, include_nil : Bool = false, saved_only : Bool = false) : Bool
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return false if offset < 0
          @values.unsafe_fetch(offset).reflect_write_json(builder, include_nil: include_nil, saved_only: saved_only)
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_apply_json(slot : Int32, parser : JSON::PullParser, revision : UInt64) : Bool
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return false if offset < 0
          current = @values.unsafe_fetch(offset)
          {% if T.struct? %}
            @values[offset] = T.reflect_read_json(parser, current)
          {% else %}
            current.reflect_merge_json(parser)
          {% end %}
          touch(offset, revision)
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_write_binary(slot : Int32, writer : Garnet::Reflect::BinaryWriter, *, replicated_only : Bool = false, saved_only : Bool = false) : Bool
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return false if offset < 0
          @values.unsafe_fetch(offset).reflect_write_binary(writer, replicated_only: replicated_only, saved_only: saved_only)
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_apply_binary(slot : Int32, reader : Garnet::Reflect::BinaryReader, revision : UInt64) : Bool
        {% if T < Garnet::Reflect::Object %}
          offset = index(slot)
          return false if offset < 0
          current = @values.unsafe_fetch(offset)
          {% if T.struct? %}
            @values[offset] = T.reflect_read_binary(reader, current)
          {% else %}
            current.reflect_merge_binary(reader)
          {% end %}
          touch(offset, revision)
          true
        {% else %}
          false
        {% end %}
      end

      def size : Int32
        @slots.size
      end

      @[AlwaysInline]
      def index(slot : Int32) : Int32
        slot < @indices.size ? @indices.unsafe_fetch(slot) : -1
      end

      def has?(slot : Int32) : Bool
        index(slot) >= 0
      end

      def get?(slot : Int32) : T?
        offset = index(slot)
        @values.unsafe_fetch(offset) if offset >= 0
      end

      def component_at?(slot : Int32) : Component?
        {% if T < Component %}
          get?(slot)
        {% else %}
          nil
        {% end %}
      end

      @[AlwaysInline]
      def value_at(offset : Int32) : T
        @values.unsafe_fetch(offset)
      end

      @[AlwaysInline]
      def revision_at(offset : Int32) : UInt64
        @revisions.unsafe_fetch(offset)
      end

      @[AlwaysInline]
      def added_revision_at(offset : Int32) : UInt64
        @added_revisions.unsafe_fetch(offset)
      end

      @[AlwaysInline]
      def has_change_hooks? : Bool
        !@changed.empty?
      end

      @[AlwaysInline]
      def replace_at(offset : Int32, value : T, revision : UInt64) : Nil
        @values[offset] = value
        @revisions[offset] = revision
      end

      # Pointer to the stored value, valid until the next structural change.
      @[AlwaysInline]
      def pointer_at(offset : Int32) : Pointer(T)
        @values.to_unsafe + offset
      end

      @[AlwaysInline]
      def touch(offset : Int32, revision : UInt64) : Nil
        @revisions.to_unsafe[offset] = revision
      end

      # Keep insertion order on removal (O(n)) instead of swap-removing (O(1)).
      property? ordered = false

      def revision?(slot : Int32) : UInt64?
        offset = index(slot)
        @revisions.unsafe_fetch(offset) if offset >= 0
      end

      # Returns `true` when *slot* had no value of this type before.
      def set(slot : Int32, value : T, revision : UInt64) : Bool
        offset = index(slot)
        if offset < 0
          offset = @values.size
          while @indices.size <= slot
            @indices << -1
          end
          @indices[slot] = offset
          @slots << slot
          @values << value
          @revisions << revision
          @added_revisions << revision
          true
        else
          @values[offset] = value
          @revisions[offset] = revision
          false
        end
      end

      def remove(slot : Int32, entity : Entity, world : World) : Nil
        offset = index(slot)
        return if offset < 0
        value = @values.unsafe_fetch(offset)
        @removed_entries << {world.revision, entity.handle}
        last = @slots.size - 1
        if @ordered && offset != last
          @slots.delete_at(offset)
          @values.delete_at(offset)
          @revisions.delete_at(offset)
          @added_revisions.delete_at(offset)
          (offset...@slots.size).each { |moved| @indices[@slots.unsafe_fetch(moved)] = moved }
          @indices[slot] = -1
          notify(@removed, entity, value, world)
          return
        end
        if offset != last
          moved = @slots[last]
          @indices[moved] = offset
          @slots[offset] = moved
          @values[offset] = @values[last]
          @revisions[offset] = @revisions[last]
          @added_revisions[offset] = @added_revisions[last]
        end
        @indices[slot] = -1
        @slots.pop
        @values.pop
        @revisions.pop
        @added_revisions.pop
        notify(@removed, entity, value, world)
      end

      def added(entity : Entity, world : World) : Nil
        return if @added.empty?
        if value = get?(entity.handle.slot)
          notify(@added, entity, value, world)
        end
      end

      def changed(entity : Entity, value : T, world : World) : Nil
        return if @changed.empty?
        notify(@changed, entity, value, world)
      end

      def on_add(registration, block) : Nil
        @added << {registration, block}
      end

      def on_change(registration, block) : Nil
        @changed << {registration, block}
      end

      def on_remove(registration, block) : Nil
        @removed << {registration, block}
      end

      def removed_after(baseline : UInt64?) : Array(EntityHandle)
        result = [] of EntityHandle
        @removed_entries.each do |(rev, handle)|
          result << handle if baseline.nil? || rev > baseline
        end
        result
      end

      def prune_removed(through : UInt64) : Nil
        return if @removed_entries.empty?
        @removed_entries.reject! { |(rev, _)| rev <= through }
      end

      def forget(registration : Schedule::Registration) : Nil
        @added.reject! { |entry| entry[0].same?(registration) }
        @changed.reject! { |entry| entry[0].same?(registration) }
        @removed.reject! { |entry| entry[0].same?(registration) }
      end

      private def notify(hooks, entity, value, world) : Nil
        return if hooks.empty?
        world.boundary do
          hooks.dup.each do |(registration, hook)|
            hook.call(entity, value) unless registration.closed?
          end
        end
      end
    end

    # :nodoc:
    abstract class ResourceSlot
      def name : String
        raise NotImplementedError.new("ResourceSlot#name")
      end

      def crystal_type_id : Int32
        -1
      end

      def reflect_type_info? : Garnet::Reflect::TypeInfo?
        nil
      end

      def reflect_read_scalar(field_index : Int32, lane : Int32 = -1) : Garnet::Reflect::ScalarValue
        nil
      end

      def reflect_write_scalar(field_index : Int32, value : Float64, lane : Int32 = -1) : Bool
        false
      end

      def reflect_write_json(builder : JSON::Builder, *, include_nil : Bool = false, saved_only : Bool = false) : Bool
        false
      end

      def reflect_apply_json(parser : JSON::PullParser) : Bool
        false
      end

      def reflect_write_binary(writer : Garnet::Reflect::BinaryWriter, *, replicated_only : Bool = false, saved_only : Bool = false) : Bool
        false
      end

      def reflect_apply_binary(reader : Garnet::Reflect::BinaryReader) : Bool
        false
      end
    end

    # :nodoc:
    class ResourceBox(T) < ResourceSlot
      property value : T

      def initialize(@value : T)
      end

      def name : String
        T.name
      end

      def crystal_type_id : Int32
        T.crystal_type_id
      end

      def reflect_type_info? : Garnet::Reflect::TypeInfo?
        {% if T < Garnet::Reflect::Object %}
          T.reflect_type_info
        {% else %}
          nil
        {% end %}
      end

      def reflect_read_scalar(field_index : Int32, lane : Int32 = -1) : Garnet::Reflect::ScalarValue
        {% if T < Garnet::Reflect::Object %}
          @value.reflect_read_scalar(field_index, lane)
        {% else %}
          nil
        {% end %}
      end

      def reflect_write_scalar(field_index : Int32, value : Float64, lane : Int32 = -1) : Bool
        {% if T < Garnet::Reflect::Object %}
          {% if T.struct? %}
            @value = @value.reflect_with_scalar(field_index, value, lane)
            true
          {% else %}
            @value.reflect_set_scalar(field_index, value, lane)
          {% end %}
        {% else %}
          false
        {% end %}
      end

      def reflect_write_json(builder : JSON::Builder, *, include_nil : Bool = false, saved_only : Bool = false) : Bool
        {% if T < Garnet::Reflect::Object %}
          @value.reflect_write_json(builder, include_nil: include_nil, saved_only: saved_only)
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_apply_json(parser : JSON::PullParser) : Bool
        {% if T < Garnet::Reflect::Object %}
          {% if T.struct? %}
            @value = T.reflect_read_json(parser, @value)
          {% else %}
            @value.reflect_merge_json(parser)
          {% end %}
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_write_binary(writer : Garnet::Reflect::BinaryWriter, *, replicated_only : Bool = false, saved_only : Bool = false) : Bool
        {% if T < Garnet::Reflect::Object %}
          @value.reflect_write_binary(writer, replicated_only: replicated_only, saved_only: saved_only)
          true
        {% else %}
          false
        {% end %}
      end

      def reflect_apply_binary(reader : Garnet::Reflect::BinaryReader) : Bool
        {% if T < Garnet::Reflect::Object %}
          {% if T.struct? %}
            @value = T.reflect_read_binary(reader, @value)
          {% else %}
            @value.reflect_merge_binary(reader)
          {% end %}
          true
        {% else %}
          false
        {% end %}
      end
    end

    # :nodoc:
    abstract class EventSlot
      def prune(through : UInt64) : Nil
      end
    end

    # :nodoc:
    class EventQueue(T) < EventSlot
      @entries = Deque({UInt64, T}).new
      @hooks = [] of {Schedule::Registration, Proc(T, Nil)}

      def hook(registration : Schedule::Registration, block : Proc(T, Nil)) : Nil
        @hooks << {registration, block}
      end

      def forget(registration : Schedule::Registration) : Nil
        @hooks.reject! { |entry| entry[0].same?(registration) }
      end

      def notify(event : T) : Nil
        return if @hooks.empty?
        @hooks.dup.each { |(registration, hook)| hook.call(event) unless registration.closed? }
      end

      def push(serial : UInt64, event : T) : Nil
        @entries << {serial, event}
      end

      def each_after(serial : UInt64?, &) : Nil
        @entries.each do |(stamp, event)|
          yield event if serial.nil? || stamp > serial
        end
      end

      def prune(through : UInt64) : Nil
        while (first = @entries.first?) && first[0] <= through
          @entries.shift
        end
      end

      def clear : Nil
        @entries.clear
      end

      def size : Int32
        @entries.size
      end
    end

    @@next_id = Atomic(UInt64).new(1)
    @id : UInt64 = @@next_id.add(1_u64)
    @members = [] of Entity?
    @generations = [] of UInt64
    # The last `Entity#id` assigned; ids are never reused.
    @last_entity_id = 0_u64
    @free = [] of Int32
    @stores = [] of Store?
    @resources = [] of ResourceSlot?
    @events = [] of EventSlot?
    @relations = [] of RelationStore?
    @commands = [] of Proc(Nil)
    # Lock-free multi-producer command buffer for structural writes from
    # parallel queries, parallel DAG systems, and concurrent reader fibers.
    @command_buffer = EntityCommandBuffer.new
    @lock = FiberRWLock.new(reentrant: true)
    @read_only_depth = Atomic(Int32).new(0)
    @updating = Set(Entity).new
    # Insertion-ordered; Set keeps root removal O(1) for large flat worlds.
    @roots = Set(Entity).new
    @depth = 0
    @plugins = [] of Plugin
    @plugin_registrations = {} of UInt64 => Array(Schedule::Registration)
    @installing : Array(Schedule::Registration)? = nil
    @state_machines = [] of StateMachine
    @frame_start = 0_u64
    @previous_frame_start = 0_u64
    @closed = false
    @iterating = 0
    # :nodoc:
    # Revision at the start of the latest fixed tick, or nil without fixed systems.
    property fixed_mark : UInt64? = nil
    @attaching = false
    # Registered `#on_reparent` hooks; empty unless something registered one.
    @reparented = [] of {Schedule::Registration, Proc(Entity, Nil)}
    @collect_requested = false
    @collect_unmap = false
    # Returns the revision of the world's recorded changes.
    getter revision = 0_u64
    # Returns the `#revision` of the latest structural change: an entity was
    # created, destroyed or reparented, or a component type was added to or
    # removed from an entity. Value replacements and events don't change it,
    # so caches derived from the hierarchy can update incrementally while it holds.
    getter structure_revision = 0_u64
    # Returns the schedule used to advance this world.
    getter schedule : Schedule { Schedule.new(self, @fixed_seconds, @max_fixed_steps) }

    # The world's `TimeScale` resource (slow motion, freezes and hit-stop for
    # every system), adding one at the default scale if absent.
    def time_scale : TimeScale
      raw_resource?(TimeScale) || add_resource(TimeScale.new)
    end

    # The loop that `#run` hands control to. Host plugins install one.
    property driver : Driver?
    # Reports whether `#exit` has been requested.
    getter? exiting = false
    # :nodoc:
    # Revision recorded when the running system last finished, or `nil` outside
    # a scheduled system. Change filters and event reads compare against it.
    property change_baseline : UInt64? = nil
    # :nodoc:
    # Access declared by the running system, checked by queries and component
    # reads and writes. `nil` when the running system declared nothing.
    property access : Schedule::Access? = nil
    # Whether systems of a parallel schedule batch/DAG are running (see `Schedule#parallel?`).
    getter? running_concurrently = false
    @batch_revision : UInt64? = nil
    # Fiber-keyed system context (`Fiber.current.object_id => {world_id, access, baseline, write_revision}`).
    # Keying by Fiber rather than Thread ensures context stays accurate if a
    # fiber migrates across OS threads in `Fiber::ExecutionContext::Parallel`.
    @@fiber_contexts = Hash(UInt64, Tuple(UInt64, Schedule::Access?, UInt64?, UInt64)).new
    @@fiber_context_guard = Atomic(Int32).new(0)
    @@fiber_context_count = Atomic(Int32).new(0)
    # Revision stamped on every `Mut` write while a `#par_query` runs, or `nil`.
    @parallel_revision : UInt64? = nil

    # Creates an empty world with a fixed simulation step measured in seconds.
    #
    # *max_fixed_steps* limits the fixed steps performed in a schedule advance.
    def initialize(@fixed_seconds : Float32 = 1_f32 / 60_f32, @max_fixed_steps : Int32 = 8)
      schedule.add(:update, order: Int32::MIN, name: "garnet.entity_updates") { |world, seconds| world.advance_node_updates(seconds) }
      track_disabled
    end

    # Unique identity of this world, shared by its `EntityHandle`s.
    def id : UInt64
      @id
    end

    # ---------------------------------------------------------------------
    # Running

    # Hands control to the installed `Driver` until it returns, then closes the world.
    #
    # Raises `Error` if no host plugin installed a driver.
    def run : Nil
      driver = @driver || raise Error.new("World#run needs a Driver. Add a host plugin (for example Garnet::App::Desktop) or set World#driver")
      begin
        driver.run(self)
      ensure
        close
      end
    end

    # Advances the schedule by *seconds* (or a `Time::Span`) of elapsed time.
    def frame(seconds : Float32) : Nil
      schedule.advance(seconds)
    end

    # :ditto:
    def frame(seconds : Float64) : Nil
      schedule.advance(seconds)
    end

    # :ditto:
    def frame(elapsed : Time::Span) : Nil
      schedule.advance(elapsed.total_seconds)
    end

    # Runs end-of-frame housekeeping on the World thread. Drivers call it
    # once per frame, after the frame was handed to the presenter.
    #
    # It runs native releases that GC finalizers deferred to this thread
    # (`ReleaseQueue`), then lets an installed `GCPolicy` decide whether to
    # collect now (only once the `Jobs` pool is idle). Without a policy it
    # only serves `#request_collect`; bdwgc otherwise behaves as usual.
    def frame_boundary : Nil
      ReleaseQueue.drain_current
      if policy = resource?(GCPolicy)
        policy.frame_boundary(resource?(Jobs) || Jobs.shared?)
      elsif @collect_requested
        unmap = @collect_unmap
        @collect_requested = false
        @collect_unmap = false
        GCRuntime.collect(unmap: unmap)
      end
    end

    # Asks for one full collection at the next `#frame_boundary`, for scene
    # unloads and level changes. With *unmap*, empty heap pages go back to the
    # OS (`GC_gcollect_and_unmap`), which matters on iOS. Never call it per
    # frame or per removal: a collection marks the whole heap.
    def request_collect(unmap : Bool = false) : Nil
      if policy = resource?(GCPolicy)
        policy.request_collect(unmap)
      else
        @collect_requested = true
        @collect_unmap ||= unmap
      end
    end

    # Asks the driver to stop after the current frame.
    def exit : Nil
      @exiting = true
    end

    # Closes plugins in reverse installation order and drops resources.
    #
    # Repeated calls have no effect.
    def close : Nil
      return if @closed
      @closed = true
      @plugins.reverse.each { |plugin| remove_plugin_instance(plugin) }
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end

    # ---------------------------------------------------------------------
    # Plugins

    # Installs *plugin* and returns it. Systems and observers registered while
    # `Plugin#build` runs are closed again when the plugin is removed.
    #
    # Raises `Error` if a plugin of the same type is already installed.
    def add_plugin(plugin : P) : P forall P
      raise Error.new("#{P} is already installed") if plugin?(P)
      @plugins << plugin
      previous, @installing = @installing, [] of Schedule::Registration
      begin
        plugin.build(self)
        @plugin_registrations[plugin.object_id] = @installing.not_nil!
      rescue ex
        @plugins.delete(plugin)
        @installing.try &.each(&.close)
        raise ex
      ensure
        @installing = previous
      end
      plugin
    end

    # Installs every enabled plugin in *group* in order and returns the group.
    def add_plugins(group : PluginGroup) : PluginGroup
      group.finish(self)
      group
    end

    # Returns the installed plugin of *type*, or `nil`.
    def plugin?(type : P.class) : P? forall P
      @plugins.each { |plugin| return plugin if plugin.is_a?(P) }
      nil
    end

    # Returns the installed plugin of *type*, raising `Error` if absent.
    def plugin(type : P.class) : P forall P
      plugin?(type) || raise Error.new("#{P} is not installed")
    end

    # Returns the installed plugin of *type*, installing `P.new` if needed.
    #
    # Plugins call this to declare dependencies on other plugins.
    def require_plugin(type : P.class) : P forall P
      plugin?(type) || add_plugin(P.new)
    end

    # Returns the installed plugin of *type*, installing the block's result if needed.
    def require_plugin(type : P.class, & : -> P) : P forall P
      plugin?(type) || add_plugin(yield)
    end

    # Removes the plugin of *type*, closing its registrations, then calls `Plugin#close`.
    def remove_plugin(type : P.class) : Nil forall P
      if plugin = plugin?(type)
        remove_plugin_instance(plugin)
      end
    end

    # Returns the installed plugins in installation order.
    def plugins : Array(Plugin)
      @plugins.dup
    end

    private def remove_plugin_instance(plugin : Plugin) : Nil
      @plugins.delete(plugin)
      @plugin_registrations.delete(plugin.object_id).try &.each(&.close)
      plugin.close(self)
    end

    # :nodoc:
    def track_registration(registration : Schedule::Registration) : Schedule::Registration
      @installing.try &.<<(registration)
      registration
    end

    # ---------------------------------------------------------------------
    # Resources

    # Stores *value* as the world's single resource of its type, replacing any previous one.
    #
    # Prefer classes for resources that systems mutate. A struct resource is
    # returned by copy; replace it with `#add_resource` after changing it.
    def add_resource(value : T) : T forall T
      check_serial("World#add_resource", "Add or replace resources before or after par_query.")
      id = ComponentId(T).id
      while @resources.size <= id
        @resources << nil
      end
      @resources[id] = ResourceBox(T).new(value)
      value
    end

    # Returns the resource of *type*, or `nil`.
    #
    # Inside a system that declared `reads:`/`writes:`, enforces read access on *type*.
    def resource?(type : T.class) : T? forall T
      check_access(T, false) if checks_access?
      raw_resource?(type)
    end

    # Returns the resource of *type*, raising `Error` if absent.
    #
    # Inside a system that declared `reads:`/`writes:`, enforces read access on *type*.
    def resource(type : T.class) : T forall T
      check_access(T, false) if checks_access?
      if value = raw_resource?(type)
        value
      else
        raise Error.new("World has no #{T} resource")
      end
    end

    # Returns the resource of *type*, storing the block's result first if absent.
    def resource(type : T.class, & : -> T) : T forall T
      check_access(T, false) if checks_access?
      if value = raw_resource?(type)
        value
      else
        add_resource(yield)
      end
    end

    # Returns the resource of *type* for mutation, enforcing write access inside
    # systems that declare `reads:`/`writes:`. Raises `Error` if absent or
    # called inside a read-only block.
    def resource_mut(type : T.class) : T forall T
      if in_read_only?
        raise Error.new("World#resource_mut(#{T}) isn't allowed inside a read-only block")
      end
      check_access(T, true) if checks_access?
      if value = raw_resource?(type)
        value
      else
        raise Error.new("World has no #{T} resource")
      end
    end

    # :nodoc:
    # Unchecked internal resource lookup for engine plumbing (`Jobs`, `TimeScale`, `States`).
    def raw_resource?(type : T.class) : T? forall T
      id = ComponentId(T).id
      if slot = @resources[id]?
        slot.as(ResourceBox(T)).value
      end
    end

    # Removes and returns the resource of *type*.
    def remove_resource(type : T.class) : T? forall T
      check_serial("World#remove_resource", "Remove resources before or after par_query.")
      id = ComponentId(T).id
      if slot = @resources[id]?
        @resources[id] = nil
        slot.as(ResourceBox(T)).value
      end
    end

    # Yields every installed `ResourceSlot` in this world.
    def each_resource(& : ResourceSlot ->) : Nil
      @resources.each do |slot|
        yield slot if slot
      end
    end

    # Returns the installed `ResourceSlot` matching *reflect_id*, or `nil`.
    def resource_slot?(reflect_id : String) : ResourceSlot?
      @resources.each do |slot|
        next unless slot
        return slot if slot.reflect_type_info?.try(&.id) == reflect_id
      end
      nil
    end

    # Returns the installed `ResourceSlot` for *crystal_type_id* in O(1), or `nil`.
    def resource_slot_by_crystal_type_id?(crystal_type_id : Int32) : ResourceSlot?
      @resources[ComponentTypes.dense(crystal_type_id)]?
    end

    # Returns the dense component store index for *type*.
    def component_id_for(type : T.class) : Int32 forall T
      ComponentId(T).id
    end

    # Returns the dense component store index for *crystal_type_id*.
    def component_id_for_crystal_type_id(crystal_type_id : Int32) : Int32
      ComponentTypes.dense(crystal_type_id)
    end

    # Returns the component store at dense *component_id*, or `nil`.
    def store_by_id?(component_id : Int32) : Store?
      @stores[component_id]?
    end

    # Returns the component store for *crystal_type_id* in O(1), or `nil`.
    def store_by_crystal_type_id?(crystal_type_id : Int32) : Store?
      @stores[ComponentTypes.dense(crystal_type_id)]?
    end

    # Returns the component store whose reflected `TypeInfo#id` equals *reflect_id*, or `nil`.
    def store_by_reflect_id?(reflect_id : String) : Store?
      @stores.each do |store|
        next unless store
        return store if store.reflect_type_info?.try(&.id) == reflect_id
      end
      nil
    end

    # Yields every instantiated component store in this world.
    def each_store(& : Store ->) : Nil
      @stores.each do |store|
        yield store if store
      end
    end

    # Yields every reflected component store attached to *entity*.
    def each_reflected_component(entity : Entity, & : Store ->) : Nil
      return if entity.dead?
      slot = entity.handle.slot
      @stores.each do |store|
        next unless store
        next unless store.reflect_type_info?
        yield store if store.has?(slot)
      end
    end

    # Zero-allocation read of a reflected component field or lane on *entity*.
    def read_reflected_scalar(entity : Entity, component_id : Int32, field_index : Int32, lane : Int32 = -1) : Garnet::Reflect::ScalarValue
      return if entity.dead?
      store = @stores[component_id]? || return
      store.reflect_read_scalar(entity.handle.slot, field_index, lane)
    end

    # Zero-allocation in-place write of a reflected component field or lane on *entity*,
    # advancing component revision so `changed:` queries observe the update.
    def write_reflected_scalar(entity : Entity, component_id : Int32, field_index : Int32, value : Float64, lane : Int32 = -1) : Bool
      return false if entity.dead?
      store = @stores[component_id]? || return false
      store.reflect_write_scalar(entity.handle.slot, field_index, value, next_revision, lane)
    end

    # ---------------------------------------------------------------------
    # Events

    # Publishes *event* to readers of its type.
    #
    # Events stay readable for the frame they are emitted in and the following
    # frame. A scheduled system sees each event once: those emitted since it
    # last ran. Code outside the schedule sees every buffered event.
    def emit(event : T) : Nil forall T
      check_serial("World#emit", "Record the event in a component through Mut, or collect events per chunk, and emit them after par_query returns.")
      queue = event_queue(T)
      queue.push(next_revision, event)
      queue.notify(event)
    end

    # Calls *block* synchronously with every event of *type* as it is emitted.
    #
    # Unlike `#events`, nothing is missed when the reader runs less often than
    # once per frame: use it for logs, tests, and bridges into other systems.
    # Close the registration to stop.
    def on_event(type : T.class, &block : T ->) : Schedule::Registration forall T
      queue = event_queue(T)
      registration = Schedule::Registration.new { |closed| queue.forget(closed) }
      queue.hook(registration, block)
      track_registration(registration)
    end

    # Yields buffered events of *type* that the running system has not seen.
    def events(type : T.class, & : T ->) : Nil forall T
      if queue = event_queue?(T)
        queue.each_after(current_baseline) { |event| yield event }
      end
    end

    # Returns unseen events of *type* as an array.
    def events(type : T.class) : Array(T) forall T
      result = [] of T
      events(type) { |event| result << event }
      result
    end

    # Discards all buffered events of *type*.
    def clear_events(type : T.class) : Nil forall T
      event_queue?(T).try &.clear
    end

    private def event_queue(type : T.class) : EventQueue(T) forall T
      id = ComponentId(T).id
      while @events.size <= id
        @events << nil
      end
      (@events[id] ||= EventQueue(T).new).as(EventQueue(T))
    end

    private def event_queue?(type : T.class) : EventQueue(T)? forall T
      @events[ComponentId(T).id]?.try &.as(EventQueue(T))
    end

    # :nodoc:
    # Called by the schedule at the start of each frame.
    def begin_frame : Nil
      # Run native releases that GC finalizers deferred to this thread.
      ReleaseQueue.drain_current
      through = @previous_frame_start
      # Keep events that fixed-update systems haven't had a tick to read yet.
      if mark = @fixed_mark
        through = {through, mark}.min
      end
      @events.each { |queue| queue.try &.prune(through) }
      @stores.each { |store| store.try &.prune_removed(through) }
      @previous_frame_start = @frame_start
      @frame_start = @revision
      @state_machines.each &.apply(self)
    end

    # ---------------------------------------------------------------------
    # States

    # Registers a state machine for the enum *initial* belongs to.
    #
    # Read and change it with `#state`. Scheduled systems can restrict
    # themselves with `in_state:`. Transitions apply at the start of a frame.
    def add_state(initial : T) : States(T) forall T
      raise Error.new("World already has a #{T} state") if raw_resource?(States(T))
      machine = States(T).new(initial, self)
      @state_machines << machine
      add_resource(machine)
    end

    # Returns the state machine for the enum *type*.
    def state(type : T.class) : States(T) forall T
      raw_resource?(States(T)) || raise Error.new("World has no #{T} state. Call add_state first")
    end

    # ---------------------------------------------------------------------
    # Entities

    protected def track_updates(entity : Entity) : Nil
      if entity.has_updates?
        @updating.add(entity)
      else
        @updating.delete(entity)
      end
    end

    protected def advance_node_updates(seconds : Float32) : Nil
      return if @updating.empty?
      # Node hooks retain child-first ordering within a World phase.
      ordered = @updating.to_a.sort_by do |entity|
        depth = 0
        ancestor = entity.parent
        while parent = ancestor
          depth += 1
          ancestor = parent.parent
        end
        {-depth, entity.handle.slot}
      end
      ordered.each do |entity|
        next unless get?(entity, DisabledInHierarchy).nil?
        entity.advance_updates(seconds)
        track_updates(entity)
      end
    end

    # Creates an attached entity, optionally under *parent* in this world.
    #
    # Raises `Error` inside a query or boundary. Use `#defer` or `#spawn` with a
    # detached builder if creation must happen there.
    def create(parent : Entity? = nil) : Entity
      check_serial("World#create", STRUCTURAL_FIX)
      raise Error.new("Defer creation until the current World boundary") if @depth > 0
      entity = Entity.new
      adopt(entity, parent)
      entity
    end

    # Creates an entity holding *components*, optionally under *parent*.
    #
    # Inside a query the entity is built detached and adopted at the boundary,
    # so the returned entity becomes attached once the boundary closes.
    def spawn(*components, parent : Entity? = nil) : Entity
      entity = Entity.new
      components.each { |component| entity << component }
      adopt(entity, parent)
      entity
    end

    # Moves a detached builder subtree into the world, optionally under *parent*.
    #
    # Applies at the next outer boundary when requested during a query. An
    # existing root of this world can also be placed under *parent*.
    def adopt(entity : Entity, parent : Entity? = nil) : Nil
      defer do
        if parent
          check_member(parent)
        end
        if entity.world
          check_member(entity)
          raise Error.new("Entity already has a parent") if entity.parent
          move(entity, parent)
        else
          validate_builder(entity, Set(Entity).new)
          @attaching = true
          begin
            take_subtree(entity, nil)
          ensure
            @attaching = false
          end
          move(entity, parent)
          announce_subtree(entity)
        end
      end
    end

    # Returns the live entity identified by *handle*, or `nil` for an invalid handle.
    def resolve?(handle : EntityHandle) : Entity?
      return unless handle.world_id == @id && handle.slot >= 0
      @members[handle.slot]? if @generations[handle.slot]? == handle.generation
    end

    # :nodoc:
    # Returns the live entity in storage *slot*, for systems that scan component stores.
    @[AlwaysInline]
    def entity_at?(slot : Int32) : Entity?
      @members[slot]?
    end

    # Returns the entities without a parent, in attachment order.
    def roots : Array(Entity)
      @roots.to_a
    end

    # Yields the entities without a parent, in attachment order, without allocating.
    #
    # Don't attach or detach roots from the block; collect them first.
    def each_root(& : Entity ->) : Nil
      @roots.each { |root| yield root }
    end

    # Returns the number of live entities.
    def entity_count : Int32
      @members.size - @free.size
    end

    # Yields every live entity in slot order.
    def each_entity(& : Entity ->) : Nil
      iterate do
        @members.each { |member| yield member if member && !member.dead? }
      end
    end

    # Returns the first live entity named *name* with a `Name` component.
    def find?(name : String) : Entity?
      query(Name) { |entity, label| return entity if label.value == name }
      nil
    end

    # Moves *entity* under *parent*, or makes it a world root when *parent* is `nil`.
    #
    # Both entities must belong to this world. Attachment changes defer when inside a boundary.
    def reparent(entity : Entity, parent : Entity?) : Nil
      check_member(entity)
      check_member(parent) if parent
      defer do
        move(entity, parent) unless entity.dead? || parent.try(&.dead?)
      end
    end

    # Destroys *entity* and its descendants at the next mutation boundary.
    def destroy(entity : Entity) : Nil
      check_member(entity)
      defer { destroy_subtree(entity) unless entity.dead? }
    end

    # ---------------------------------------------------------------------
    # Components

    # Returns the component of *type* on *entity*, or `nil` if it is absent or destroyed.
    #
    # Raises `Error` for an entity that does not belong to this world.
    def get?(entity : Entity, type : T.class) : T? forall T
      check_access(T, false) if checks_access?
      return if entity.world.same?(self) && entity.dead?
      check_member(entity)
      store?(type).try &.get?(entity.handle.slot)
    end

    # Returns a writable view of the component of *type* on *entity*, or `nil`.
    def mut?(entity : Entity, type : T.class) : Mut(T)? forall T
      check_serial("World#mut? and Entity#mut") { "They can reach any entity. Add Mut(#{T}) to the par_query types and write through the view it passes." }
      check_access(T, true) if checks_access?
      return if entity.world.same?(self) && entity.dead?
      check_member(entity)
      if (store = store?(type)) && (offset = store.index(entity.handle.slot)) >= 0
        Mut(T).new(store, offset, self, entity)
      end
    end

    # Returns the recorded revision for *type* on *entity*, or `nil` if absent.
    def revision?(entity : Entity, type : T.class) : UInt64? forall T
      check_member(entity)
      store?(type).try &.revision?(entity.handle.slot)
    end

    # Opt-in debugging only. Observe the supplied value, never query the
    # world from this callback. In a DAG it executes on the writing worker.
    record WriteProbe, entity : Entity, type : String, capture : Proc(Component, Schedule::Site?, String?, Int32?, Nil)
    property write_probe : WriteProbe?

    # :nodoc:
    def trace_write(entity : Entity, value : T, file : String? = nil, line : Int32? = nil) : Nil forall T
      probe = @write_probe || return
      return unless entity.same?(probe.entity) && probe.type == T.name
      site = current_access.try(&.site) || schedule.current_site
      probe.capture.call(value, site, file, line)
    end

    # Sets *component* on *entity*, replacing a present value of its concrete type.
    #
    # Replacements are visible immediately. Inserting a new type defers during a query.
    def set(entity : Entity, component : T, *, file : String? = __FILE__, line : Int32? = __LINE__) : Nil forall T
      check_serial("World#set and Entity#<<") { "Add Mut(#{T}) to the par_query types and assign through it." }
      check_access(T, true) if checks_access?
      check_member(entity)
      slot = entity.handle.slot
      current = store?(T)
      if current && current.index(slot) >= 0
        current.set(slot, component, next_revision)
        trace_write(entity, component, file, line) if @write_probe
        current.changed(entity, component, self) if current.has_change_hooks?
      else
        insert_later(entity, slot, component)
      end
    end

    # Kept out of `#set` so the deferred closure, whose captured variables
    # are heap allocated on entry to the method that declares it, costs
    # nothing when a present component is replaced.
    private def insert_later(entity : Entity, slot : Int32, component : T) : Nil forall T
      defer do
        unless entity.dead?
          store = store!(T)
          if store.set(slot, component, next_revision)
            @structure_revision = @revision
            store.added(entity, self) unless @attaching
          end
        end
      end
    end

    # Removes the component of *type* from *entity* at the next mutation boundary.
    def remove(entity : Entity, type : T.class) : Nil forall T
      check_member(entity)
      defer do
        if (store = store?(type)) && !entity.dead? && store.index(entity.handle.slot) >= 0
          @structure_revision = next_revision
          store.remove(entity.handle.slot, entity, self)
        end
      end
    end

    # Yields the name and value of each component on *entity*.
    def each_component(entity : Entity, & : String, Component ->) : Nil
      check_member(entity)
      slot = entity.handle.slot
      @stores.each do |store|
        if store && (value = store.component_at?(slot))
          yield store.name, value
        end
      end
    end

    # Returns the names of component types that currently have storage.
    def component_types : Array(String)
      @stores.compact_map(&.try(&.name))
    end

    # Returns how many entities hold a component of *type*.
    def count(type : T.class) : Int32 forall T
      store?(type).try(&.size) || 0
    end

    # Calls *block* whenever a component of *type* is first added to an entity.
    #
    # Replacing an existing value does not call it. Close the registration to stop.
    def on_add(type : T.class, &block : Entity, T ->) : Schedule::Registration forall T
      store = store!(T)
      registration = Schedule::Registration.new { |closed| store.forget(closed) }
      store.on_add(registration, block)
      track_registration(registration)
    end

    # Calls *block* whenever *entity* moves to another parent: reparented,
    # made a root, or adopted with its subtree. Close the registration to stop.
    def on_reparent(&block : Entity ->) : Schedule::Registration
      registration = Schedule::Registration.new { |closed| @reparented.reject! { |entry| entry[0].same?(closed) } }
      @reparented << {registration, block}
      track_registration(registration)
    end

    # Calls *block* whenever an existing component of *type* is replaced or
    # mutated via `World#set` or `Mut(T)` outside parallel batches.
    # Close the registration to stop.
    def on_change(type : T.class, &block : Entity, T ->) : Schedule::Registration forall T
      store = store!(T)
      registration = Schedule::Registration.new { |closed| store.forget(closed) }
      store.on_change(registration, block)
      track_registration(registration)
    end

    # Calls *block* with the last value whenever a component of *type* is removed,
    # including when its entity is destroyed.
    def on_remove(type : T.class, &block : Entity, T ->) : Schedule::Registration forall T
      store = store!(T)
      registration = Schedule::Registration.new { |closed| store.forget(closed) }
      store.on_remove(registration, block)
      track_registration(registration)
    end

    # Returns handles of entities from which *type* was removed since the
    # running system last ran (or all buffered removals outside the schedule).
    def removed(type : T.class) : Array(EntityHandle) forall T
      check_access(T, false) if checks_access?
      if store = store?(T)
        store.removed_after(current_baseline)
      else
        [] of EntityHandle
      end
    end

    # Yields each entity holding every type in *types*, with those components.
    #
    # Wrap a type in `Mut` to receive a writable view: `query(Mut(Position), Velocity)`.
    # *has* requires extra types without reading them, *without* excludes
    # entities holding any of its types, *any* requires at least one of its
    # types to be present, *optional* yields `T?` for each listed type after
    # *types*, *added* keeps only entities where the listed components were
    # newly attached since the system last ran, and *changed* keeps only
    # entities whose listed components changed since the running system last
    # ran (all of them outside the schedule). Disabled entities (see `Disabled`)
    # are skipped unless *include_disabled* is true.
    def query(*types : *T, has : H = nil, without : X = nil, any : Y = nil, optional : O = nil, added : A = nil, changed : C = nil, include_disabled : Bool = false, &) : Nil forall T, H, X, Y, O, A, C
      {% begin %}
        %disabled = include_disabled ? nil : store?(DisabledInHierarchy)
        {% for type, index in T %}
          {% component = type.instance < ::Garnet::Mut ? type.instance.type_vars[0] : type.instance %}
          {% if type.instance < ::Garnet::Mut %}
            if in_read_only?
              raise Error.new("World#query with Mut(#{{{component}}}) isn't allowed inside a read-only block")
            end
          {% end %}
          check_access({{component}}, {{type.instance < ::Garnet::Mut}}) if checks_access?
          %store{index} = store?({{component}})
          return unless %store{index}
        {% end %}
        {% for type in H.type_vars + X.type_vars + Y.type_vars + O.type_vars + A.type_vars + C.type_vars %}
          check_access({{type.instance}}, false) if checks_access?
        {% end %}
        {% for type, index in H.type_vars %}
          %has{index} = store?({{type.instance}})
          return unless %has{index}
        {% end %}
        {% for type, index in X.type_vars %}
          %without{index} = store?({{type.instance}})
        {% end %}
        {% for type, index in Y.type_vars %}
          %any{index} = store?({{type.instance}})
        {% end %}
        {% if Y.type_vars.size > 0 %}
          return unless {% for type, index in Y.type_vars %}{% if index > 0 %} || {% end %}%any{index}{% end %}
        {% end %}
        {% for type, index in O.type_vars %}
          %opt{index} = store?({{type.instance}})
        {% end %}
        {% for type, index in A.type_vars %}
          %added{index} = store?({{type.instance}})
          return unless %added{index}
        {% end %}
        {% for type, index in C.type_vars %}
          %changed{index} = store?({{type.instance}})
          return unless %changed{index}
        {% end %}
        %driver = %store{0}.slots
        {% for type, index in T %}
          {% if index > 0 %}
            %driver = %store{index}.slots if %store{index}.slots.size < %driver.size
          {% end %}
        {% end %}
        %baseline = current_baseline
        iterate do
          %count = %driver.size
          %position = 0
          while %position < %count && %position < %driver.size
            %slot = %driver.unsafe_fetch(%position)
            %position += 1
            {% for type, index in T %}
              %offset{index} = %store{index}.index(%slot)
              next if %offset{index} < 0
            {% end %}
            {% for type, index in H.type_vars %}
              next unless %has{index}.index(%slot) >= 0
            {% end %}
            {% for type, index in X.type_vars %}
              next if (%excluded = %without{index}) && %excluded.index(%slot) >= 0
            {% end %}
            {% if Y.type_vars.size > 0 %}
              %any_match = false
              {% for type, index in Y.type_vars %}
                %any_match = true if !%any_match && (%any_store = %any{index}) && %any_store.index(%slot) >= 0
              {% end %}
              next unless %any_match
            {% end %}
            next if (%off = %disabled) && %off.index(%slot) >= 0
            if %baseline
              {% for type, index in A.type_vars %}
                %add_offset{index} = %added{index}.index(%slot)
                next if %add_offset{index} < 0 || %added{index}.added_revision_at(%add_offset{index}) <= %baseline
              {% end %}
              {% for type, index in C.type_vars %}
                %change_offset{index} = %changed{index}.index(%slot)
                next if %change_offset{index} < 0 || %changed{index}.revision_at(%change_offset{index}) <= %baseline
              {% end %}
            else
              {% for type, index in A.type_vars %}
                next if %added{index}.index(%slot) < 0
              {% end %}
            end
            %entity = @members.unsafe_fetch(%slot).not_nil!
            yield %entity {% for type, index in T %}, {% if type.instance < ::Garnet::Mut %}{{type.instance}}.new(%store{index}, %offset{index}, self, %entity){% else %}%store{index}.value_at(%offset{index}){% end %}{% end %}{% for type, index in O.type_vars %}, (%opt_store{index} = %opt{index}) ? %opt_store{index}.get?(%slot) : nil{% end %}
          end
        end
      {% end %}
    end

    # Yields the listed components of one *entity*, like a single-entity `#query`.
    #
    # Wrap types in `Mut` for writable views. Membership and storage are
    # checked once for all of them, which makes it the fast way to read and
    # write many fields of one entity:
    #
    # ```
    # world.with(creature, Mut(Body), Mut(Brain), Gait) do |body, brain, gait|
    #   body.x += gait.speed * dt
    #   brain.alerted = true
    # end
    # ```
    #
    # Raises `KeyError` if a component is missing. Structural changes inside
    # the block defer like they do in a query.
    def with(entity : Entity, *types : *T, &) forall T
      with?(entity, *types) { |*values| return yield *values }
      missing = [] of String
      {% for type in T %}
        {% component = type.instance < ::Garnet::Mut ? type.instance.type_vars[0] : type.instance %}
        missing << {{component}}.name unless store?({{component}}).try(&.has?(entity.handle.slot))
      {% end %}
      raise KeyError.new("Entity has no #{missing.join(", ")} component")
    end

    # Like `#with`, but returns `false` without yielding when a component is
    # missing (or the entity is dead), and `true` after yielding.
    def with?(entity : Entity, *types : *T, &) : Bool forall T
      return false if entity.world.same?(self) && entity.dead?
      check_member(entity)
      slot = entity.handle.slot
      {% begin %}
        {% for type, index in T %}
          {% component = type.instance < ::Garnet::Mut ? type.instance.type_vars[0] : type.instance %}
          check_access({{component}}, {{type.instance < ::Garnet::Mut}}) if checks_access?
          %store{index} = store?({{component}})
          return false unless %store{index}
          %offset{index} = %store{index}.index(slot)
          return false if %offset{index} < 0
        {% end %}
        iterate do
          yield {% for type, index in T %}{% if index > 0 %}, {% end %}{% if type.instance < ::Garnet::Mut %}{{type.instance}}.new(%store{index}, %offset{index}, self, entity){% else %}%store{index}.value_at(%offset{index}){% end %}{% end %}
        end
      {% end %}
      true
    end

    # Returns the first match of `#query` as a tuple of entity and components, or `nil`.
    def first?(*types : *T, has : H = nil, without : X = nil, any : Y = nil, optional : O = nil, added : A = nil, changed : C = nil, include_disabled : Bool = false) forall T, H, X, Y, O, A, C
      query(*types, has: has, without: without, any: any, optional: optional, added: added, changed: changed, include_disabled: include_disabled) { |*match| return match }
      nil
    end

    # ---------------------------------------------------------------------
    # Parallel queries & fiber-safe read concurrency

    private STRUCTURAL_FIX = "Use world.commands (EntityCommandBuffer) to queue structural mutations lock-free, record the request in a component through Mut, or use World#query."

    # Returns the job pool used by `#par_query` and engine subsystems: the
    # `Jobs` resource when one is installed, otherwise `Jobs.shared`.
    def jobs : Jobs
      raw_resource?(Jobs) || Jobs.shared
    end

    # Installs *pool* as this world's job pool. See `JobsPlugin` to also
    # close it with the world.
    def jobs=(pool : Jobs) : Jobs
      add_resource(pool)
    end

    # Reports whether a `#par_query` block is running.
    def in_par_query? : Bool
      !@parallel_revision.nil?
    end

    # Reports whether the world is currently in a shared read-only section
    # (`#read_only` or `#parallel_read`).
    def in_read_only? : Bool
      @read_only_depth.get(:acquire) > 0
    end

    # Acquires the world's fiber-aware shared read lock (`Garnet::FiberRWLock`)
    # for the duration of the block.
    #
    # Multiple fibers or threads (graphics extraction, physics queries, audio
    # readers, AI perception, network snapshot capture) may enter `#read_only`
    # simultaneously via a lock-free atomic fast path with zero contention.
    # Mutations raise inside `#read_only`; queue structural work via `#commands`.
    def read_only(&)
      @lock.read do
        @read_only_depth.add(1, :acquire_release)
        begin
          yield
        ensure
          @read_only_depth.sub(1, :acquire_release)
        end
      end
    end

    # Acquires the world's fiber-aware exclusive write lock for the duration of
    # the block, synchronizing mutations with any external `#read_only` fibers
    # without blocking OS threads.
    def write_lock(&)
      @lock.write { yield }
    end

    # Acquires the shared read lock once and runs a scoped `Garnet::FiberGroup`
    # of concurrent read-only fibers (across `Fiber::ExecutionContext::Parallel`
    # when `-Dpreview_mt -Dexecution_context` is enabled).
    #
    # Any commands queued to `world.commands` by reader fibers are automatically
    # applied on the World thread once all reader fibers finish.
    def parallel_read(*, parallel : Bool = true, & : FiberGroup -> Nil) : Nil
      read_only do
        FiberGroup.run(parallel: parallel) { |group| yield group }
      end
      flush_commands
    end

    # Returns the lock-free multi-producer command buffer (`EntityCommandBuffer`)
    # for queueing structural writes from `par_query`, parallel schedule DAGs,
    # and concurrent `parallel_read` fibers.
    def commands : EntityCommandBuffer
      @command_buffer
    end

    # Applies all structural commands queued into `#commands` (the lock-free
    # `EntityCommandBuffer`) on the World thread and returns the count applied.
    def flush_commands : Int32
      @command_buffer.apply(self)
    end

    # Like `#query`, but splits the matching entities into chunks and runs the
    # block on `#jobs` worker threads, returning once every chunk finishes.
    #
    # ```
    # world.par_query(Garnet::Mut(Position), Velocity, without: {Frozen}) do |_entity, position, velocity|
    #   position.x += velocity.dx * seconds
    # end
    # ```
    #
    # Types and filters (`has:`, `without:`, `changed:`) work as in `#query`.
    # The block runs concurrently with itself, so it must:
    #
    # - read only the components it receives, and read-only state such as
    #   resources nobody writes during the call;
    # - write only through the `Mut` parameters it receives (each belongs to
    #   the yielded entity, which no other chunk sees);
    # - make no structural changes and run no queries.
    #
    # The world enforces what it can: `#create`, `#spawn`, `#destroy`,
    # `#reparent`, `#set`, `#remove`, `#mut?`, `#emit`, `#query`, resource
    # changes and nested `par_query` raise `Error` inside the block, also when
    # it happens to run on one thread. Reading unlisted components of other
    # entities is not detected; it is safe only if nothing writes them.
    #
    # Every `Mut` write in one call is stamped with a single revision reserved
    # before the block starts, so `changed:` filters in later systems see the
    # writes exactly as after a sequential `#query`, and revisions don't
    # depend on thread timing.
    #
    # The call runs sequentially on the calling thread when fewer than
    # `Jobs#sequential_threshold` entities are visited, when the build has no
    # multithreading, or when everything fits in one chunk. *chunk_size* sets
    # the entities per chunk; by default chunks are at least
    # `Jobs#min_chunk_size` and there are about four per thread. Entity order
    # within a chunk is the `#query` order; chunk order is unspecified.
    #
    # If the block raises, chunks that haven't started are skipped, writes
    # already made stay, and the first exception is re-raised here.
    def par_query(*types, has = nil, without = nil, added = nil, changed = nil, chunk_size : Int32? = nil, include_disabled : Bool = false, &)
      {% raise "World#par_query takes 1 to 8 component types and a block with one parameter per type after the entity, for example: world.par_query(Garnet::Mut(Position), Velocity) { |entity, position, velocity| ... }" %}
    end

    {% for arity in 1..8 %}
      # :ditto:
      def par_query({% for i in 0...arity %}type{{i}} : T{{i}}.class, {% end %}*, has : H = nil, without : X = nil, added : A = nil, changed : C = nil, chunk_size : Int32? = nil,
                    include_disabled : Bool = false, &block : Entity{% for i in 0...arity %}, T{{i}}{% end %} -> Nil) : Nil forall {% for i in 0...arity %}T{{i}}, {% end %}H, X, A, C
        run_par_query({ {% for i in 0...arity %}{% if i > 0 %}, {% end %}type{{i}}{% end %} }, has, without, added, changed, chunk_size, include_disabled, block)
      end
    {% end %}

    private def run_par_query(types : T, has : H, without : X, added : A, changed : C, chunk_size : Int32?, include_disabled : Bool, block : B) : Nil forall T, H, X, A, C, B
      {% begin %}
        if @parallel_revision
          raise Error.new("World#par_query can't run inside another par_query block. Merge the work into one par_query, or run the second one after the first returns.")
        end
        if @running_concurrently
          raise Error.new("World#par_query can't run in a system of a parallel schedule batch, which already runs on several threads. Use World#query there.")
        end
        if chunk_size && chunk_size < 1
          raise ArgumentError.new("World#par_query needs a positive chunk_size, got #{chunk_size}")
        end
        {% for type, index in T.type_vars %}
          {% component = type.instance < ::Garnet::Mut ? type.instance.type_vars[0] : type.instance %}
          {% if type.instance < ::Garnet::Mut %}
            if in_read_only?
              raise Error.new("World#par_query with Mut(#{{{component}}}) isn't allowed inside a read-only block")
            end
          {% end %}
          check_access({{component}}, {{type.instance < ::Garnet::Mut}}) if checks_access?
          %store{index} = store?({{component}})
          return unless %store{index}
        {% end %}
        {% for type in H.type_vars + X.type_vars + A.type_vars + C.type_vars %}
          check_access({{type.instance}}, false) if checks_access?
        {% end %}
        {% for type, index in H.type_vars %}
          %has{index} = store?({{type.instance}})
          return unless %has{index}
        {% end %}
        {% for type, index in X.type_vars %}
          %without{index} = store?({{type.instance}})
        {% end %}
        {% for type, index in A.type_vars %}
          %added{index} = store?({{type.instance}})
          return unless %added{index}
        {% end %}
        {% for type, index in C.type_vars %}
          %changed{index} = store?({{type.instance}})
          return unless %changed{index}
        {% end %}
        %driver = %store{0}.slots
        {% for type, index in T.type_vars %}
          {% if index > 0 %}
            %driver = %store{index}.slots if %store{index}.slots.size < %driver.size
          {% end %}
        {% end %}
        %count = %driver.size
        return if %count == 0
        %jobs = jobs
        %size = chunk_size || par_chunk_size(%jobs, %count)
        %baseline = current_baseline
        %members = @members
        %disabled = include_disabled ? nil : store?(DisabledInHierarchy)
        @parallel_revision = next_revision
        begin
          %jobs.parallel_for(%count, chunk_size: %size) do |%range, _chunk|
            %position = %range.begin
            %end = %range.end
            while %position < %end
              %slot = %driver.unsafe_fetch(%position)
              %position += 1
              {% for type, index in T.type_vars %}
                %offset{index} = %store{index}.index(%slot)
                next if %offset{index} < 0
              {% end %}
              {% for type, index in H.type_vars %}
                next unless %has{index}.index(%slot) >= 0
              {% end %}
              {% for type, index in X.type_vars %}
                next if (%excluded{index} = %without{index}) && %excluded{index}.index(%slot) >= 0
              {% end %}
              next if (%off = %disabled) && %off.index(%slot) >= 0
              if %baseline
                {% for type, index in A.type_vars %}
                  %add_offset{index} = %added{index}.index(%slot)
                  next if %add_offset{index} < 0 || %added{index}.added_revision_at(%add_offset{index}) <= %baseline
                {% end %}
                {% for type, index in C.type_vars %}
                  %change_offset{index} = %changed{index}.index(%slot)
                  next if %change_offset{index} < 0 || %changed{index}.revision_at(%change_offset{index}) <= %baseline
                {% end %}
              else
                {% for type, index in A.type_vars %}
                  next if %added{index}.index(%slot) < 0
                {% end %}
              end
              %entity = %members.unsafe_fetch(%slot).not_nil!
              block.call(%entity {% for type, index in T.type_vars %}, {% if type.instance < ::Garnet::Mut %}{{type.instance}}.new(%store{index}, %offset{index}, self, %entity){% else %}%store{index}.value_at(%offset{index}){% end %}{% end %})
            end
          end
        ensure
          @parallel_revision = nil
        end
        flush_commands unless in_read_only?
      {% end %}
    end

    private def par_chunk_size(jobs : Jobs, count : Int32) : Int32
      return count if count < jobs.sequential_threshold || !jobs.parallel?
      target_chunks = (jobs.worker_count + 1) * 4
      ::Math.max(jobs.min_chunk_size, (count + target_chunks - 1) // target_chunks)
    end

    private def check_serial(action : String, fix : String) : Nil
      check_serial(action) { fix }
    end

    # Builds the *fix* message only when raising, so hot callers such as
    # `#set` don't allocate an interpolated string on every call.
    private def check_serial(action : String, & : -> String) : Nil
      if in_read_only?
        raise Error.new("#{action} isn't allowed inside a read-only block. Use world.commands to queue structural mutations lock-free.")
      end
      if @parallel_revision
        raise Error.new("#{action} isn't allowed inside a World#par_query block, which runs on several threads at once. #{yield}")
      end
      if @running_concurrently
        raise Error.new("#{action} isn't allowed in a system of a parallel schedule batch, which runs on several threads " \
                        "at once. Write through Mut, queue structural changes via world.commands, or run in a " \
                        "system without reads:/writes: declarations.")
      end
    end

    # Runs *systems* (each with its declared access, change baseline and
    # body) at once on `#jobs` workers, as `Schedule` does for a batch of
    # systems whose declared access doesn't conflict. Inside, queries, `Mut`
    # writes, and `world.commands` work; direct structural changes raise. All
    # writes share one revision. Returns the revision after the batch.
    def run_concurrently(systems : Array(Tuple(Schedule::Access, UInt64?, Proc(Nil)))) : UInt64
      raise Error.new("Systems can't run concurrently while a query iterates") if @depth > 0 || @running_concurrently
      batch_rev = next_revision
      @batch_revision = batch_rev
      @running_concurrently = true
      begin
        jobs.parallel_for(systems.size, chunk_size: 1) do |range, _chunk|
          range.each do |index|
            access, baseline, body = systems[index]
            with_fiber_context(access, baseline, batch_rev) { body.call }
          end
        end
      ensure
        @running_concurrently = false
        @batch_revision = nil
      end
      flush_commands
      @revision
    end

    # Executes a conflict-aware dependency DAG of systems concurrently on
    # `#jobs` using lock-free atomic dependency counters (`Jobs#run_dag`).
    #
    # Each DAG depth level receives a distinct monotonic revision so `changed:`
    # filters work identically across both intra-frame and cross-frame edges.
    # Returns the assigned revision for each system index.
    def run_dag_systems(
      systems : Array(Tuple(Schedule::Access, UInt64?, Proc(Nil))),
      successors : Array(Array(Int32)),
      in_degrees : Array(Int32),
      depths : Array(Int32),
    ) : Array(UInt64)
      raise Error.new("Systems can't run concurrently while a query iterates") if @depth > 0 || @running_concurrently
      return [] of UInt64 if systems.empty?
      max_depth = depths.max? || 0
      base_rev = @revision + 1_u64
      @revision += (max_depth + 1).to_u64
      revisions = Array(UInt64).new(systems.size) { |i| base_rev + depths[i].to_u64 }
      @batch_revision = base_rev
      @running_concurrently = true
      begin
        jobs.run_dag(systems.size, successors, in_degrees) do |index|
          access, baseline, body = systems[index]
          with_fiber_context(access, baseline, revisions[index]) { body.call }
        end
      ensure
        @running_concurrently = false
        @batch_revision = nil
      end
      flush_commands
      revisions
    end

    private def with_fiber_context(access : Schedule::Access?, baseline : UInt64?, write_rev : UInt64, &) : Nil
      fid = Fiber.current.object_id
      lock_fiber_contexts do
        @@fiber_contexts[fid] = {@id, access, baseline, write_rev}
        @@fiber_context_count.add(1, :release)
      end
      begin
        yield
      ensure
        lock_fiber_contexts do
          @@fiber_contexts.delete(fid)
          @@fiber_context_count.sub(1, :release)
        end
      end
    end

    private def fiber_context? : Tuple(UInt64, Schedule::Access?, UInt64?, UInt64)?
      return if @@fiber_context_count.get(:acquire) == 0
      fid = Fiber.current.object_id
      lock_fiber_contexts { @@fiber_contexts[fid]? }
    end

    private def lock_fiber_contexts(&)
      until @@fiber_context_guard.swap(1, :acquire) == 0
        while @@fiber_context_guard.get(:relaxed) != 0
          Intrinsics.pause
        end
      end
      begin
        yield
      ensure
        @@fiber_context_guard.set(0, :release)
      end
    end

    # Whether the running system declared its access (see `Schedule::Access`).
    private def checks_access? : Bool
      !current_access.nil?
    end

    # The declared access of the running system: this fiber's in a
    # parallel batch/DAG, else the one `Schedule` set.
    private def current_access : Schedule::Access?
      if @running_concurrently && (context = fiber_context?) && context[0] == @id
        context[1]
      else
        @access
      end
    end

    # :nodoc:
    # The change baseline of the running system (see `#current_access`).
    def current_baseline : UInt64?
      if @running_concurrently && (context = fiber_context?) && context[0] == @id
        context[2]
      else
        @change_baseline
      end
    end

    private def check_access(type : T.class, write : Bool) : Nil forall T
      current_access.try &.check(ComponentId(T).id, T.name, write)
    end

    # Reports whether structural writes can be applied immediately.
    def at_boundary? : Bool
      @depth == 0
    end

    # Runs the block now or queues it for the outer `#boundary` in request order.
    def defer(&block : ->) : Nil
      check_serial("Structural changes (spawn, destroy, reparent, adding or removing components)", STRUCTURAL_FIX)
      if @depth > 0
        @commands << block
      else
        block.call
      end
    end

    # Runs the block with structural writes deferred until the outer boundary closes.
    #
    # If the block raises, commands queued by that block are discarded. Value
    # replacements already made by `#set` remain visible.
    def boundary(&) : Nil
      if @parallel_revision
        raise Error.new("World#query (and each_entity, find?, first?) isn't allowed inside a World#par_query block, which runs on " \
                        "several threads at once. Run that query before or after par_query, or list the components in the par_query itself.")
      end
      # Systems of a parallel batch/DAG or concurrent read-only fibers can't
      # make direct structural changes, so their queries need no deferral (and
      # must not share the counters).
      return yield if @running_concurrently || in_read_only?
      start = @commands.size
      @depth += 1
      completed = false
      begin
        yield
        completed = true
      ensure
        @depth -= 1
        unless completed
          dropped = @commands.size - start
          @commands.pop(dropped) if dropped > 0
        end
        if @depth == 0 && !@commands.empty?
          until @commands.empty?
            commands, @commands = @commands, [] of Proc(Nil)
            commands.each &.call
          end
        end
      end
    end

    # Applies structural changes deferred by an enclosing boundary now.
    #
    # Systems already apply their structural changes immediately; only
    # changes requested while a query (or `with`) block iterates, or inside an
    # explicit `#boundary`, wait. Call `commit` from such a boundary, outside
    # any iteration, when later code must see them.
    # Raises `Error` while a query is iterating.
    def commit : Nil
      if @iterating > 0 || @parallel_revision
        raise Error.new("World#commit can't run while a query is iterating; call it after the query block")
      end
      depth, @depth = @depth, 0
      begin
        until @commands.empty?
          commands, @commands = @commands, [] of Proc(Nil)
          commands.each &.call
        end
      ensure
        @depth = depth
      end
    end

    # Creates an entity holding *components* and applies it immediately, even
    # inside a system (see `#commit`). Raises `Error` while a query is iterating.
    def spawn_now(*components, parent : Entity? = nil) : Entity
      entity = spawn(*components, parent: parent)
      commit
      entity
    end

    # Makes removals of *type* keep the remaining components in insertion
    # order, so queries driven by that type visit entities in a stable order.
    #
    # Removal becomes O(n) in the store size instead of O(1).
    def keep_order(type : T.class) : Nil forall T
      store!(T).ordered = true
    end

    private def iterate(&) : Nil
      return boundary { yield } if @running_concurrently || in_read_only?
      @iterating += 1
      begin
        boundary { yield }
      ensure
        @iterating -= 1
      end
    end

    # :nodoc:
    def mark_changed : UInt64
      if @running_concurrently && (context = fiber_context?) && context[0] == @id
        return context[3]
      end
      @parallel_revision || @batch_revision || next_revision
    end

    # :nodoc:
    def store?(type : T.class) : ComponentStore(T)? forall T
      @stores[ComponentId(T).id]?.try &.as(ComponentStore(T))
    end

    private def store!(type : T.class) : ComponentStore(T) forall T
      id = ComponentId(T).id
      while @stores.size <= id
        @stores << nil
      end
      (@stores[id] ||= ComponentStore(T).new).as(ComponentStore(T))
    end

    private def next_revision : UInt64
      @revision += 1
    end

    private def check_member(entity : Entity)
      unless entity.world.same?(self) && !entity.dead?
        raise Error.new("Entity is outside this World or has been destroyed")
      end
    end

    private def validate_builder(entity : Entity, seen : Set(Entity))
      if entity.world || entity.dead? || !seen.add?(entity)
        raise Error.new("Builder subtree must consist of unique live entities without a World")
      end
      entity.children.each { |child| validate_builder(child, seen) }
    end

    private def take_subtree(entity : Entity, parent : Entity?)
      slot = @free.pop?
      unless slot
        slot = @members.size
        @members << nil
        @generations << 1_u64
      end
      @members[slot] = entity
      @roots << entity unless parent
      @last_entity_id += 1
      entity.attach_to_world(self, EntityHandle.new(@id, slot, @generations[slot]), parent, @last_entity_id)
      track_updates(entity) if entity.has_updates?
      @structure_revision = next_revision
      entity.children.each { |child| take_subtree(child, entity) }
    end

    private def announce_subtree(entity : Entity) : Nil
      slot = entity.handle.slot
      @stores.each do |store|
        if store && store.has?(slot)
          store.added(entity, self)
        end
      end
      entity.children.each { |child| announce_subtree(child) }
    end

    private def move(entity : Entity, parent : Entity?)
      return if entity.parent.same?(parent)
      ancestor = parent
      while node = ancestor
        raise Error.new("World hierarchy cannot contain cycles") if node.same?(entity)
        ancestor = node.parent
      end
      @roots.delete(entity) unless entity.parent
      entity.change_parent(parent)
      @roots << entity unless parent
      @structure_revision = next_revision
      @reparented.dup.each { |(registration, hook)| hook.call(entity) unless registration.closed? } unless @reparented.empty?
    end

    private def destroy_subtree(root : Entity)
      @roots.delete(root) unless root.parent
      pending = [root]
      until pending.empty?
        entity = pending.pop
        pending.concat(entity.children)
        slot = entity.handle.slot
        handle = entity.handle
        @stores.each { |store| store.try &.remove(slot, entity, self) }
        @relations.each { |rel| rel.try &.remove_entity(slot, handle) }
        @members[slot] = nil
        @generations[slot] += 1
        @free << slot
        @updating.delete(entity)
        entity.retire_from_world
        @structure_revision = next_revision
      end
    end
  end
end
