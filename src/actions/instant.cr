require "../action"

abstract class Garnet::Actions::Instant < Garnet::Action
  getter? done : Bool = false

  def start
  end

  abstract def update(delta_time)

  def update_wrapped(delta_time)
    return if done?
    update(delta_time)
    @done = true
  end
end
