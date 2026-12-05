require "garnet-reflect"

module Garnet::Reflect
  module Codec
    def self.kind(type : Garnet::EntityHandle.class) : FieldKind
      FieldKind::Entity
    end

    def self.write_binary(writer : BinaryWriter, value : Garnet::EntityHandle, quant : Quantization? = nil) : Nil
      writer.write_u64(value.world_id)
      writer.write_varint(value.slot.to_i64)
      writer.write_varuint(value.generation)
    end

    def self.read_binary(reader : BinaryReader, type : Garnet::EntityHandle.class, quant : Quantization? = nil) : Garnet::EntityHandle
      world_id = reader.read_u64
      slot = reader.read_varint.to_i32
      generation = reader.read_varuint
      Garnet::EntityHandle.new(world_id, slot, generation)
    end

    def self.write_json(builder : JSON::Builder, value : Garnet::EntityHandle) : Nil
      builder.object do
        builder.field("world_id", value.world_id)
        builder.field("slot", value.slot)
        builder.field("generation", value.generation)
      end
    end

    def self.read_json(parser : JSON::PullParser, type : Garnet::EntityHandle.class) : Garnet::EntityHandle
      world_id = 0_u64
      slot = 0
      generation = 0_u64
      parser.read_object do |key|
        case key
        when "world_id"   then world_id = parser.read_int.to_u64
        when "slot"       then slot = parser.read_int.to_i32
        when "generation" then generation = parser.read_int.to_u64
        else                   parser.skip
        end
      end
      Garnet::EntityHandle.new(world_id, slot, generation)
    end
  end
end
