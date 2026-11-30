require "spec"
require "../../src/garnet-ecs/gameplay"

module GameplaySpec
  struct Transform < Garnet::Component
    getter x : Float32, y : Float32, scale : Float64, layer : Int32

    def initialize(@x = 0_f32, @y = 0_f32, @scale = 1.0, @layer = 0)
    end
  end

  record Tint, r : Float32, g : Float32 do
    def lerp(other : self, amount : Float32) : self
      Tint.new(r + (other.r - r) * amount, g + (other.g - g) * amount)
    end
  end

  struct Sprite < Garnet::Component
    getter tint : Tint

    def initialize(@tint = Tint.new(0, 0))
    end
  end

  record Ping, value : Int32

  # 1/10 s frames so arithmetic stays exact enough for specs.
  STEP = 0.1_f32

end

def frames(world : Garnet::World, count : Int32, seconds : Float32 = GameplaySpec::STEP) : Nil
  count.times { world.frame(seconds) }
end
