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
  #   * `__decode_message__(binary, depth, max_depth)` - decodes a whole message.
  #
  #   * `__decode_fields__(binary, message, depth, max_depth)` - decodes the remaining fields into
  #     `message`.
  #
  #   * `__decode_next__(binary, ..., message, depth, max_depth)` - does the same with the values of
  #     some fields as arguments, see `arguments/1`.
  #
  # Anything else that is valid on the wire (unknown fields, extensions, groups, a known field with
  # another wire type, or a key encoded in more bytes than it needs) goes through
  # `Protobuf.Decoder.decode_field/4`, which reads that one field and then calls
  # `__decode_fields__/4` again.
  #
  # Varints and lengths are read by one function per message, which then calls the clause of the
  # field that stores the value. This keeps the code generated for each field small. The heads match
  # on `<<rest::bits>>`, even where any term would do, so that the compiler can pass the binary along
  # without creating a sub-binary.

  import Bitwise, only: [bsl: 2, bor: 2]
  import Protobuf.Wire.Types

  alias Protobuf.{FieldProps, MessageProps}
  alias Protobuf.Wire.Varint

  # Replacing a value in a struct copies the struct. Messages with no more fields than this pass their
  # values as arguments until the message is complete, and larger ones only those of their repeated
  # fields, as passing many arguments costs more than the copies.
  @max_arguments 4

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
      @spec __decode_message__(binary(), non_neg_integer(), non_neg_integer()) :: term()
      def __decode_message__(bin, depth, max_depth) do
        __decode_fields__(bin, __struct__(), depth, max_depth)
      end

      @doc false
      @spec __decode_fields__(binary(), struct(), non_neg_integer(), non_neg_integer()) :: term()
      def __decode_fields__(
            <<bin::bits>>,
            %{unquote_splicing(argument_fields(props))} = message,
            depth,
            max_depth
          ) do
        __decode_next__(bin, unquote_splicing(state(props)), depth, max_depth)
      end

      defp __decode_next__(<<>>, unquote_splicing(state(props)), _depth, _max_depth) do
        __finish_decoding__(unquote_splicing(state(props)))
      end

      unquote_splicing(Enum.flat_map(fields, &quoted_key_clauses(&1, props)))

      defp __decode_next__(<<bin::bits>>, unquote_splicing(state(props)), depth, max_depth) do
        Protobuf.Decoder.decode_field(
          bin,
          unquote(quoted_message(argument_fields(props))),
          __message_props__(),
          depth,
          max_depth
        )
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

  ## Arguments

  # The fields, or oneofs, whose values are arguments.
  defp arguments(%MessageProps{field_props: field_props, oneof: oneofs} = props) do
    fields = for {_fnum, %FieldProps{oneof: nil, name_atom: name}} <- field_props, do: name
    oneofs = for {name, _number} <- oneofs, do: name
    names = Enum.uniq(fields ++ oneofs)

    if length(names) <= @max_arguments,
      do: names,
      else: Enum.take(props.repeated_fields, @max_arguments)
  end

  defp argument_fields(props), do: for(name <- arguments(props), do: {name, argument(name)})

  # The context keeps it apart from the other variables, whatever the name of the field.
  defp argument(name), do: Macro.var(:"field_#{name}", __MODULE__.Argument)

  # What is decoded so far: the arguments, and the message that holds every other field.
  defp state(props), do: Keyword.values(argument_fields(props)) ++ [quote(do: message)]

  defp quoted_message([]), do: quote(do: message)
  defp quoted_message(fields), do: quote(do: %{message | unquote_splicing(fields)})

  defp quoted_current(name, props) do
    if name in arguments(props), do: argument(name), else: quote(do: message.unquote(name))
  end

  # The state with another value for a field.
  defp quoted_put(name, value, props) do
    if name in arguments(props) do
      for current <- state(props), do: if(current == argument(name), do: value, else: current)
    else
      Keyword.values(argument_fields(props)) ++ [quoted_message([{name, value}])]
    end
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

  defp quoted_key_clause(fnum, wire_varint() = wire_type, _field, props) do
    quote do
      defp __decode_next__(
             <<unquote(key(fnum, wire_type)), rest::bits>>,
             unquote_splicing(state(props)),
             depth,
             max_depth
           ) do
        __decode_varint__(rest, unquote(fnum), unquote_splicing(state(props)), depth, max_depth)
      end
    end
  end

  defp quoted_key_clause(fnum, wire_delimited() = wire_type, _field, props) do
    quote do
      defp __decode_next__(
             <<unquote(key(fnum, wire_type)), rest::bits>>,
             unquote_splicing(state(props)),
             depth,
             max_depth
           ) do
        __decode_delimited__(
          rest,
          unquote(fnum),
          unquote_splicing(state(props)),
          depth,
          max_depth
        )
      end
    end
  end

  # A value that is cut short doesn't match, and Protobuf.Decoder raises the error for it.
  defp quoted_key_clause(fnum, wire_type, field, props) do
    bits = if wire_type == wire_32bits(), do: 32, else: 64

    quote do
      defp __decode_next__(
             <<unquote(key(fnum, wire_type)), value::bits-unquote(bits), rest::bits>>,
             unquote_splicing(state(props)),
             depth,
             max_depth
           ) do
        __decode_next__(rest, unquote_splicing(quoted_put_scalar(field, props)), depth, max_depth)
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

      Protobuf.Wire.Varint.defdecoderp __decode_varint__(
                                         field_number,
                                         unquote_splicing(state(props)),
                                         depth,
                                         max_depth
                                       ) do
        __put_varint__(
          var!(rest),
          field_number,
          var!(value),
          unquote_splicing(state(props)),
          depth,
          max_depth
        )
      end

      unquote_splicing(
        for field <- fields do
          quote do
            defp __put_varint__(
                   <<rest::bits>>,
                   unquote(field.fnum),
                   value,
                   unquote_splicing(state(props)),
                   depth,
                   max_depth
                 ) do
              __decode_next__(
                rest,
                unquote_splicing(quoted_put_scalar(field, props)),
                depth,
                max_depth
              )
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

      Protobuf.Wire.Varint.defdecoderp __decode_delimited__(
                                         field_number,
                                         unquote_splicing(state(props)),
                                         depth,
                                         max_depth
                                       ) do
        size = var!(value)

        case var!(rest) do
          <<value::bytes-size(^size), rest::bits>> ->
            __put_delimited__(
              rest,
              field_number,
              value,
              unquote_splicing(state(props)),
              depth,
              max_depth
            )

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
            defp __put_delimited__(
                   <<rest::bits>>,
                   unquote(field.fnum),
                   value,
                   unquote_splicing(state(props)),
                   depth,
                   max_depth
                 ) do
              __decode_next__(
                rest,
                unquote_splicing(quoted_put_delimited(field, props)),
                depth,
                max_depth
              )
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
  # These return the state with `value` stored in a field.

  defp quoted_put_delimited(%FieldProps{name_atom: name} = field, %MessageProps{} = props) do
    cond do
      packable?(field) ->
        quoted_put(name, quoted_shared(:decode_packed, field, props), props)

      field.map? ->
        quoted_put(name, quoted_shared(:decode_map_entry, field, props), props)

      field.embedded? ->
        quoted_put_embedded(field, props)

      true ->
        quoted_put_scalar(field, props)
    end
  end

  defp quoted_shared(function, field, props) do
    quote do
      Protobuf.Decoder.unquote(function)(
        value,
        unquote(quoted_current(field.name_atom, props)),
        unquote(Macro.escape(field)),
        depth,
        max_depth
      )
    end
  end

  defp quoted_put_embedded(%FieldProps{name_atom: name, type: type} = field, props) do
    decoded =
      quote do
        if depth < max_depth,
          do: unquote(type).__decode_message__(value, depth + 1, max_depth),
          else: Protobuf.Decoder.decode_embedded(value, unquote(type), depth, max_depth)
      end

    if field.repeated? do
      quoted_add(name, decoded, props)
    else
      {key, new} =
        if field.oneof, do: {oneof_name(field, props), {name, decoded}}, else: {name, decoded}

      merged =
        quote do
          Protobuf.Decoder.merge_embedded(
            unquote(quoted_current(key, props)),
            unquote(new),
            unquote(type)
          )
        end

      quoted_put(key, merged, props)
    end
  end

  defp quoted_put_scalar(%FieldProps{name_atom: name, type: type} = field, props) do
    decoded = quoted_decode(type)

    cond do
      field.repeated? -> quoted_add(name, decoded, props)
      field.oneof -> quoted_put(oneof_name(field, props), {name, decoded}, props)
      true -> quoted_put(name, decoded, props)
    end
  end

  # Lists are built in reverse.
  defp quoted_add(name, value, props),
    do:
      quoted_put(name, quote(do: [unquote(value) | unquote(quoted_current(name, props))]), props)

  # Varints are read as 64-bit unsigned integers, so these are already decoded.
  defp quoted_decode(type) when type in [:uint64, :bytes], do: quote(do: value)

  # Checked here because most strings are valid and a call for each of them takes longer.
  defp quoted_decode(:string) do
    quote do
      if is_binary(:unicode.characters_to_binary(value)),
        do: value,
        else: Protobuf.Wire.decode(:string, value)
    end
  end

  defp quoted_decode(type),
    do: quote(do: Protobuf.Wire.decode(unquote(Macro.escape(type)), value))

  defp oneof_name(%FieldProps{oneof: number}, %MessageProps{oneof: oneofs}) do
    {name, _number} = List.keyfind(oneofs, number, 1)
    name
  end

  ## Finishing

  # Lists are built in reverse, and most messages leave all of them empty.
  defp quoted_finish(%MessageProps{repeated_fields: repeated} = props, transform_module_ast) do
    {lists, values} =
      Enum.split_with(argument_fields(props), fn {name, _} -> name in repeated end)

    lists_in_message = [:__unknown_fields__ | repeated -- Keyword.keys(lists)]
    empty_in_message = for name <- lists_in_message, do: {name, []}

    reversed = for {name, list} <- lists, do: {name, quote(do: :lists.reverse(unquote(list)))}

    message =
      if transform_module_ast do
        quote(do: Protobuf.Decoder.transform_message(message, __MODULE__))
      else
        quote(do: message)
      end

    quote do
      unquote(if lists != [], do: quoted_finish_without_lists(props))

      defp __finish_decoding__(unquote_splicing(state(props))) do
        __finish_message__(unquote(quoted_message(values ++ reversed)))
      end

      unquote_splicing(quoted_check_required(props))

      defp __finish_message__(%{unquote_splicing(empty_in_message)} = message)
           when not is_map_key(message, :__pb_extensions__),
           do: unquote(message)

      defp __finish_message__(message) do
        message =
          message
          |> Protobuf.Decoder.reverse_repeated(unquote(lists_in_message))
          |> Protobuf.Decoder.reverse_repeated_extensions()

        unquote(message)
      end
    end
  end

  defp quoted_check_required(%MessageProps{check_required?: false}), do: []

  defp quoted_check_required(%MessageProps{field_props: field_props}) do
    for {_fnum, %FieldProps{required?: true, name_atom: name}} <- field_props do
      quote do
        defp __finish_message__(%{unquote(name) => nil}) do
          raise Protobuf.DecodeError,
            message: unquote("missing required field #{name}")
        end
      end
    end
  end

  defp quoted_finish_without_lists(%MessageProps{repeated_fields: repeated} = props) do
    arguments = argument_fields(props)
    heads = for {name, value} <- arguments, do: if(name in repeated, do: [], else: value)
    values = for {name, value} <- arguments, name not in repeated, do: {name, value}

    quote do
      defp __finish_decoding__(unquote_splicing(heads), message) do
        __finish_message__(unquote(quoted_message(values)))
      end
    end
  end
end
