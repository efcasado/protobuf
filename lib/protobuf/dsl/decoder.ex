defmodule Protobuf.DSL.Decoder do
  @moduledoc false

  # Compile-time generation of specialized decoders.
  #
  # `Protobuf.Decoder` looks up the props of every field it reads. The schema is known when
  # `use Protobuf` expands, so the generated functions match the keys of a message's fields as
  # literals instead, and know what to do with each value.
  #
  # Each message module gets:
  #
  #   * `__decode_message__(binary, nesting)` - decodes a whole message.
  #
  #   * `__decode_fields__(binary, message, nesting)` - decodes the remaining fields into `message`.
  #
  # Anything else that is valid on the wire (unknown fields, extensions, groups, a known field with
  # another wire type, or a key encoded in more bytes than it needs) goes through
  # `Protobuf.Decoder.decode_field/4`, which reads that one field and then calls
  # `__decode_fields__/3` again.
  #
  # Varints and lengths are read by one function per message, which then calls the clause of the
  # field that stores the value. This keeps the code generated for each field small. The heads match
  # on `<<rest::bits>>`, even where any term would do, so that the compiler can pass the binary along
  # without creating a sub-binary.

  import Bitwise, only: [bsl: 2, bor: 2]
  import Protobuf.Wire.Types

  alias Protobuf.{FieldProps, MessageProps}
  alias Protobuf.Wire.Varint

  @spec quoted_decode_functions(MessageProps.t(), Macro.t() | nil) :: Macro.t() | nil
  def quoted_decode_functions(%MessageProps{enum?: true}, _transform_module_ast), do: nil

  def quoted_decode_functions(%MessageProps{} = props, transform_module_ast) do
    fields =
      for fnum <- props.ordered_tags,
          field = Map.fetch!(props.field_props, fnum),
          expected?(field, props),
          do: field

    quote do
      @doc false
      @spec __decode_message__(binary(), Protobuf.Decoder.nesting()) :: term()
      def __decode_message__(bin, nesting) do
        __decode_fields__(bin, __struct__(), nesting)
      end

      @doc false
      @spec __decode_fields__(binary(), struct(), Protobuf.Decoder.nesting()) :: term()
      def __decode_fields__(<<>>, message, _nesting), do: __finish_decoding__(message)

      unquote_splicing(Enum.flat_map(fields, &quoted_key_clauses(&1, props)))

      def __decode_fields__(<<bin::bits>>, message, nesting) do
        Protobuf.Decoder.decode_field(bin, message, __message_props__(), nesting)
      end

      unquote(
        quoted_varint_functions(Enum.filter(fields, &(&1.wire_type == wire_varint())), props)
      )

      unquote(quoted_delimited_functions(Enum.filter(fields, &delimited?/1), props))
      unquote(quoted_finish(props, transform_module_ast))
    end
  end

  # `Protobuf.Decoder` raises for a field number that isn't valid, and for a oneof the generator left
  # out because its name starts with an underscore.
  defp expected?(%FieldProps{fnum: fnum, oneof: oneof}, %MessageProps{oneof: oneofs}) do
    fnum in 1..0x1FFFFFFF and (is_nil(oneof) or List.keymember?(oneofs, oneof, 1))
  end

  ## Keys

  defp quoted_key_clauses(%FieldProps{fnum: fnum, wire_type: wire_type} = field, props) do
    packed =
      if packable?(field) do
        [quoted_key_clause(fnum, wire_delimited(), field, props)]
      else
        []
      end

    [quoted_key_clause(fnum, wire_type, field, props) | packed]
  end

  defp quoted_key_clause(fnum, wire_varint() = wire_type, _field, _props) do
    quote do
      def __decode_fields__(<<unquote(key(fnum, wire_type)), rest::bits>>, message, nesting) do
        __decode_varint__(rest, unquote(fnum), message, nesting)
      end
    end
  end

  defp quoted_key_clause(fnum, wire_delimited() = wire_type, _field, _props) do
    quote do
      def __decode_fields__(<<unquote(key(fnum, wire_type)), rest::bits>>, message, nesting) do
        __decode_delimited__(rest, unquote(fnum), message, nesting)
      end
    end
  end

  # A value that is cut short doesn't match, and Protobuf.Decoder raises the error for it.
  defp quoted_key_clause(fnum, wire_type, field, props) do
    bits = if wire_type == wire_32bits(), do: 32, else: 64

    quote do
      def __decode_fields__(
            <<unquote(key(fnum, wire_type)), value::bits-unquote(bits), rest::bits>>,
            message,
            nesting
          ) do
        __decode_fields__(rest, unquote(quoted_put_scalar(field, props)), nesting)
      end
    end
  end

  # The bytes are spelled out so that the compiler can select the clause by the first one.
  defp key(fnum, wire_type) do
    key = fnum |> bsl(3) |> bor(wire_type) |> Varint.encode() |> IO.iodata_to_binary()
    {:<<>>, [], :binary.bin_to_list(key)}
  end

  ## Varints

  defp quoted_varint_functions([], _props), do: nil

  defp quoted_varint_functions(fields, props) do
    quote do
      require Protobuf.Wire.Varint

      Protobuf.Wire.Varint.defdecoderp __decode_varint__(field_number, message, nesting) do
        __put_varint__(var!(rest), field_number, var!(value), message, nesting)
      end

      unquote_splicing(
        for field <- fields do
          quote do
            defp __put_varint__(<<rest::bits>>, unquote(field.fnum), value, message, nesting) do
              __decode_fields__(rest, unquote(quoted_put_scalar(field, props)), nesting)
            end
          end
        end
      )
    end
  end

  ## Lengths

  defp quoted_delimited_functions([], _props), do: nil

  defp quoted_delimited_functions(fields, props) do
    quote do
      require Protobuf.Wire.Varint

      Protobuf.Wire.Varint.defdecoderp __decode_delimited__(field_number, message, nesting) do
        size = var!(value)

        case var!(rest) do
          <<value::bytes-size(^size), rest::bits>> ->
            __put_delimited__(rest, field_number, value, message, nesting)

          rest ->
            Protobuf.Decoder.raise_insufficient_data(
              rest,
              size,
              field_number,
              __message_props__()
            )
        end
      end

      unquote_splicing(
        for field <- fields do
          quote do
            defp __put_delimited__(<<rest::bits>>, unquote(field.fnum), value, message, nesting) do
              __decode_fields__(rest, unquote(quoted_put_delimited(field, props)), nesting)
            end
          end
        end
      )
    end
  end

  defp delimited?(%FieldProps{} = field) do
    field.wire_type == wire_delimited() or packable?(field)
  end

  # Repeated numbers can be packed regardless of whether the schema says so. See:
  # https://protobuf.dev/programming-guides/encoding/#packed
  defp packable?(%FieldProps{repeated?: repeated?, wire_type: wire_type}) do
    repeated? and wire_type != wire_delimited()
  end

  ## Values
  #
  # These return the expression that stores `value` in `message`.

  defp quoted_put_delimited(%FieldProps{name_atom: name} = field, %MessageProps{} = props) do
    cond do
      packable?(field) ->
        quoted_put(name, quoted_shared(:decode_packed, name, field))

      field.map? ->
        quoted_put(name, quoted_shared(:decode_map_entry, name, field))

      field.embedded? ->
        quoted_put_embedded(field, props)

      true ->
        quoted_put_scalar(field, props)
    end
  end

  defp quoted_shared(function, name, field) do
    quote do
      Protobuf.Decoder.unquote(function)(
        value,
        message.unquote(name),
        unquote(Macro.escape(field)),
        nesting
      )
    end
  end

  defp quoted_put_embedded(%FieldProps{name_atom: name, type: type} = field, props) do
    decoded = quote(do: Protobuf.Decoder.decode_embedded(value, unquote(type), nesting))

    cond do
      field.repeated? ->
        quoted_put(name, quote(do: [unquote(decoded) | message.unquote(name)]))

      field.oneof ->
        oneof = oneof_name(field, props)

        quoted_put(
          oneof,
          quote do
            Protobuf.Decoder.merge_embedded(
              message.unquote(oneof),
              {unquote(name), unquote(decoded)},
              unquote(type)
            )
          end
        )

      true ->
        quoted_put(
          name,
          quote do
            Protobuf.Decoder.merge_embedded(
              message.unquote(name),
              unquote(decoded),
              unquote(type)
            )
          end
        )
    end
  end

  defp quoted_put_scalar(%FieldProps{name_atom: name, type: type} = field, props) do
    decoded = quoted_decode(type)

    cond do
      field.repeated? -> quoted_put(name, quote(do: [unquote(decoded) | message.unquote(name)]))
      field.oneof -> quoted_put(oneof_name(field, props), {name, decoded})
      true -> quoted_put(name, decoded)
    end
  end

  # Varints are read as 64-bit unsigned integers, so these are already decoded.
  defp quoted_decode(type) when type in [:uint64, :bytes], do: quote(do: value)

  defp quoted_decode(type),
    do: quote(do: Protobuf.Wire.decode(unquote(Macro.escape(type)), value))

  defp quoted_put(name, value), do: quote(do: %{message | unquote(name) => unquote(value)})

  defp oneof_name(%FieldProps{oneof: number}, %MessageProps{oneof: oneofs}) do
    {name, _number} = List.keyfind(oneofs, number, 1)
    name
  end

  ## Finishing

  # Lists are built in reverse. Most messages leave all of them empty, which one match can tell.
  defp quoted_finish(%MessageProps{} = props, transform_module_ast) do
    lists = [:__unknown_fields__ | props.repeated_fields]
    empty = for name <- lists, do: {name, []}

    message =
      if transform_module_ast do
        quote(do: Protobuf.Decoder.transform_message(message, __MODULE__))
      else
        quote(do: message)
      end

    quote do
      defp __finish_decoding__(%{unquote_splicing(empty)} = message)
           when not is_map_key(message, :__pb_extensions__),
           do: unquote(message)

      defp __finish_decoding__(message) do
        message =
          message
          |> Protobuf.Decoder.reverse_repeated(unquote(lists))
          |> Protobuf.Decoder.reverse_repeated_extensions()

        unquote(message)
      end
    end
  end
end
