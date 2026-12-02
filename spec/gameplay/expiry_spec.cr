require "./spec_helper"

include GameplaySpec

module ExpirySpec
  struct Stunned < Garnet::Component
  end

  struct Shielded < Garnet::Component
  end
end

describe Garnet::Expiry do
  it "removes components after their duration, each on its own countdown" do
    world = Garnet::World.new
    hero = world.spawn(ExpirySpec::Stunned.new, ExpirySpec::Shielded.new)
    hero.expire(ExpirySpec::Stunned, after: 200.milliseconds)
    hero.expire(ExpirySpec::Shielded, after: 400.milliseconds)
    expired = [] of String
    world.on_event(Garnet::ComponentExpired) { |event| expired << event.type if event.entity == hero }

    frames(world, 1)
    hero[Garnet::Expiry].progress(ExpirySpec::Stunned).try(&.round(6)).should eq(0.5)
    hero[Garnet::Expiry].remaining(ExpirySpec::Shielded).try(&.total_milliseconds.round).should eq(300)
    frames(world, 1)
    hero[ExpirySpec::Stunned]?.should be_nil
    hero[ExpirySpec::Shielded]?.should_not be_nil
    expired.should eq([ExpirySpec::Stunned.name])
    hero[Garnet::Expiry].expires?(ExpirySpec::Stunned).should be_false

    # Expiring again restarts the countdown.
    frames(world, 1)
    hero.expire(ExpirySpec::Shielded, after: 300.milliseconds)
    frames(world, 2)
    hero[ExpirySpec::Shielded]?.should_not be_nil
    frames(world, 1)
    hero[ExpirySpec::Shielded]?.should be_nil
    hero[Garnet::Expiry]?.should be_nil
  end

  it "drops entries for components removed some other way, and runs on its clock" do
    world = Garnet::World.new
    hero = world.spawn(ExpirySpec::Stunned.new, ExpirySpec::Shielded.new)
    hero.expire(ExpirySpec::Stunned, after: 1.second)
    hero.expire(ExpirySpec::Shielded, after: 200.milliseconds, clock: :real)
    world.remove(hero, ExpirySpec::Stunned)
    world.game_time.pause
    frames(world, 1)
    hero[Garnet::Expiry].expires?(ExpirySpec::Stunned).should be_false
    hero[Garnet::Expiry].progress(ExpirySpec::Shielded).should_not eq(0.0) # real time runs while paused
    expect_raises(ArgumentError) { hero.expire(ExpirySpec::Shielded, after: 1.second, clock: :manual) }
  end
end
