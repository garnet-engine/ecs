require "./instant"

class Garnet::Actions::Kill < Garnet::Actions::Instant
  def initialize(@entity : Entity)
    super()
  end

  def update(delta_time)
    @entity.kill!
  end
end
