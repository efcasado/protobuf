defmodule Protobuf.DSL.DecoderTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias TestMsg.{
    EnumRepeatedUnpacked,
    Ext,
    Foo,
    Foo2,
    Link,
    Maps,
    Oneof,
    OneofProto3,
    Scalars,
    WithTransformModule
  }

  # Protobuf.DecoderTest covers what each kind of field decodes to. A generated decoder has to agree
  # with Protobuf.Decoder, which reads the fields it doesn't expect. A key with an extra byte is
  # valid but unexpected, so it tells whether the two agree about the same field.
  defmodule UnwrapValue do
    @behaviour Protobuf.TransformModule

    @impl true
    def encode(value, module), do: struct(module, value: value)

    @impl true
    def decode(message, _module), do: message.value
  end

  defmodule Wrapped do
    use Protobuf, syntax: :proto3

    field :value, 1, type: :bool

    def transform_module, do: UnwrapValue
  end

  defmodule Wrapping do
    use Protobuf, syntax: :proto3

    field :wrapped, 1, type: Wrapped
  end

  defmodule InvalidFieldNumbers do
    use Protobuf, syntax: :proto3

    field :zero, 0, type: :int32
    field :too_high, 0x20000000, type: :int32
    field :valid, 1, type: :int32
  end

  # What the generator makes of a oneof whose name starts with an underscore, before another one.
  defmodule UndeclaredOneof do
    use Protobuf, syntax: :proto3

    oneof :other, 1

    field :a, 1, type: :int32, oneof: 0
    field :b, 2, type: :int32, oneof: 1
  end

  describe "a field read by the generated decoder and by Protobuf.Decoder" do
    test "has the same value" do
      for {module, fnum, wire_type, value} <- sample_fields() do
        assert_same_result(
          module,
          field(fnum, wire_type, value),
          overlong(fnum, wire_type, value)
        )
      end
    end

    test "has the same value when it is on the wire twice" do
      for {module, fnum, wire_type, value} <- sample_fields(),
          {^module, other_fnum, other_wire_type, other} <- sample_fields() do
        other_field = field(other_fnum, other_wire_type, other)

        assert_same_result(
          module,
          other_field <> field(fnum, wire_type, value),
          other_field <> overlong(fnum, wire_type, value)
        )
      end
    end

    test "raises the same error when it is cut short" do
      for {module, fnum, wire_type, value} <- sample_fields(),
          size <- 0..(byte_size(value) - 1)//1 do
        value = binary_part(value, 0, size)

        assert_same_result(
          module,
          field(fnum, wire_type, value),
          overlong(fnum, wire_type, value)
        )
      end
    end
  end

  test "continues after a field it doesn't expect" do
    unknown = field(100, 0, <<1>>)
    group = field(99, 3, field(1, 0, <<5>>)) <> field(99, 4, <<>>)
    mismatched = field(3, 0, <<7>>)

    bin = <<8, 1>> <> unknown <> <<18, 1, "a">> <> mismatched <> group <> <<8, 2>>
    assert %Foo.Bar{a: 2, b: "a", __unknown_fields__: unknown_fields} = Foo.Bar.decode(bin)
    assert unknown_fields == [{100, 0, 1}, {3, 0, 7}]
  end

  test "keeps the order of repeated fields between other fields" do
    bin = <<64, 1, 8, 9, 66, 2, 2, 3, 80, 4, 64, 5>>
    assert %Foo{a: 9, g: [1, 2, 3, 5], i: [4]} = Foo.decode(bin)
  end

  test "limits the nesting depth" do
    link = Protobuf.encode(%Link{child: %Link{child: %Link{value: 1}}})

    assert %Link{} = Protobuf.decode(link, Link, max_nesting_depth: 2)

    assert_raise Protobuf.DecodeError, ~r/exceeds the maximum of 1/, fn ->
      Protobuf.decode(link, Link, max_nesting_depth: 1)
    end
  end

  test "transforms a message once" do
    assert WithTransformModule.decode(<<8, 42>>) == 42
    assert WithTransformModule.decode(<<8, 42, 24, 1>>) == 42
  end

  test "replaces a message that was transformed to false" do
    assert Wrapping.decode(<<10, 0, 10, 2, 8, 1>>).wrapped == true
  end

  test "rejects field numbers that aren't valid even if the schema has them" do
    assert InvalidFieldNumbers.decode(<<8, 1>>).valid == 1

    for bin <- [<<0, 1>>, <<0x80, 0x80, 0x80, 0x80, 0x10, 1>>] do
      assert_raise Protobuf.DecodeError, fn -> InvalidFieldNumbers.decode(bin) end
    end
  end

  test "decodes the other fields of a message with a oneof that isn't declared" do
    assert UndeclaredOneof.decode(<<16, 1>>).other == {:b, 1}
  end

  defp assert_same_result(module, expected_field, unexpected_field) do
    assert result(module, expected_field) == result(module, unexpected_field),
           "#{inspect(module)} decodes #{inspect(expected_field)} differently"
  end

  defp result(module, bin) do
    {:ok, module.decode(bin)}
  rescue
    error -> {:error, error.__struct__, Exception.message(error)}
  end

  defp field(fnum, wire_type, value), do: varint(fnum <<< 3 ||| wire_type) <> value

  defp overlong(fnum, wire_type, value) do
    key = varint(fnum <<< 3 ||| wire_type)
    last = :binary.last(key)
    binary_part(key, 0, byte_size(key) - 1) <> <<last ||| 128, 0>> <> value
  end

  defp varint(n), do: n |> Protobuf.Wire.Varint.encode() |> IO.iodata_to_binary()

  defp sample_fields do
    fields =
      for module <- [
            EnumRepeatedUnpacked,
            Ext.Foo1,
            Foo,
            Foo2,
            Link,
            Maps,
            Oneof,
            OneofProto3,
            Scalars
          ],
          {fnum, prop} <- module.__message_props__().field_props,
          value <- sample_values(prop),
          do: {module, fnum, prop.wire_type, value}

    packed =
      for {fnum, %{repeated?: true, wire_type: wire_type} = prop} when wire_type != 2 <-
            Scalars.__message_props__().field_props,
          values <- [[], sample_values(prop)],
          bin = IO.iodata_to_binary(values),
          do: {Scalars, fnum, 2, varint(byte_size(bin)) <> bin}

    fields ++ packed
  end

  defp sample_values(%{wire_type: 0}) do
    for n <- [0, 1, 300, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF], do: varint(n)
  end

  defp sample_values(%{wire_type: 1}), do: [<<0::64>>, <<1.5::64-float-little>>]
  defp sample_values(%{wire_type: 5}), do: [<<0::32>>, <<1.5::32-float-little>>]

  # Read as a message, "\b\a" and "\d\0" set the first field to 7 and the second to "".
  defp sample_values(%{wire_type: 2}), do: [<<0>>, <<2, 8, 7>>, <<2, 18, 0>>, <<1, 255>>]
end
