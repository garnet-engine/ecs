require "garnet-jobs"
require "./plugin"
require "./world"

module Garnet
  # Installs a `Jobs` pool as the world's `World#jobs` and closes it with the
  # world when the plugin owns it.
  #
  # ```
  # world.add_plugin(Garnet::JobsPlugin.new(workers: 4)) # owned: closed with the world
  # world.add_plugin(Garnet::JobsPlugin.new(Garnet::Jobs.shared)) # shared: left open
  # ```
  #
  # Without this plugin, `World#jobs` returns `Jobs.shared`.
  class JobsPlugin
    include Plugin

    # Returns the installed pool.
    getter jobs : Jobs
    # Reports whether `#close` closes the pool.
    getter? owned : Bool

    # Creates and owns a pool with *workers* threads.
    def initialize(workers : Int32 = Jobs.default_worker_count)
      @jobs = Jobs.new(workers)
      @owned = true
    end

    # Installs an existing *jobs* pool, closing it on removal only if *owned*.
    def initialize(@jobs : Jobs, *, @owned : Bool = false)
    end

    def build(world : World) : Nil
      world.jobs = @jobs
    end

    def close(world : World) : Nil
      world.remove_resource(Jobs) if world.resource?(Jobs).same?(@jobs)
      @jobs.close if @owned
    end
  end
end
