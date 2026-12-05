require "spec"
require "../src/garnet-ecs"
require "../src/garnet-ecs/gameplay"

@[Garnet::Reflect::Type(id: "spec.stats", role: :component)]
struct SpecReflectedStats < Garnet::Component
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(animate: true, save: true, replicate: true)]
  getter hp : Int32 = 100

  @[Garnet::Reflect::Field(animate: true, save: true)]
  getter speed : Float32 = 5.0_f32

  @[Garnet::Reflect::Field]
  getter target : Garnet::EntityHandle? = nil

  def initialize(@hp : Int32 = 100, @speed : Float32 = 5.0_f32, @target : Garnet::EntityHandle? = nil)
  end
end

@[Garnet::Reflect::Type(id: "spec.match_clock", role: :resource)]
class SpecMatchClock
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(animate: true, save: true)]
  property elapsed : Float64 = 0.0

  @[Garnet::Reflect::Field(save: true)]
  property round : Int32 = 1

  def initialize(@elapsed : Float64 = 0.0, @round : Int32 = 1)
  end
end

describe "Garnet::World reflection hooks and PropertyClipPlayer" do
  it "reads and writes reflected components in place and updates revisions" do
    world = Garnet::World.new
    hero = world.spawn(SpecReflectedStats.new(hp: 100, speed: 4.0_f32))

    comp_id = world.component_id_for(SpecReflectedStats)
    hp_path = SpecReflectedStats.reflect_resolve_path("hp") || raise "missing hp"

    rev_before = world.store_by_id?(comp_id).try(&.as(Garnet::World::ComponentStore(SpecReflectedStats)).revision?(hero.handle.slot)) || 0_u64
    world.read_reflected_scalar(hero, comp_id, hp_path.field_index).should eq(100_i64)
    world.write_reflected_scalar(hero, comp_id, hp_path.field_index, 65.0).should be_true
    hero[SpecReflectedStats].hp.should eq(65)

    rev_after = world.store_by_id?(comp_id).try(&.as(Garnet::World::ComponentStore(SpecReflectedStats)).revision?(hero.handle.slot)) || 0_u64
    rev_after.should be > rev_before

    # Store-level JSON and binary round-trip on live entity components.
    store = world.store_by_reflect_id?("spec.stats") || raise "missing store"
    json = JSON.build { |builder| store.reflect_write_json(hero.handle.slot, builder, saved_only: true) }
    json.should contain(%("hp":65))
    store.reflect_apply_json(hero.handle.slot, JSON::PullParser.new(%({"speed":9.5})), rev_after + 1).should be_true
    hero[SpecReflectedStats].speed.should eq(9.5_f32)
    hero[SpecReflectedStats].hp.should eq(65)
  end

  it "iterates and patches reflected ECS resources and round-trips EntityHandle" do
    world = Garnet::World.new
    clock = world.add_resource(SpecMatchClock.new(elapsed: 12.5, round: 2))

    ids = [] of String
    world.each_resource do |slot|
      if info = slot.reflect_type_info?
        ids << info.id
      end
    end
    ids.should eq(["spec.match_clock"])

    slot = world.resource_slot?("spec.match_clock") || raise "missing slot"
    slot.reflect_apply_json(JSON::PullParser.new(%({"round":4}))).should be_true
    clock.round.should eq(4)
    clock.elapsed.should eq(12.5)

    bw = Garnet::Reflect::BinaryWriter.new
    slot.reflect_write_binary(bw, saved_only: true).should be_true
    clock.round = 0
    clock.elapsed = 0.0
    slot.reflect_apply_binary(Garnet::Reflect::BinaryReader.new(bw.to_slice)).should be_true
    clock.round.should eq(4)
    clock.elapsed.should eq(12.5)

    other = world.spawn
    stats = SpecReflectedStats.new(target: other.handle)
    restored = SpecReflectedStats.reflect_from_json(stats.reflect_to_json)
    restored.target.should eq(other.handle)
    restored.target.try(&.resolve?(world)).should eq(other)
  end

  it "compiles and plays PropertyClip tracks directly into ECS components and resources" do
    world = Garnet::World.new
    clock = world.add_resource(SpecMatchClock.new)
    hero = world.spawn(SpecReflectedStats.new(hp: 100, speed: 2.0_f32))

    registry = Garnet::Reflect::TypeRegistry.new
    registry.register(SpecReflectedStats)
    registry.register(SpecMatchClock)

    clip = Garnet::Animation::PropertyClip.new(
      "sprint",
      2.0,
      looping: false,
      tracks: [
        Garnet::Animation::PropertyTrack.new("spec.stats.speed", [
          Garnet::Animation::PropertyKeyframe.new(0.0, [2.0]),
          Garnet::Animation::PropertyKeyframe.new(2.0, [10.0]),
        ]),
        Garnet::Animation::PropertyTrack.new("resource:spec.match_clock.elapsed", [
          Garnet::Animation::PropertyKeyframe.new(0.0, [0.0]),
          Garnet::Animation::PropertyKeyframe.new(2.0, [20.0]),
        ]),
      ],
      events: [
        Garnet::Animation::ClipEvent.new(0.5, "footstep", "left"),
      ]
    )

    compiled = Garnet::CompiledPropertyClip.new(clip, registry)
    compiled.unresolved_paths.should be_empty
    compiled.tracks.size.should eq(2)

    player = Garnet::PropertyClipPlayer.new(compiled)
    player.advance(world, hero, 1.0)

    hero[SpecReflectedStats].speed.should be_close(6.0_f32, 1e-5_f32)
    clock.elapsed.should be_close(10.0, 1e-6)
    triggered = world.events(Garnet::ClipEventTriggered)
    triggered.size.should eq(1)
    triggered.first.event.name.should eq("footstep")
  end
end
