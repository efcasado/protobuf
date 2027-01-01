defmodule Protobuf.DSL.PresenceOptionsTest do
  use ExUnit.Case, async: true

  defmodule Color do
    use Protobuf, enum: true, syntax: :proto2

    field :RED, 0
    field :BLUE, 1
  end

  defmodule Id do
    use Protobuf, syntax: :proto2, explicit_presence: true, check_required: true

    field :ledger, 1, required: true, type: :uint64
    field :batch, 2, optional: true, type: :int32, default: -1
  end

  defmodule Entry do
    use Protobuf, map: true, syntax: :proto2, explicit_presence: true

    field :key, 1, optional: true, type: :string
    field :value, 2, optional: true, type: :int32
  end

  defmodule Message do
    use Protobuf, syntax: :proto2, explicit_presence: true, check_required: true

    oneof :choice, 0

    field :id, 1, required: true, type: Id
    field :count, 2, optional: true, type: :int32, default: 1
    field :color, 3, optional: true, type: Color, default: :RED, enum: true
    field :plain, 4, optional: true, type: :bool
    field :list, 5, repeated: true, type: :int32
    field :entries, 6, repeated: true, type: Entry, map: true
    field :number, 7, optional: true, type: :int32, oneof: 0
  end

  defmodule Implicit do
    use Protobuf, syntax: :proto2

    field :id, 1, required: true, type: Id
    field :count, 2, optional: true, type: :int32, default: 1
  end

  describe "explicit_presence: true" do
    test "leaves singular fields that aren't set nil" do
      assert %Message{id: nil, count: nil, color: nil, plain: nil, choice: nil} = %Message{}
      assert %Message{list: [], entries: %{}} = %Message{}

      assert Message.decode(Message.encode(%Message{id: id()})) == %Message{id: id()}
    end

    test "encodes and decodes a field that is set to its default" do
      message = %Message{id: id(-1), count: 1, color: :RED, plain: false}

      assert <<10, 13, 8, 7, 16, _batch::binary-10, 16, 1, 24, 0, 32, 0>> =
               Message.encode(message)

      assert Message.decode(Message.encode(message)) == message
    end

    test "keeps the earlier value when a message on the wire twice sets it once" do
      first = Message.encode(%Message{id: id(3)})
      second = Message.encode(%Message{id: id()})

      assert Message.decode(first <> second).id == %Id{ledger: 7, batch: 3}
    end

    test "decodes a map entry without its key or value" do
      assert Message.decode(Message.encode(%Message{id: id()}) <> <<50, 0>>).entries == %{"" => 0}
    end

    test "tells a field that is set to its default from one that is not set" do
      assert Protobuf.field_presence(%Message{count: 1}, :count) == :present
      assert Protobuf.field_presence(%Message{}, :count) == :not_present
      assert Protobuf.field_presence(%Message{}, :list) == :maybe
      assert Protobuf.field_presence(%Implicit{count: 1}, :count) == :maybe
    end
  end

  test "field_default/2 returns the declared default" do
    assert Protobuf.field_default(Message, :count) == 1
    assert Protobuf.field_default(Message, :color) == :RED
    assert Protobuf.field_default(Message, :plain) == nil
    assert Protobuf.field_default(Implicit, :count) == 1
  end

  describe "check_required: true" do
    test "raises when a required field is missing" do
      assert_raise Protobuf.DecodeError, ~r/missing required field id/, fn ->
        Message.decode(<<16, 1>>)
      end
    end

    test "raises when a nested message misses a required field" do
      assert_raise Protobuf.DecodeError, ~r/missing required field ledger/, fn ->
        Message.decode(<<10, 0>>)
      end
    end

    test "is off by default" do
      assert Implicit.decode(<<>>) == %Implicit{id: nil, count: 1}
    end
  end

  defp id(batch \\ nil), do: %Id{ledger: 7, batch: batch}
end
