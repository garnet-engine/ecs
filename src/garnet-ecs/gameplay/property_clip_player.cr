require "garnet-animation"
require "garnet-reflect"

module Garnet
  # Event emitted on a `World` when a `PropertyClipPlayer` crosses a `ClipEvent`.
  record ClipEventTriggered, entity : EntityHandle, clip : String, event : Animation::ClipEvent

  # One compiled track binding resolving a `PropertyTrack` path directly to a
  # dense ECS component or resource slot, field index, and optional lane.
  struct BoundPropertyTrack
    enum TargetKind
      Component
      Resource
    end

    getter target_kind : TargetKind
    getter target_id : Int32
    getter field_index : Int32
    getter lane : Int32
    getter track : Animation::PropertyTrack

    def initialize(
      @target_kind : TargetKind,
      @target_id : Int32,
      @field_index : Int32,
      @lane : Int32,
      @track : Animation::PropertyTrack,
    )
    end
  end

  # Pre-compiled binding of an `Animation::PropertyClip` against a
  # `Reflect::TypeRegistry`.
  #
  # Paths are resolved once on construction:
  # - `"component_id.field"` or `"component_id.field.lane"`
  # - `"resource:resource_id.field"` or `"resource:resource_id.field.lane"`
  #
  # Applying the compiled clip at runtime writes sampled values straight into
  # ECS `ComponentStore` pointers or `ResourceSlot`s with zero heap allocations.
  class CompiledPropertyClip
    getter clip : Animation::PropertyClip
    getter tracks : Array(BoundPropertyTrack)
    getter unresolved_paths : Array(String)

    def initialize(@clip : Animation::PropertyClip, registry : Reflect::TypeRegistry)
      @tracks = [] of BoundPropertyTrack
      @unresolved_paths = [] of String
      @clip.tracks.each do |track|
        if bound = resolve_track(track, registry)
          @tracks << bound
        else
          @unresolved_paths << track.path
        end
      end
    end

    # Evaluates all bound tracks at *time* and writes directly into *world* / *entity*
    # without heap allocations.
    def apply(world : World, entity : Entity, time : Float64) : Nil
      sample_time = normalize_time(time)
      scratch = StaticArray(Float64, 16).new(0.0)
      slice = scratch.to_slice
      @tracks.each do |bound|
        count = bound.track.sample_into(sample_time, slice)
        if bound.target_kind.component?
          if bound.lane >= 0 || count == 1
            world.write_reflected_scalar(entity, bound.target_id, bound.field_index, scratch[0], bound.lane)
          else
            count.times do |lane|
              world.write_reflected_scalar(entity, bound.target_id, bound.field_index, scratch[lane], lane)
            end
          end
        else
          slot = world.resource_slot_by_crystal_type_id?(bound.target_id)
          next unless slot
          if bound.lane >= 0 || count == 1
            slot.reflect_write_scalar(bound.field_index, scratch[0], bound.lane)
          else
            count.times do |lane|
              slot.reflect_write_scalar(bound.field_index, scratch[lane], lane)
            end
          end
        end
      end
    end

    # Normalizes *time* according to the clip's duration and looping setting.
    def normalize_time(time : Float64) : Float64
      return 0.0 if time <= 0.0
      if @clip.looping?
        time % @clip.duration
      else
        time > @clip.duration ? @clip.duration : time
      end
    end

    private def resolve_track(track : Animation::PropertyTrack, registry : Reflect::TypeRegistry) : BoundPropertyTrack?
      raw = track.path
      target_kind = BoundPropertyTrack::TargetKind::Component
      if raw.starts_with?("resource:")
        target_kind = BoundPropertyTrack::TargetKind::Resource
        raw = raw.lchop("resource:")
      end

      # Match longest registered type ID prefix followed by '.' so dotted IDs
      # like "spec.pose.position.y" split cleanly into ("spec.pose", "position.y").
      best_entry : Reflect::TypeEntry? = nil
      best_len = -1
      registry.types.each do |info|
        prefix = info.id
        next unless raw.size > prefix.size && raw.starts_with?(prefix) && raw.byte_at(prefix.bytesize) == '.'.ord
        if prefix.size > best_len
          best_len = prefix.size
          best_entry = registry[prefix]
        end
      end
      entry = best_entry || return nil
      field_path = entry.resolve_path.call(raw[(best_len + 1)..]) || return nil
      target_id = target_kind.component? ? ComponentTypes.dense(entry.crystal_type_id) : entry.crystal_type_id
      BoundPropertyTrack.new(target_kind, target_id, field_path.field_index, field_path.lane, track)
    end
  end

  # Stateful zero-allocation player advancing a `CompiledPropertyClip` on an
  # entity and emitting `ClipEventTriggered` events as markers are crossed.
  class PropertyClipPlayer
    getter compiled : CompiledPropertyClip
    property time : Float64 = 0.0
    property speed : Float64 = 1.0
    property? playing : Bool = true

    def initialize(@compiled : CompiledPropertyClip, *, @time : Float64 = 0.0, @speed : Float64 = 1.0, @playing : Bool = true)
    end

    def advance(world : World, entity : Entity, delta_seconds : Float64) : Nil
      return unless @playing && delta_seconds != 0.0
      previous = @time
      next_time = previous + delta_seconds * @speed
      clip = @compiled.clip
      if clip.looping?
        if next_time >= clip.duration
          emit_events(world, entity, previous, clip.duration)
          wrapped = next_time % clip.duration
          emit_events(world, entity, -1.0, wrapped)
          @time = wrapped
        else
          emit_events(world, entity, previous, next_time)
          @time = next_time
        end
      else
        clamped = next_time.clamp(0.0, clip.duration)
        emit_events(world, entity, previous, clamped)
        @time = clamped
        @playing = false if @time >= clip.duration && @speed > 0.0
      end
      @compiled.apply(world, entity, @time)
    end

    private def emit_events(world : World, entity : Entity, after_time : Float64, up_to : Float64) : Nil
      clip = @compiled.clip
      clip.events.each do |event|
        if event.time > after_time && event.time <= up_to
          world.emit(ClipEventTriggered.new(entity.handle, clip.name, event))
        end
      end
    end
  end
end
