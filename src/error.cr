# Base class for every error raised by Garnet shards.
#
# Each shard raises its own `Error` subclass (for example
# `Garnet::Physics::Error`), so `rescue Garnet::Error` catches any engine
# failure. `ArgumentError` stays reserved for invalid arguments. Shards that
# do not depend on one another each reopen this class with this same
# declaration, so whichever loads first defines it.
class Garnet::Error < Exception
end
