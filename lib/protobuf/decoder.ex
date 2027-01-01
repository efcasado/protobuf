defmodule Protobuf.Decoder do
  @moduledoc false

  # Messages are decoded by the functions `Protobuf.DSL.Decoder` generates in their modules. This
  # module starts them, reads the fields they don't expect (see `decode_field/4`), and holds what
  # they share.

  import Bitwise, only: [bsr: 2, bsl: 2, band: 2]
  import Protobuf.{Wire.Types, Wire.Varint}

  alias Protobuf.{DecodeError, FieldProps, MessageProps, Wire}

  @compile {:inline,
            dispatch_field: 6,
            skip_varint: 6,
            skip_delimited: 6,
            reverse_repeated: 2,
            field_key: 2}

  # The reference Protobuf implementations (C++, Java, ...) cap the nesting depth of embedded
  # messages at 100 to keep a deeply-nested message (such as a self-referential schema like
  # `message Tree { Tree child = 1; }`) from driving unbounded recursion and exhausting the
  # decoder's memory/CPU. We match that default; it can be overridden per call via the
  # `:max_nesting_depth` option to decode/3.
  @default_max_nesting_depth 100

  # How deep the message being decoded is nested, from 0, and the limit. They are two arguments
  # rather than a tuple because decoding is measurably faster without one.
  @typep depth() :: non_neg_integer()

  @spec decode(binary(), module(), keyword()) :: term()
  def decode(bin, module, []) when is_binary(bin) and is_atom(module) do
    module.__decode_message__(bin, _depth = 0, @default_max_nesting_depth)
  end

  def decode(bin, module, opts) when is_binary(bin) and is_atom(module) and is_list(opts) do
    max_nesting_depth = Keyword.get(opts, :max_nesting_depth, @default_max_nesting_depth)
    module.__decode_message__(bin, _depth = 0, max_nesting_depth)
  end

  @doc false
  @spec transform_message(struct(), module()) :: term()
  def transform_message(message, module) do
    if transform_module = module.transform_module() do
      transform_module.decode(message, module)
    else
      message
    end
  end

  # No generated decoder expects a group, so there is no need to go back to it for one.
  defp decode_rest(
         <<_::5, wire_start_group()::3, _::bits>> = rest,
         %module{} = message,
         depth,
         max_depth
       ) do
    decode_field(rest, message, module.__message_props__(), depth, max_depth)
  end

  defp decode_rest(<<rest::bits>>, %module{} = message, depth, max_depth) do
    module.__decode_fields__(rest, message, depth, max_depth)
  end

  # Decodes one field of any kind, and then the rest of the message with its generated decoder.
  #
  # From the docs:
  # "Each key in the streamed message is a varint with the value
  # (field_number << 3) | wire_type, in other words, the last three bits of
  # the number store the wire type."
  #
  # Since the field number is at most 2^29 - 1, a valid tag fits in an unsigned 32-bit integer,
  # whose varint encoding is at most 5 bytes long (and whose 5th byte can carry only 4 significant
  # bits). We decode the tag with dedicated clauses that enforce this so that malformed tags are
  # rejected (as required by the conformance suite): a field number that is too high produces a
  # tag value larger than 2^32 - 1, and an overlong varint uses more than 5 bytes. Anything that
  # doesn't match one of these clauses falls through to the catch-all that raises.
  @doc false
  @spec decode_field(binary(), struct(), MessageProps.t(), depth(), depth()) :: term()
  def decode_field(<<0::1, x0::7, rest::bits>>, message, props, depth, max_depth) do
    dispatch_field(x0, rest, message, props, depth, max_depth)
  end

  def decode_field(<<1::1, x0::7, 0::1, x1::7, rest::bits>>, message, props, depth, max_depth) do
    dispatch_field(x0 + bsl(x1, 7), rest, message, props, depth, max_depth)
  end

  def decode_field(
        <<1::1, x0::7, 1::1, x1::7, 0::1, x2::7, rest::bits>>,
        message,
        props,
        depth,
        max_depth
      ) do
    dispatch_field(x0 + bsl(x1, 7) + bsl(x2, 14), rest, message, props, depth, max_depth)
  end

  def decode_field(
        <<1::1, x0::7, 1::1, x1::7, 1::1, x2::7, 0::1, x3::7, rest::bits>>,
        message,
        props,
        depth,
        max_depth
      ) do
    dispatch_field(
      x0 + bsl(x1, 7) + bsl(x2, 14) + bsl(x3, 21),
      rest,
      message,
      props,
      depth,
      max_depth
    )
  end

  def decode_field(
        <<1::1, x0::7, 1::1, x1::7, 1::1, x2::7, 1::1, x3::7, 0::1, x4::7, rest::bits>>,
        message,
        props,
        depth,
        max_depth
      )
      when x4 <= 0x0F do
    dispatch_field(
      x0 + bsl(x1, 7) + bsl(x2, 14) + bsl(x3, 21) + bsl(x4, 28),
      rest,
      message,
      props,
      depth,
      max_depth
    )
  end

  def decode_field(<<_::bits>>, _message, _props, _depth, _max_depth) do
    raise Protobuf.DecodeError, message: "cannot decode binary data: invalid field tag"
  end

  defp dispatch_field(tag, rest, message, props, depth, max_depth) do
    field_number = bsr(tag, 3)
    wire_type = band(tag, 0b00000111)

    if field_number != 0 do
      handle_field(rest, field_number, wire_type, message, props, depth, max_depth)
    else
      raise Protobuf.DecodeError, message: "invalid field number 0 when decoding binary data"
    end
  end

  defp handle_field(
         <<bin::bits>>,
         field_number,
         wire_start_group(),
         message,
         props,
         depth,
         max_depth
       ) do
    skip_field(bin, message, props, [field_number], depth, max_depth)
  end

  defp handle_field(
         <<_bin::bits>>,
         closing,
         wire_end_group(),
         _message,
         _props,
         _depth,
         _max_depth
       ) do
    msg = "closing group #{inspect(closing)} but no groups are open"
    raise Protobuf.DecodeError, message: msg
  end

  defp handle_field(<<bin::bits>>, field_number, wire_varint(), message, props, depth, max_depth) do
    decode_varint(bin, field_number, message, props, depth, max_depth)
  end

  defp handle_field(
         <<bin::bits>>,
         field_number,
         wire_delimited(),
         message,
         props,
         depth,
         max_depth
       ) do
    decode_delimited(bin, field_number, message, props, depth, max_depth)
  end

  defp handle_field(<<bin::bits>>, field_number, wire_32bits(), message, props, depth, max_depth) do
    case bin do
      <<value::bits-32, rest::bits>> ->
        handle_value(rest, field_number, wire_32bits(), value, message, props, depth, max_depth)

      _ ->
        raise_insufficient_data(bin, 4, field_number, props)
    end
  end

  defp handle_field(<<bin::bits>>, field_number, wire_64bits(), message, props, depth, max_depth) do
    case bin do
      <<value::bits-64, rest::bits>> ->
        handle_value(rest, field_number, wire_64bits(), value, message, props, depth, max_depth)

      _ ->
        raise_insufficient_data(bin, 8, field_number, props)
    end
  end

  defp handle_field(_bin, _field_number, wire_type, _message, _props, _depth, _max_depth) do
    raise Protobuf.DecodeError,
      message: "cannot decode binary data, unknown wire type: #{inspect(wire_type)}"
  end

  defdecoderp skip_field(message, props, groups, depth, max_depth) do
    field_number = bsr(value, 3)
    wire_type = band(value, 7)

    case wire_type do
      wire_start_group() ->
        skip_field(rest, message, props, [field_number | groups], depth, max_depth)

      wire_end_group() ->
        case groups do
          [^field_number] ->
            decode_rest(rest, message, depth, max_depth)

          [^field_number | groups] ->
            skip_field(rest, message, props, groups, depth, max_depth)

          [group | _] ->
            msg = "closing group #{inspect(field_number)} but group #{inspect(group)} is open"
            raise Protobuf.DecodeError, message: msg
        end

      wire_varint() ->
        skip_varint(rest, message, props, groups, depth, max_depth)

      wire_delimited() ->
        skip_delimited(rest, message, props, groups, depth, max_depth)

      wire_32bits() ->
        rest |> skip_bits(32) |> skip_field(message, props, groups, depth, max_depth)

      wire_64bits() ->
        rest |> skip_bits(64) |> skip_field(message, props, groups, depth, max_depth)

      wire_type ->
        message =
          case props.field_props do
            %{^field_number => %FieldProps{wire_type: expected, name: field}} ->
              "field #{field}: got #{wire_type}, expected #{expected}"

            _ ->
              "field_number #{field_number}: got #{wire_type}"
          end

        raise DecodeError, message: "invalid wire_type for skipped " <> message
    end
  end

  defdecoderp skip_varint(message, props, groups, depth, max_depth) do
    _ = value
    skip_field(rest, message, props, groups, depth, max_depth)
  end

  defdecoderp skip_delimited(message, props, groups, depth, max_depth) do
    rest |> skip_bits(value * 8) |> skip_field(message, props, groups, depth, max_depth)
  end

  defp skip_bits(binary, length) do
    case binary do
      <<_::bits-size(^length), rest::bits>> -> rest
      _ -> raise DecodeError, message: "insufficient data for skipping #{length} bits"
    end
  end

  defdecoderp decode_varint(field_number, message, props, depth, max_depth) do
    handle_value(rest, field_number, wire_varint(), value, message, props, depth, max_depth)
  end

  defdecoderp decode_delimited(field_number, message, props, depth, max_depth) do
    bytes_remaining = byte_size(rest)

    if value <= bytes_remaining do
      <<bytes::bytes-size(^value), rest::bits>> = rest
      handle_value(rest, field_number, wire_delimited(), bytes, message, props, depth, max_depth)
    else
      raise_insufficient_data(rest, value, field_number, props)
    end
  end

  @doc false
  @spec raise_insufficient_data(binary(), non_neg_integer(), pos_integer(), MessageProps.t()) ::
          no_return()
  def raise_insufficient_data(bin, expected_bytes, field_number, props) do
    field =
      case props.field_props do
        %{^field_number => %{name_atom: field_name}} -> "field #{field_name}"
        _ -> "field_number #{field_number}"
      end

    msg =
      "insufficient data decoding #{field}, " <>
        "expected #{inspect(bin)} to be at least #{expected_bytes} bytes"

    raise Protobuf.DecodeError, message: msg
  end

  defp handle_value(
         <<rest::bits>>,
         field_number,
         wire_type,
         value,
         message,
         props,
         depth,
         max_depth
       ) do
    case props.field_props do
      %{^field_number => %FieldProps{wire_type: ^wire_type} = prop} ->
        key = field_key(prop, props)

        new_message =
          update_in_message(message, key, value, &value_for_field/5, prop, depth, max_depth)

        decode_rest(rest, new_message, depth, max_depth)

      # Repeated fields of primitive numeric types can be "packed" (encoded as wire_delimited()
      # one after the other) regardless of whether the schema marks them as packed?: true or
      # false. Non-numeric repeated fields (strings, bytes, embedded messages) have
      # wire_type == wire_delimited(), so they are already handled by the clause above. See:
      # https://protobuf.dev/programming-guides/encoding/#packed
      %{^field_number => %FieldProps{repeated?: true, name_atom: name_atom} = prop}
      when wire_type == wire_delimited() ->
        new_message =
          update_in_message(message, name_atom, value, &decode_packed/5, prop, depth, max_depth)

        decode_rest(rest, new_message, depth, max_depth)

      # Known fields whose wire type doesn't match the schema are kept as unknown fields
      # (matching C++, Java, Go, and upb) without looking up extensions.
      %{^field_number => _} ->
        %{__unknown_fields__: unknown_fields} = message
        new_field = {field_number, wire_type, value}
        new_message = %{message | __unknown_fields__: [new_field | unknown_fields]}
        decode_rest(rest, new_message, depth, max_depth)

      %{} ->
        %mod{__unknown_fields__: unknown_fields} = message

        new_message =
          case Protobuf.Extension.get_extension_props_by_tag(mod, field_number) do
            {ext_mod, %{field_props: %FieldProps{wire_type: ^wire_type} = prop}} ->
              current_value = Protobuf.Extension.get(message, ext_mod, prop.name_atom, nil)
              new_value = value_for_field(value, current_value, prop, depth, max_depth)
              Protobuf.Extension.put(mod, message, ext_mod, prop.name_atom, new_value)

            # Repeated numeric extensions can also be encoded as packed (wire_delimited()),
            # regardless of whether the schema marks them as packed?: true or false. Non-numeric
            # repeated extensions (strings, bytes, embedded messages) have
            # wire_type == wire_delimited() and match the clause above.
            {ext_mod, %{field_props: %FieldProps{repeated?: true} = prop}}
            when wire_type == wire_delimited() ->
              if value == <<>> do
                message
              else
                current_value = Protobuf.Extension.get(message, ext_mod, prop.name_atom, nil)
                new_value = decode_packed(value, current_value, prop, depth, max_depth)
                Protobuf.Extension.put(mod, message, ext_mod, prop.name_atom, new_value)
              end

            # Unknown field or extension with a mismatched wire type (the list is reversed after
            # decoding the whole message so that the order of the unknown fields is kept).
            _ ->
              new_field = {field_number, wire_type, value}
              %{message | __unknown_fields__: [new_field | unknown_fields]}
          end

        decode_rest(rest, new_message, depth, max_depth)
    end
  end

  defp value_for_field(value, current, %FieldProps{embedded?: false} = prop, _depth, _max_depth) do
    %FieldProps{type: type, name_atom: name_atom, oneof: oneof, repeated?: repeated?} = prop

    val = Wire.decode(type, value)
    val = if oneof, do: {name_atom, val}, else: val

    if repeated? do
      # List.wrap/1 wraps nil into [].
      [val | List.wrap(current)]
    else
      val
    end
  end

  defp value_for_field(bin, current, %FieldProps{map?: true} = prop, depth, max_depth) do
    decode_map_entry(bin, current || %{}, prop, depth, max_depth)
  end

  defp value_for_field(bin, current, %FieldProps{embedded?: true} = prop, depth, max_depth) do
    %FieldProps{type: type, oneof: oneof, name_atom: name_atom, repeated?: repeated?} = prop

    embed_msg = decode_embedded(bin, type, depth, max_depth)
    val = if oneof, do: {name_atom, embed_msg}, else: embed_msg

    cond do
      repeated? ->
        # List.wrap/1 wraps nil into [].
        [val | List.wrap(current)]

      # If the field is embedded but not repeated, it means that we need to merge the existing
      # embedded message together with the new embedded message.
      current ->
        deep_merge(current, val, type.__message_props__())

      true ->
        val
    end
  end

  @doc false
  @spec decode_map_entry(binary(), map(), FieldProps.t(), depth(), depth()) :: map()
  def decode_map_entry(bin, map, %FieldProps{type: type} = prop, depth, max_depth) do
    %{key: key, value: value} = decode_embedded(bin, type, depth, max_depth)
    key = if is_nil(key), do: map_default(prop, :key), else: key
    value = if is_nil(value), do: map_default(prop, :value), else: value
    Map.put(map, key, value)
  end

  # Decodes an embedded message one level deeper, enforcing the maximum nesting depth so that a
  # deeply-nested (and possibly self-referential) message can't drive unbounded recursion and
  # exhaust the node's memory/CPU.
  @doc false
  @spec decode_embedded(binary(), module(), depth(), depth()) :: term()
  def decode_embedded(bin, type, depth, max_depth) when depth < max_depth do
    type.__decode_message__(bin, depth + 1, max_depth)
  end

  def decode_embedded(_bin, _type, _depth, max_depth) do
    raise Protobuf.DecodeError,
      message:
        "embedded message nesting depth exceeds the maximum of #{max_depth} " <>
          "(configurable via the `:max_nesting_depth` option to decode/3)"
  end

  # An embedded message that is on the wire more than once is merged. A transform module can have
  # decoded the first one as nil or false.
  @doc false
  @spec merge_embedded(term(), term(), module()) :: term()
  def merge_embedded(current, new, _type) when current in [nil, false], do: new
  def merge_embedded(current, new, type), do: deep_merge(current, new, type.__message_props__())

  defp map_default(prop, key_or_value) do
    prop.type.__message_props__().field_props
    |> Enum.find(fn {_key, field_props} -> field_props.name_atom == key_or_value end)
    |> then(fn {_key, field_props} ->
      # Conformance only works when we use proto3 defaults here, even for proto2...
      Protobuf.DSL.field_default(:proto3, field_props)
    end)
  end

  defp deep_merge(_oneof1 = {tag1, val1}, oneof2 = {tag2, val2}, props) do
    if tag1 == tag2 do
      # If the field is a oneof, we merge its value and keep the tag.
      {tag1, deep_merge(val1, val2, props)}
    else
      # If the field is a oneof but not with the same tag, then the second one takes over
      # completely.
      oneof2
    end
  end

  # If the two fields to merge are the same message, we merge it by merging their fields.
  defp deep_merge(%mod{} = msg1, %mod{} = msg2, %MessageProps{syntax: syntax} = props) do
    merged_attributes =
      for {_number, field_prop} <- props.field_props do
        key = field_key(field_prop, props)
        value = deep_merge_field(Map.fetch!(msg1, key), Map.fetch!(msg2, key), field_prop, syntax)
        {key, value}
      end

    merged = struct!(mod, merged_attributes)

    # Merge extensions. Not 100% sure this is right but it doesn't break any tests nor any
    # conformance tests...
    case {Map.fetch(msg1, :__pb_extensions__), Map.fetch(msg2, :__pb_extensions__)} do
      {{:ok, %{} = ext1}, {:ok, %{} = ext2}} ->
        %{merged | __pb_extensions__: Map.merge(ext1, ext2)}

      {{:ok, ext1}, :error} ->
        %{merged | __pb_extensions__: ext1}

      _other ->
        merged
    end
  end

  # Merging lists means concatenating them.
  defp deep_merge_field(val1, val2, %FieldProps{repeated?: true}, _syntax) do
    val1 ++ val2
  end

  # Merge maps by, well, merging the maps.
  defp deep_merge_field(val1, val2, %FieldProps{map?: true}, _syntax) do
    Map.merge(val1, val2)
  end

  # Recursively go up and merge two embedded messages with their new "message props".
  defp deep_merge_field(val1, val2, %FieldProps{embedded?: true, type: type}, _syntax)
       when not is_nil(val1) and not is_nil(val2) do
    deep_merge(val1, val2, type.__message_props__())
  end

  # If the two fields are normal fields, then we pick the second one unless it's a default value.
  defp deep_merge_field(val1, val2, %FieldProps{} = prop, syntax) do
    default? = val2 == Protobuf.DSL.field_default(syntax, prop)
    if default?, do: val1, else: val2
  end

  @doc false
  @spec decode_packed(binary(), [term()] | nil, FieldProps.t(), depth(), depth()) :: [term()]
  def decode_packed(
        bin,
        current,
        %FieldProps{type: type, wire_type: wire_type},
        _depth,
        _max_depth
      ) do
    # List.wrap/1 wraps nil into [].
    current = List.wrap(current)

    case wire_type do
      wire_varint() -> decode_varints(bin, type, current)
      wire_32bits() -> decode_fixed32(bin, type, current)
      wire_64bits() -> decode_fixed64(bin, type, current)
    end
  end

  defp decode_varints(<<>>, _type, acc), do: acc

  defdecoderp decode_varints(type, acc) do
    decode_varints(rest, type, [Wire.decode(type, value) | acc])
  end

  defp decode_fixed32(<<n::bits-32, bin::bits>>, type, acc) do
    decode_fixed32(bin, type, [Wire.decode(type, n) | acc])
  end

  defp decode_fixed32(<<>>, _type, acc), do: acc

  defp decode_fixed32(<<bin::bits>>, type, _acc) do
    raise Protobuf.DecodeError,
      message:
        "insufficient data decoding packed #{type}, " <>
          "expected #{inspect(bin)} to be at least 4 bytes"
  end

  defp decode_fixed64(<<n::bits-64, bin::bits>>, type, acc) do
    decode_fixed64(bin, type, [Wire.decode(type, n) | acc])
  end

  defp decode_fixed64(<<>>, _type, acc), do: acc

  defp decode_fixed64(<<bin::bits>>, type, _acc) do
    raise Protobuf.DecodeError,
      message:
        "insufficient data decoding packed #{type}, " <>
          "expected #{inspect(bin)} to be at least 8 bytes"
  end

  @doc false
  @spec reverse_repeated(struct(), [atom()]) :: struct()
  def reverse_repeated(message, [repeated_field | rest]) do
    message =
      case message do
        %{^repeated_field => [_, _ | _] = values} ->
          %{message | repeated_field => Enum.reverse(values)}

        _other ->
          message
      end

    reverse_repeated(message, rest)
  end

  def reverse_repeated(message, []) do
    message
  end

  @doc false
  @spec reverse_repeated_extensions(struct()) :: struct()
  def reverse_repeated_extensions(%mod{__pb_extensions__: pb_exts} = message)
      when map_size(pb_exts) > 0 do
    reversed_exts =
      Map.new(pb_exts, fn
        {{ext_mod, field} = key, [_, _ | _] = values} ->
          case Protobuf.Extension.get_extension_props(mod, ext_mod, field) do
            %{field_props: %FieldProps{repeated?: true}} ->
              {key, Enum.reverse(values)}

            _ ->
              {key, values}
          end

        entry ->
          entry
      end)

    %{message | __pb_extensions__: reversed_exts}
  end

  def reverse_repeated_extensions(message) do
    message
  end

  defp field_key(%FieldProps{oneof: nil, name_atom: key}, _message_props) do
    key
  end

  defp field_key(%FieldProps{oneof: oneof_number}, %MessageProps{oneof: oneofs}) do
    {key, _num} = Enum.find(oneofs, &match?({_key, ^oneof_number}, &1))
    key
  end

  # Receives an update_fun and calls it with value, props, and nesting params to avoid
  # the extra memory usage of creating an anonymous function with the params in its context.
  defp update_in_message(message, key, value, update_fun, props, depth, max_depth) do
    current =
      case message do
        %_{^key => value} -> value
        %_{} -> nil
      end

    Map.put(message, key, update_fun.(value, current, props, depth, max_depth))
  end
end
