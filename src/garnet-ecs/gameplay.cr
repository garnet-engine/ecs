# Gameplay helpers for `Garnet::World`: a scalable game clock, timers,
# cooldowns, lifetimes, component tweens and scripted sequences.
#
# ```
# require "garnet-ecs/gameplay"
#
# world.after(2.seconds) { |w| w.emit(SpawnWave.new) }
# entity.tween(Transform, to: {x: 100, scale_x: 2}, over: 300.milliseconds, ease: :out_cubic)
# world.script do |s|
#   s.wait 1.second
#   s.call { |w| w.emit(ShowTitle.new) }
# end
# ```
#
# The first use installs the `Garnet::Gameplay` plugin, which owns the systems
# that advance everything on the world clock.
require "../garnet-ecs"
require "garnet-animation"
require "./gameplay/clock"
require "./gameplay/timers"
require "./gameplay/keyed_timers"
require "./gameplay/tween"
require "./gameplay/property_clip_player"
require "./gameplay/script"
require "./gameplay/plugin"
