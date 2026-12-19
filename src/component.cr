require "./entity"

# Value data stored on an entity, one value per concrete type.
#
# Components are structs, so reading one returns a copy. Change a component
# with `Entity#mut` (or a `Mut(T)` query parameter), with `#copy_with`, or by
# writing a replacement with `Entity#<<`. Declaring a setter on a component is
# a compile error because it could only ever modify a discarded copy.
abstract struct Garnet::Component
  abstract def install(world : Garnet::World, entity : Garnet::Entity)

  # :nodoc:
  def self.coerce(value : Number, type : Float32.class) : Float32
    value.to_f32
  end

  # :nodoc:
  def self.coerce(value : Number, type : Float64.class) : Float64
    value.to_f64
  end

  # :nodoc:
  def self.coerce(value : Int, type : Int32.class) : Int32
    value.to_i32
  end

  # :nodoc:
  def self.coerce(value : Int, type : Int64.class) : Int64
    value.to_i64
  end

  # :nodoc:
  def self.coerce(value, type)
    value
  end

  macro inherited
    def self.to_sym
      :{{ @type.name.id.stringify.camelcase.gsub(/:/, "_").id }}
    end

    def install(world : ::Garnet::World, entity : ::Garnet::Entity)
      world.set(entity, self, file: nil, line: nil)
    end

    # Returns a copy with the named fields replaced. Numbers convert to the
    # field's float or integer type. Constructor validation does not rerun.
    def copy_with(**fields : **T) forall T
      copy = self
      copy.__garnet_assign(**fields)
      copy
    end

    # :nodoc:
    def __garnet_assign(**fields : **T) forall T
      \{% for key in T.keys %}
        \{% unless @type.instance_vars.any? { |ivar| ivar.name.stringify == key.stringify } %}
          \{% raise "#{@type} has no field named #{key}" %}
        \{% end %}
        @\{{key.id}} = ::Garnet::Component.coerce(fields[\{{key.symbolize}}], typeof(@\{{key.id}}))
      \{% end %}
      self
    end

    macro finished
      \{% for method in @type.methods %}
        \{% if method.name.ends_with?("=") && !%w(== != === <= >= =~).includes?(method.name.stringify) %}
          \{% raise "#{@type}##{method.name} would only change a copy of the component. Use `entity.mut(#{@type}).#{method.name[0..-2].id} = value`, a `Mut(#{@type})` query parameter, or `copy_with`." %}
        \{% end %}
      \{% end %}
    end
  end
end

# Names an entity for debugging, inspection and editor tooling.
struct Garnet::Name < Garnet::Component
  getter value : String

  def initialize(@value : String)
  end

  def to_s(io : IO) : Nil
    io << @value
  end
end
